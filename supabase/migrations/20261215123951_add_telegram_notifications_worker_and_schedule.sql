create extension if not exists pg_cron;
create extension if not exists pg_net;

do $$
begin
  if not exists (select 1 from vault.decrypted_secrets where name='telegram_notifications_worker_secret') then
    perform vault.create_secret(
      encode(extensions.gen_random_bytes(32),'hex'),
      'telegram_notifications_worker_secret',
      'Shared secret for the scheduled Telegram notifications worker'
    );
  end if;
end $$;

create or replace function public.notification_verify_worker_secret(p_candidate text)
returns boolean language sql security definer
set search_path=public,vault,extensions,pg_temp
as $$
  select coalesce(p_candidate is not null and length(p_candidate)>=32 and exists(
    select 1 from vault.decrypted_secrets
    where name='telegram_notifications_worker_secret'
      and extensions.digest(decrypted_secret,'sha256')=extensions.digest(p_candidate,'sha256')
  ),false);
$$;

create or replace function public.notification_enqueue_ticket_warnings()
returns integer language plpgsql security definer
set search_path=public,pg_temp
as $$
declare
  r record;
  v_full_at timestamptz;
  v_each_warning_at timestamptz;
  v_full_warning_at timestamptz;
  v_combined boolean;
  v_added integer:=0;
  v_key text;
  v_text text;
begin
  for r in
    select ts.telegram_user_id,ts.current_tickets,ts.max_tickets,ts.next_ticket_at,
      s.ticket_each_warning_minutes,s.ticket_full_warning_minutes
    from public.telegram_ticket_state ts
    join public.telegram_notification_settings s using(telegram_user_id)
    where s.ticket_notifications_enabled=true and ts.max_tickets is not null
      and ts.current_tickets<ts.max_tickets and ts.next_ticket_at is not null
      and ts.next_ticket_at>now()
  loop
    v_full_at:=r.next_ticket_at+make_interval(mins=>((r.max_tickets-r.current_tickets-1)*55));
    v_each_warning_at:=null;
    v_full_warning_at:=null;
    if r.ticket_each_warning_minutes is not null then
      v_each_warning_at:=r.next_ticket_at-make_interval(mins=>r.ticket_each_warning_minutes);
    end if;
    if r.ticket_full_warning_minutes is not null then
      v_full_warning_at:=v_full_at-make_interval(mins=>r.ticket_full_warning_minutes);
    end if;
    v_combined:=v_each_warning_at is not null and v_full_warning_at is not null
      and v_full_at=r.next_ticket_at and v_each_warning_at=v_full_warning_at;

    if v_combined and now()>=v_each_warning_at and now()<r.next_ticket_at then
      v_key:='ticket-full:'||r.telegram_user_id||':'||to_char(v_full_at at time zone 'UTC','YYYYMMDDHH24MISS');
      v_text:='Скоро восстановится последний билет — запас станет полным.';
      insert into public.telegram_notification_deliveries
        (telegram_user_id,category,dedupe_key,payload,scheduled_at,next_attempt_at)
      values(r.telegram_user_id,'ticket_full_warning',v_key,
        jsonb_build_object('text',v_text,'timer_at',r.next_ticket_at),v_each_warning_at,now())
      on conflict(telegram_user_id,dedupe_key) do nothing;
      if found then v_added:=v_added+1; end if;
    else
      if v_each_warning_at is not null and now()>=v_each_warning_at and now()<r.next_ticket_at then
        v_key:='ticket-each:'||r.telegram_user_id||':'||to_char(r.next_ticket_at at time zone 'UTC','YYYYMMDDHH24MISS');
        v_text:='Скоро восстановится следующий билет.';
        insert into public.telegram_notification_deliveries
          (telegram_user_id,category,dedupe_key,payload,scheduled_at,next_attempt_at)
        values(r.telegram_user_id,'ticket_restored_warning',v_key,
          jsonb_build_object('text',v_text,'timer_at',r.next_ticket_at),v_each_warning_at,now())
        on conflict(telegram_user_id,dedupe_key) do nothing;
        if found then v_added:=v_added+1; end if;
      end if;
      if v_full_warning_at is not null and now()>=v_full_warning_at and now()<v_full_at then
        v_key:='ticket-full:'||r.telegram_user_id||':'||to_char(v_full_at at time zone 'UTC','YYYYMMDDHH24MISS');
        v_text:='Скоро запас билетов заполнится полностью.';
        insert into public.telegram_notification_deliveries
          (telegram_user_id,category,dedupe_key,payload,scheduled_at,next_attempt_at)
        values(r.telegram_user_id,'ticket_full_warning',v_key,
          jsonb_build_object('text',v_text,'timer_at',v_full_at),v_full_warning_at,now())
        on conflict(telegram_user_id,dedupe_key) do nothing;
        if found then v_added:=v_added+1; end if;
      end if;
    end if;
  end loop;
  return v_added;
