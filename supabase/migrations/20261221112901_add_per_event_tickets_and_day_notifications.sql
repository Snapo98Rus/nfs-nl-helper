-- Per-user, per-event ticket state and event-day notifications.
create table if not exists public.telegram_event_notification_state (
  telegram_user_id text not null references public.telegram_notification_users(telegram_user_id) on delete cascade,
  car_id text not null check (length(btrim(car_id)) between 1 and 160),
  event_id text not null check (length(btrim(event_id)) between 1 and 160),
  event_started_at timestamptz,
  event_days smallint not null default 7 check (event_days in (5,7)),
  current_tickets integer not null default 0 check (current_tickets >= 0),
  max_tickets integer check (max_tickets is null or max_tickets > 0),
  next_ticket_at timestamptz,
  last_accelerated_at timestamptz,
  last_synced_at timestamptz,
  last_sync_source text check (last_sync_source is null or last_sync_source in ('app','bot')),
  last_notified_day smallint not null default 0 check (last_notified_day between 0 and 7),
  updated_at timestamptz not null default now(),
  primary key (telegram_user_id,car_id,event_id),
  check (max_tickets is null or current_tickets <= max_tickets)
);
alter table public.telegram_event_notification_state enable row level security;
revoke all on public.telegram_event_notification_state from anon, authenticated;
grant all on public.telegram_event_notification_state to service_role;
create index if not exists telegram_event_notification_state_next_ticket_idx
  on public.telegram_event_notification_state(next_ticket_at) where next_ticket_at is not null;
create index if not exists telegram_event_notification_state_started_idx
  on public.telegram_event_notification_state(event_started_at) where event_started_at is not null;
alter table public.telegram_notification_deliveries
  drop constraint if exists telegram_notification_deliveries_category_check;
alter table public.telegram_notification_deliveries
  add constraint telegram_notification_deliveries_category_check
  check (category = any (array['ticket_cycle_started','ticket_restored_warning','ticket_full_warning','store_update','event_day_started']));
