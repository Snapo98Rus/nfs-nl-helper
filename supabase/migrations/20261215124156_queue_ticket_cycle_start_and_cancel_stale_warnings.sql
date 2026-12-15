create or replace function public.notification_sync_ticket_state(
  p_telegram_user_id text,p_current_tickets integer,p_max_tickets integer,p_minutes_until_next smallint default null
)
returns jsonb language plpgsql security definer set search_path=public,pg_temp
as $$
declare v_state public.telegram_ticket_state%rowtype; v_next timestamptz; v_cycle_started boolean:=false;
begin
  if p_telegram_user_id is null or length(btrim(p_telegram_user_id))=0 then raise exception 'telegram_user_id_required' using errcode='22023'; end if;
  if p_current_tickets is null or p_current_tickets<0 or p_max_tickets is null or p_max_tickets<1 or p_current_tickets>p_max_tickets then raise exception 'invalid_ticket_counts' using errcode='22023'; end if;
  if p_minutes_until_next is not null and (p_minutes_until_next<0 or p_minutes_until_next>55) then raise exception 'invalid_minutes_until_next' using errcode='22023'; end if;
  insert into public.telegram_ticket_state(telegram_user_id,current_tickets,max_tickets) values(p_telegram_user_id,p_current_tickets,p_max_tickets) on conflict(telegram_user_id) do nothing;
  select * into v_state from public.telegram_ticket_state where telegram_user_id=p_telegram_user_id for update;
  if p_current_tickets=p_max_tickets then v_next:=null;
  elsif p_minutes_until_next is not null then v_next:=now()+make_interval(mins=>p_minutes_until_next);
  elsif v_state.next_ticket_at is not null and v_state.next_ticket_at>now() then v_next:=v_state.next_ticket_at;
  else v_next:=now()+interval '55 minutes'; v_cycle_started:=true; end if;
  if v_next is distinct from v_state.next_ticket_at then
    delete from public.telegram_notification_deliveries where telegram_user_id=p_telegram_user_id and category in('ticket_restored_warning','ticket_full_warning') and status in('queued','failed');
  end if;
  update public.telegram_ticket_state set current_tickets=p_current_tickets,max_tickets=p_max_tickets,next_ticket_at=v_next,last_synced_at=now(),last_sync_source='app',updated_at=now() where telegram_user_id=p_telegram_user_id returning * into v_state;
  if v_cycle_started then
    insert into public.telegram_notification_deliveries(telegram_user_id,category,dedupe_key,payload,scheduled_at,next_attempt_at)
    select p_telegram_user_id,'ticket_cycle_started','ticket-cycle:'||to_char(v_next at time zone 'UTC','YYYYMMDDHH24MISS'),
      jsonb_build_object('text','Начался новый цикл восстановления билетов. Следующий билет ожидается через 55 минут.','timer_at',v_next),now(),now()
    from public.telegram_notification_settings s where s.telegram_user_id=p_telegram_user_id and s.ticket_notifications_enabled=true
    on conflict(telegram_user_id,dedupe_key) do nothing;
  end if;
  return to_jsonb(v_state);
end; $$;

create or replace function public.notification_spend_ticket(p_telegram_user_id text,p_source text default 'app')
returns jsonb language plpgsql security definer set search_path=public,pg_temp
as $$
declare v_state public.telegram_ticket_state%rowtype; v_current integer; v_next timestamptz; v_recovered integer; v_elapsed_seconds double precision; v_cycle_started boolean:=false;
begin
  if p_source not in('app','bot') then raise exception 'invalid_ticket_source' using errcode='22023'; end if;
  select * into v_state from public.telegram_ticket_state where telegram_user_id=p_telegram_user_id for update;
  if not found then raise exception 'ticket_state_not_initialized' using errcode='P0002'; end if;
  if v_state.max_tickets is null then raise exception 'ticket_maximum_not_initialized' using errcode='22023'; end if;
  v_current:=v_state.current_tickets; v_next:=v_state.next_ticket_at;
  if v_next is not null and v_next<=now() and v_current<v_state.max_tickets then
    v_elapsed_seconds:=extract(epoch from(now()-v_next)); v_recovered:=1+floor(v_elapsed_seconds/3300)::integer;
    v_current:=least(v_state.max_tickets,v_current+v_recovered);
    if v_current>=v_state.max_tickets then v_next:=null; else v_next:=v_next+make_interval(secs=>(v_recovered*3300)::double precision); end if;
  end if;
  if v_current<=0 then raise exception 'no_tickets_available' using errcode='22023'; end if;
  v_current:=v_current-1;
  if v_current<v_state.max_tickets and v_next is null then v_next:=now()+interval '55 minutes'; v_cycle_started:=true; end if;
  if v_next is distinct from v_state.next_ticket_at then
    delete from public.telegram_notification_deliveries where telegram_user_id=p_telegram_user_id and category in('ticket_restored_warning','ticket_full_warning') and status in('queued','failed');
  end if;
  update public.telegram_ticket_state set current_tickets=v_current,next_ticket_at=v_next,last_synced_at=now(),last_sync_source=p_source,updated_at=now() where telegram_user_id=p_telegram_user_id returning * into v_state;
  if v_cycle_started then
    insert into public.telegram_notification_deliveries(telegram_user_id,category,dedupe_key,payload,scheduled_at,next_attempt_at)
    select p_telegram_user_id,'ticket_cycle_started','ticket-cycle:'||to_char(v_next at time zone 'UTC','YYYYMMDDHH24MISS'),
      jsonb_build_object('text','Начался новый цикл восстановления билетов. Следующий билет ожидается через 55 минут.','timer_at',v_next),now(),now()
    from public.telegram_notification_settings s where s.telegram_user_id=p_telegram_user_id and s.ticket_notifications_enabled=true
    on conflict(telegram_user_id,dedupe_key) do nothing;
  end if;
  return to_jsonb(v_state);