end; $$;

create or replace function public.notification_process_due_ticket_recoveries()
returns integer language plpgsql security definer
set search_path=public,pg_temp
as $$
declare v_count integer:=0;
begin
  with due as (
    select telegram_user_id,current_tickets,max_tickets,next_ticket_at,
      (1+floor(extract(epoch from (now()-next_ticket_at))/3300))::integer as cycles
    from public.telegram_ticket_state
    where max_tickets is not null and current_tickets<max_tickets
      and next_ticket_at is not null and next_ticket_at<=now()
    for update skip locked
  ),
  updated as (
    update public.telegram_ticket_state ts
    set current_tickets=least(due.max_tickets,due.current_tickets+due.cycles),
      next_ticket_at=case
        when least(due.max_tickets,due.current_tickets+due.cycles)>=due.max_tickets then null
        else due.next_ticket_at+make_interval(secs=>(due.cycles*3300)::double precision)
      end,
      updated_at=now()
    from due where ts.telegram_user_id=due.telegram_user_id
    returning ts.telegram_user_id
  ),
  deleted as (
    delete from public.telegram_notification_deliveries d using updated u
    where d.telegram_user_id=u.telegram_user_id
      and d.category in('ticket_restored_warning','ticket_full_warning')
      and d.status in('queued','failed')
    returning d.id
  )
  select count(*)::integer into v_count from updated;
  return v_count;
end; $$;

create or replace function public.notification_enqueue_store_updates()
returns integer language plpgsql security definer
set search_path=public,pg_temp
as $$
declare
  r record;
  v_local timestamp;
  v_local_time time;
  v_in_window boolean;
  v_key text;
  v_added integer:=0;
begin
  for r in
    select s.telegram_user_id,s.timezone,s.store_window_start,s.store_window_end,
      e.car_id,e.event_id,e.car_name,e.event_name,e.snapshot
    from public.telegram_notification_settings s
    join public.telegram_notification_event_snapshots e using(telegram_user_id)
    where s.store_notifications_enabled=true and e.is_active=true
      and jsonb_typeof(e.snapshot)='object' and length(coalesce(e.snapshot->>'message',''))>0
  loop
    v_local:=timezone(r.timezone,now());
    if extract(minute from v_local)<>0 then continue; end if;
    v_local_time:=v_local::time;
    if r.store_window_start<r.store_window_end then
      v_in_window:=v_local_time>=r.store_window_start and v_local_time<r.store_window_end;
    else
      v_in_window:=v_local_time>=r.store_window_start or v_local_time<r.store_window_end;
    end if;
    if not v_in_window then continue; end if;
    v_key:='store:'||r.car_id||':'||r.event_id||':'||to_char(v_local,'YYYYMMDDHH24')||':'||r.timezone;
    insert into public.telegram_notification_deliveries
      (telegram_user_id,category,dedupe_key,payload,scheduled_at,next_attempt_at)
    values(r.telegram_user_id,'store_update',v_key,
      jsonb_build_object('text',r.snapshot->>'message','car_name',r.car_name,'event_name',r.event_name),now(),now())
    on conflict(telegram_user_id,dedupe_key) do nothing;
    if found then v_added:=v_added+1; end if;
  end loop;
  return v_added;
end; $$;

create or replace function public.notification_claim_deliveries()
returns jsonb language plpgsql security definer
set search_path=public,pg_temp
as $$
declare
  r record;
  v_local timestamp;
  v_local_time time;
  v_in_dnd boolean;
  v_next_allowed timestamptz;
  v_end_date date;
  v_items jsonb:='[]'::jsonb;