CREATE OR REPLACE FUNCTION public.notification_accelerate_event_ticket(p_telegram_user_id text, p_car_id text, p_event_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare v_state public.telegram_event_notification_state%rowtype; v_remaining double precision;
begin
  select * into v_state from public.telegram_event_notification_state
    where telegram_user_id=p_telegram_user_id and car_id=p_car_id and event_id=p_event_id for update;
  if not found or v_state.max_tickets is null then raise exception 'ticket_state_not_initialized' using errcode='P0002'; end if;
  if v_state.current_tickets>=v_state.max_tickets then raise exception 'ticket_recovery_not_running' using errcode='22023'; end if;
  if v_state.next_ticket_at is null then raise exception 'ticket_timer_not_initialized' using errcode='22023'; end if;
  v_remaining:=extract(epoch from(v_state.next_ticket_at-now()));
  if v_remaining<=0 then raise exception 'ticket_due_already' using errcode='22023'; end if;
  update public.telegram_event_notification_state set
    next_ticket_at=now()+make_interval(secs=>(v_remaining*0.75)::double precision),
    last_accelerated_at=now(),last_synced_at=now(),last_sync_source='app',updated_at=now()
  where telegram_user_id=p_telegram_user_id and car_id=p_car_id and event_id=p_event_id returning * into v_state;
  return to_jsonb(v_state);
end; $function$


CREATE OR REPLACE FUNCTION public.notification_enqueue_event_day_notifications()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare r record; v_day integer; v_text text; v_key text; v_added integer:=0;
begin
  for r in select * from public.telegram_event_notification_state
    where event_started_at is not null and event_started_at<=now()
  loop
    if r.event_days=7 and now()>=r.event_started_at+interval '5 days' then
      v_day:=7;
    else
      v_day:=least(r.event_days,1+floor(extract(epoch from(now()-r.event_started_at))/86400)::integer);
    end if;
    if v_day<=r.last_notified_day then continue; end if;
    if r.event_days=7 and v_day=7 then v_text:='Открылись дни 6 и 7 события.';
    else v_text:='Открылся день '||v_day::text||' события.'; end if;
    v_key:='event-day:'||r.car_id||':'||r.event_id||':'||v_day::text||':'||
      to_char(r.event_started_at at time zone 'UTC','YYYYMMDDHH24MISS');
    insert into public.telegram_notification_deliveries
      (telegram_user_id,category,dedupe_key,payload,scheduled_at,next_attempt_at)
    values(r.telegram_user_id,'event_day_started',v_key,
      jsonb_build_object('text',r.car_id||E'\n'||v_text,'car_id',r.car_id,'event_id',r.event_id,'day',v_day),
      now(),now())
    on conflict(telegram_user_id,dedupe_key) do nothing;
    update public.telegram_event_notification_state set last_notified_day=v_day,updated_at=now()
      where telegram_user_id=r.telegram_user_id and car_id=r.car_id and event_id=r.event_id;
    if found then v_added:=v_added+1; end if;
  end loop;
  return v_added;
end; $function$


CREATE OR REPLACE FUNCTION public.notification_enqueue_event_ticket_warnings()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare r record; v_added integer:=0; v_full timestamptz; v_warn timestamptz; v_key text;
begin
  for r in
    select t.*,s.ticket_each_warning_minutes,s.ticket_full_warning_minutes
    from public.telegram_event_notification_state t
    join public.telegram_notification_settings s using(telegram_user_id)
    where s.ticket_notifications_enabled=true and t.max_tickets is not null
      and t.current_tickets<t.max_tickets and t.next_ticket_at>now()-interval '1 minute'
  loop
    v_full:=r.next_ticket_at+make_interval(mins=>((r.max_tickets-r.current_tickets-1)*55));
    if r.ticket_each_warning_minutes is not null then
      v_warn:=r.next_ticket_at-make_interval(mins=>r.ticket_each_warning_minutes);
      if now()>=v_warn and now()<r.next_ticket_at then
        v_key:='event-ticket-each:'||r.car_id||':'||r.event_id||':'||extract(epoch from r.next_ticket_at)::bigint;
        insert into public.telegram_notification_deliveries(telegram_user_id,category,dedupe_key,payload,scheduled_at,next_attempt_at)
        values(r.telegram_user_id,'ticket_restored_warning',v_key,
          jsonb_build_object('text','['||r.car_id||'] Скоро восстановится следующий билет.'),v_warn,now())
        on conflict(telegram_user_id,dedupe_key) do nothing;
        if found then v_added:=v_added+1; end if;
      end if;
    end if;
    if r.ticket_full_warning_minutes is not null then
      v_warn:=v_full-make_interval(mins=>r.ticket_full_warning_minutes);
      if now()>=v_warn and now()<v_full then
        v_key:='event-ticket-full:'||r.car_id||':'||r.event_id||':'||extract(epoch from v_full)::bigint;
        insert into public.telegram_notification_deliveries(telegram_user_id,category,dedupe_key,payload,scheduled_at,next_attempt_at)
        values(r.telegram_user_id,'ticket_full_warning',v_key,
          jsonb_build_object('text','['||r.car_id||'] Скоро запас билетов заполнится полностью.'),v_warn,now())
        on conflict(telegram_user_id,dedupe_key) do nothing;
        if found then v_added:=v_added+1; end if;
      end if;
    end if;
  end loop;
  return v_added;
end; $function$


CREATE OR REPLACE FUNCTION public.notification_process_due_event_ticket_recoveries()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare v_count integer:=0;
begin
  with due as (
    select telegram_user_id,car_id,event_id,current_tickets,max_tickets,next_ticket_at,
      (1+floor(extract(epoch from(now()-next_ticket_at))/3300))::integer cycles
    from public.telegram_event_notification_state
    where max_tickets is not null and current_tickets<max_tickets and next_ticket_at<=now()
    for update skip locked
  ), updated as (
    update public.telegram_event_notification_state s set
      current_tickets=least(d.max_tickets,d.current_tickets+d.cycles),
      next_ticket_at=case when least(d.max_tickets,d.current_tickets+d.cycles)>=d.max_tickets
        then null else d.next_ticket_at+make_interval(secs=>(d.cycles*3300)::double precision) end,
      updated_at=now()
    from due d where s.telegram_user_id=d.telegram_user_id and s.car_id=d.car_id and s.event_id=d.event_id
    returning s.telegram_user_id,s.car_id,s.event_id
  ) select count(*)::integer into v_count from updated;
  return v_count;
end; $function$


CREATE OR REPLACE FUNCTION public.notification_spend_event_ticket(p_telegram_user_id text, p_car_id text, p_event_id text, p_source text DEFAULT 'app'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare v_state public.telegram_event_notification_state%rowtype; v_now timestamptz:=now();
begin
  if p_source not in ('app','bot') then raise exception 'invalid_ticket_source' using errcode='22023'; end if;
  select * into v_state from public.telegram_event_notification_state
    where telegram_user_id=p_telegram_user_id and car_id=p_car_id and event_id=p_event_id for update;
  if not found or v_state.max_tickets is null then raise exception 'ticket_state_not_initialized' using errcode='P0002'; end if;
  if v_state.current_tickets<=0 then raise exception 'no_tickets_available' using errcode='22023'; end if;
  if v_state.current_tickets=v_state.max_tickets then
    update public.telegram_event_notification_state set current_tickets=current_tickets-1,
      next_ticket_at=v_now+interval '55 minutes',last_synced_at=v_now,last_sync_source=p_source,updated_at=v_now
    where telegram_user_id=p_telegram_user_id and car_id=p_car_id and event_id=p_event_id returning * into v_state;
  else
    update public.telegram_event_notification_state set current_tickets=current_tickets-1,
      next_ticket_at=coalesce(next_ticket_at,v_now+interval '55 minutes'),
      last_synced_at=v_now,last_sync_source=p_source,updated_at=v_now
    where telegram_user_id=p_telegram_user_id and car_id=p_car_id and event_id=p_event_id returning * into v_state;
  end if;
  return to_jsonb(v_state);
end; $function$


CREATE OR REPLACE FUNCTION public.notification_sync_event_ticket_state(p_telegram_user_id text, p_car_id text, p_event_id text, p_current_tickets integer, p_max_tickets integer, p_minutes_until_next integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare v_state public.telegram_event_notification_state%rowtype;
begin
  if p_car_id is null or length(btrim(p_car_id)) not between 1 and 160
    or p_event_id is null or length(btrim(p_event_id)) not between 1 and 160
    or p_current_tickets is null or p_max_tickets is null
    or p_current_tickets < 0 or p_max_tickets < 1 or p_current_tickets > p_max_tickets
    or (p_minutes_until_next is not null and p_minutes_until_next not between 0 and 55) then
    raise exception 'invalid_ticket_counts' using errcode='22023';
  end if;
  insert into public.telegram_event_notification_state
    (telegram_user_id,car_id,event_id,current_tickets,max_tickets,next_ticket_at,last_synced_at,last_sync_source)
  values (p_telegram_user_id,p_car_id,p_event_id,p_current_tickets,p_max_tickets,
    case when p_current_tickets < p_max_tickets and p_minutes_until_next is not null
      then now()+make_interval(mins=>p_minutes_until_next) else null end,now(),'app')
  on conflict (telegram_user_id,car_id,event_id) do update set
    current_tickets=excluded.current_tickets,max_tickets=excluded.max_tickets,
    next_ticket_at=excluded.next_ticket_at,last_synced_at=now(),last_sync_source='app',updated_at=now()
  returning * into v_state;
  return to_jsonb(v_state);
end; $function$

revoke all on function public.notification_sync_event_ticket_state(text,text,text,integer,integer,integer) from public,anon,authenticated;
revoke all on function public.notification_spend_event_ticket(text,text,text,text) from public,anon,authenticated;
revoke all on function public.notification_accelerate_event_ticket(text,text,text) from public,anon,authenticated;
revoke all on function public.notification_process_due_event_ticket_recoveries() from public,anon,authenticated;
revoke all on function public.notification_enqueue_event_day_notifications() from public,anon,authenticated;
revoke all on function public.notification_enqueue_event_ticket_warnings() from public,anon,authenticated;
grant execute on function public.notification_sync_event_ticket_state(text,text,text,integer,integer,integer) to service_role;
grant execute on function public.notification_spend_event_ticket(text,text,text,text) to service_role;
grant execute on function public.notification_accelerate_event_ticket(text,text,text) to service_role;
grant execute on function public.notification_process_due_event_ticket_recoveries() to service_role;
grant execute on function public.notification_enqueue_event_day_notifications() to service_role;
grant execute on function public.notification_enqueue_event_ticket_warnings() to service_role;