end; $$;

create or replace function public.notification_accelerate_ticket(p_telegram_user_id text,p_source text default 'app')
returns jsonb language plpgsql security definer set search_path=public,pg_temp
as $$
declare v_state public.telegram_ticket_state%rowtype; v_remaining_seconds double precision; v_next timestamptz;
begin
  if p_source not in('app','bot') then raise exception 'invalid_ticket_source' using errcode='22023'; end if;
  select * into v_state from public.telegram_ticket_state where telegram_user_id=p_telegram_user_id for update;
  if not found then raise exception 'ticket_state_not_initialized' using errcode='P0002'; end if;
  if v_state.max_tickets is null or v_state.current_tickets>=v_state.max_tickets then raise exception 'ticket_recovery_not_running' using errcode='22023'; end if;
  if v_state.next_ticket_at is null then raise exception 'ticket_timer_not_initialized' using errcode='22023'; end if;
  v_remaining_seconds:=extract(epoch from(v_state.next_ticket_at-now()));
  if v_remaining_seconds<=0 then raise exception 'ticket_due_already' using errcode='22023'; end if;
  v_next:=now()+make_interval(secs=>(v_remaining_seconds*0.75)::double precision);
  delete from public.telegram_notification_deliveries where telegram_user_id=p_telegram_user_id and category in('ticket_restored_warning','ticket_full_warning') and status in('queued','failed');
  update public.telegram_ticket_state set next_ticket_at=v_next,last_accelerated_at=now(),last_synced_at=now(),last_sync_source=p_source,updated_at=now() where telegram_user_id=p_telegram_user_id returning * into v_state;
  return to_jsonb(v_state);
end; $$;

create or replace function public.notification_process_due_ticket_recoveries()
returns integer language plpgsql security definer set search_path=public,pg_temp
as $$
declare v_count integer:=0;
begin
  with due as (
    select telegram_user_id,current_tickets,max_tickets,next_ticket_at,(1+floor(extract(epoch from(now()-next_ticket_at))/3300))::integer as cycles
    from public.telegram_ticket_state where max_tickets is not null and current_tickets<max_tickets and next_ticket_at is not null and next_ticket_at<=now()
    for update skip locked
  ),
  updated as (
    update public.telegram_ticket_state ts
    set current_tickets=least(due.max_tickets,due.current_tickets+due.cycles),
      next_ticket_at=case when least(due.max_tickets,due.current_tickets+due.cycles)>=due.max_tickets then null else due.next_ticket_at+make_interval(secs=>(due.cycles*3300)::double precision) end,
      updated_at=now()
    from due where ts.telegram_user_id=due.telegram_user_id returning ts.telegram_user_id
  ),
  deleted as (
    delete from public.telegram_notification_deliveries d using updated u
    where d.telegram_user_id=u.telegram_user_id and d.category in('ticket_restored_warning','ticket_full_warning') and d.status in('queued','failed')
    returning d.id
  )
  select count(*)::integer into v_count from updated;
  return v_count;
end; $$;

revoke all on function public.notification_sync_ticket_state(text,integer,integer,smallint) from public,anon,authenticated;
revoke all on function public.notification_spend_ticket(text,text) from public,anon,authenticated;
revoke all on function public.notification_accelerate_ticket(text,text) from public,anon,authenticated;
revoke all on function public.notification_process_due_ticket_recoveries() from public,anon,authenticated;
grant execute on function public.notification_sync_ticket_state(text,integer,integer,smallint) to service_role;
grant execute on function public.notification_spend_ticket(text,text) to service_role;
grant execute on function public.notification_accelerate_ticket(text,text) to service_role;
grant execute on function public.notification_process_due_ticket_recoveries() to service_role;