begin
  for r in
    select d.id,d.telegram_user_id,d.category,d.payload,d.attempt_count,u.chat_id,
      coalesce(s.timezone,'UTC') as timezone,coalesce(s.ticket_dnd_enabled,false) as ticket_dnd_enabled,
      s.ticket_dnd_start,s.ticket_dnd_end
    from public.telegram_notification_deliveries d
    join public.telegram_notification_users u using(telegram_user_id)
    left join public.telegram_notification_settings s using(telegram_user_id)
    where d.status in('queued','failed') and d.scheduled_at<=now() and d.next_attempt_at<=now()
    order by d.scheduled_at,d.created_at
    limit 50 for update of d skip locked
  loop
    v_in_dnd:=false;
    if r.category<>'store_update' and r.ticket_dnd_enabled
       and r.ticket_dnd_start is not null and r.ticket_dnd_end is not null then
      v_local:=timezone(r.timezone,now());
      v_local_time:=v_local::time;
      if r.ticket_dnd_start<r.ticket_dnd_end then
        v_in_dnd:=v_local_time>=r.ticket_dnd_start and v_local_time<r.ticket_dnd_end;
      else
        v_in_dnd:=v_local_time>=r.ticket_dnd_start or v_local_time<r.ticket_dnd_end;
      end if;
      if v_in_dnd then
        v_end_date:=v_local::date;
        if r.ticket_dnd_start>r.ticket_dnd_end and v_local_time>=r.ticket_dnd_start then
          v_end_date:=v_end_date+1;
        end if;
        v_next_allowed:=(v_end_date+r.ticket_dnd_end) at time zone r.timezone;
        update public.telegram_notification_deliveries
        set next_attempt_at=greatest(v_next_allowed,now()+interval '1 minute'),updated_at=now()
        where id=r.id;
        continue;
      end if;
    end if;
    update public.telegram_notification_deliveries
    set status='sending',attempt_count=attempt_count+1,updated_at=now()
    where id=r.id;
    v_items:=v_items||jsonb_build_array(jsonb_build_object(
      'id',r.id,'chat_id',r.chat_id,'category',r.category,'payload',r.payload,'attempt_count',r.attempt_count+1
    ));
  end loop;
  return v_items;
end; $$;

create or replace function public.notification_finish_delivery(
  p_delivery_id uuid,p_success boolean,p_error text default null
)
returns boolean language plpgsql security definer
set search_path=public,pg_temp
as $$
declare v_attempts integer;
begin
  select attempt_count into v_attempts from public.telegram_notification_deliveries
  where id=p_delivery_id and status='sending' for update;
  if not found then return false; end if;
  if p_success then
    update public.telegram_notification_deliveries
    set status='sent',sent_at=now(),last_error=null,updated_at=now()
    where id=p_delivery_id;
  else
    update public.telegram_notification_deliveries
    set status=case when v_attempts>=5 then 'failed' else 'queued' end,
      next_attempt_at=now()+make_interval(mins=>least(1440,power(2,v_attempts)::integer)),
      last_error=left(coalesce(p_error,'Telegram delivery failed'),500),updated_at=now()
    where id=p_delivery_id;
  end if;
  return true;
end; $$;

revoke all on function public.notification_verify_worker_secret(text) from public,anon,authenticated;
revoke all on function public.notification_enqueue_ticket_warnings() from public,anon,authenticated;
revoke all on function public.notification_process_due_ticket_recoveries() from public,anon,authenticated;
revoke all on function public.notification_enqueue_store_updates() from public,anon,authenticated;
revoke all on function public.notification_claim_deliveries() from public,anon,authenticated;
revoke all on function public.notification_finish_delivery(uuid,boolean,text) from public,anon,authenticated;
grant execute on function public.notification_verify_worker_secret(text) to service_role;
grant execute on function public.notification_enqueue_ticket_warnings() to service_role;
grant execute on function public.notification_process_due_ticket_recoveries() to service_role;
grant execute on function public.notification_enqueue_store_updates() to service_role;
grant execute on function public.notification_claim_deliveries() to service_role;
grant execute on function public.notification_finish_delivery(uuid,boolean,text) to service_role;

select cron.schedule('telegram-notifications-worker','* * * * *',$job$
  select net.http_post(
    url:='https://jhhrjtsgippmucbdwlei.supabase.co/functions/v1/telegram-notifications-worker',
    headers:=jsonb_build_object(
      'content-type','application/json',
      'x-notification-worker-secret',
      (select decrypted_secret from vault.decrypted_secrets where name='telegram_notifications_worker_secret')
    ),
    body:=jsonb_build_object('scheduled_at',now()),
    timeout_milliseconds:=10000
  ) as request_id;
$job$);
