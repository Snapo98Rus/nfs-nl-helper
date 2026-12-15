create or replace function public.notification_sync_ticket_state(
  p_telegram_user_id text,
  p_current_tickets integer,
  p_max_tickets integer,
  p_minutes_until_next smallint default null
)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp
as $$
declare v_state public.telegram_ticket_state%rowtype; v_next timestamptz;
begin
  if p_telegram_user_id is null or length(btrim(p_telegram_user_id)) = 0 then
    raise exception 'telegram_user_id_required' using errcode = '22023';
  end if;
  if p_current_tickets is null or p_current_tickets < 0 or p_max_tickets is null
     or p_max_tickets < 1 or p_current_tickets > p_max_tickets then
    raise exception 'invalid_ticket_counts' using errcode = '22023';
  end if;
  if p_minutes_until_next is not null and (p_minutes_until_next < 0 or p_minutes_until_next > 55) then
    raise exception 'invalid_minutes_until_next' using errcode = '22023';
  end if;
  insert into public.telegram_ticket_state (telegram_user_id,current_tickets,max_tickets)
  values (p_telegram_user_id,p_current_tickets,p_max_tickets)
  on conflict (telegram_user_id) do nothing;
  select * into v_state from public.telegram_ticket_state
  where telegram_user_id=p_telegram_user_id for update;
  if p_current_tickets=p_max_tickets then v_next:=null;
  elsif p_minutes_until_next is not null then v_next:=now()+make_interval(mins=>p_minutes_until_next);
  elsif v_state.next_ticket_at is not null and v_state.next_ticket_at>now() then v_next:=v_state.next_ticket_at;
  else v_next:=now()+interval '55 minutes'; end if;
  update public.telegram_ticket_state set current_tickets=p_current_tickets,max_tickets=p_max_tickets,
    next_ticket_at=v_next,last_synced_at=now(),last_sync_source='app',updated_at=now()
  where telegram_user_id=p_telegram_user_id returning * into v_state;
  return to_jsonb(v_state);
end; $$;

create or replace function public.notification_spend_ticket(p_telegram_user_id text)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp
as $$
declare v_state public.telegram_ticket_state%rowtype; v_next timestamptz;
begin
  select * into v_state from public.telegram_ticket_state
  where telegram_user_id=p_telegram_user_id for update;
  if not found then raise exception 'ticket_state_not_initialized' using errcode='P0002'; end if;
  if v_state.current_tickets<=0 then raise exception 'no_tickets_available' using errcode='22023'; end if;
  if v_state.max_tickets is null then raise exception 'ticket_maximum_not_initialized' using errcode='22023'; end if;
  if v_state.current_tickets=v_state.max_tickets or v_state.next_ticket_at is null
     or v_state.next_ticket_at<=now() then v_next:=now()+interval '55 minutes';
  else v_next:=v_state.next_ticket_at; end if;
  update public.telegram_ticket_state set current_tickets=current_tickets-1,next_ticket_at=v_next,
    last_synced_at=now(),last_sync_source='app',updated_at=now()
  where telegram_user_id=p_telegram_user_id returning * into v_state;
  return to_jsonb(v_state);
end; $$;

create or replace function public.notification_accelerate_ticket(p_telegram_user_id text)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp
as $$
declare v_state public.telegram_ticket_state%rowtype; v_remaining_seconds double precision; v_next timestamptz;
begin
  select * into v_state from public.telegram_ticket_state
  where telegram_user_id=p_telegram_user_id for update;
  if not found then raise exception 'ticket_state_not_initialized' using errcode='P0002'; end if;
  if v_state.max_tickets is null or v_state.current_tickets>=v_state.max_tickets then
    raise exception 'ticket_recovery_not_running' using errcode='22023';
  end if;
  if v_state.next_ticket_at is null then raise exception 'ticket_timer_not_initialized' using errcode='22023'; end if;
  v_remaining_seconds:=extract(epoch from (v_state.next_ticket_at-now()));
  if v_remaining_seconds<=0 then raise exception 'ticket_due_already' using errcode='22023'; end if;
  v_next:=now()+make_interval(secs=>(v_remaining_seconds*0.75)::double precision);
  update public.telegram_ticket_state set next_ticket_at=v_next,last_accelerated_at=now(),
    last_synced_at=now(),last_sync_source='app',updated_at=now()
  where telegram_user_id=p_telegram_user_id returning * into v_state;
  return to_jsonb(v_state);
end; $$;

revoke all on function public.notification_sync_ticket_state(text,integer,integer,smallint) from public,anon,authenticated;
revoke all on function public.notification_spend_ticket(text) from public,anon,authenticated;
revoke all on function public.notification_accelerate_ticket(text) from public,anon,authenticated;
grant execute on function public.notification_sync_ticket_state(text,integer,integer,smallint) to service_role;
grant execute on function public.notification_spend_ticket(text) to service_role;
grant execute on function public.notification_accelerate_ticket(text) to service_role;
