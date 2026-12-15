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
  v_each_due boolean;
  v_full_due boolean;
begin
  for r in
    select ts.telegram_user_id,ts.current_tickets,ts.max_tickets,ts.next_ticket_at,
      s.ticket_each_warning_minutes,s.ticket_full_warning_minutes
    from public.telegram_ticket_state ts
    join public.telegram_notification_settings s using(telegram_user_id)
    where s.ticket_notifications_enabled=true and ts.max_tickets is not null
      and ts.current_tickets<ts.max_tickets and ts.next_ticket_at is not null
      and ts.next_ticket_at>now()-interval '1 minute'
  loop
    v_full_at:=r.next_ticket_at+make_interval(mins=>((r.max_tickets-r.current_tickets-1)*55));
    v_each_warning_at:=null; v_full_warning_at:=null;
    if r.ticket_each_warning_minutes is not null then
      v_each_warning_at:=r.next_ticket_at-make_interval(mins=>r.ticket_each_warning_minutes);
    end if;
    if r.ticket_full_warning_minutes is not null then
      v_full_warning_at:=v_full_at-make_interval(mins=>r.ticket_full_warning_minutes);
    end if;
    v_each_due:=v_each_warning_at is not null and now()>=v_each_warning_at
      and (now()<r.next_ticket_at or (r.ticket_each_warning_minutes=0 and now()<=r.next_ticket_at+interval '1 minute'));
    v_full_due:=v_full_warning_at is not null and now()>=v_full_warning_at
      and (now()<v_full_at or (r.ticket_full_warning_minutes=0 and now()<=v_full_at+interval '1 minute'));
    v_combined:=v_each_due and v_full_due and v_full_at=r.next_ticket_at
      and v_each_warning_at=v_full_warning_at;
    if v_combined then
      v_key:='ticket-full:'||r.telegram_user_id||':'||to_char(v_full_at at time zone 'UTC','YYYYMMDDHH24MISS');
      v_text:='Скоро восстановится последний билет — запас станет полным.';
      insert into public.telegram_notification_deliveries(telegram_user_id,category,dedupe_key,payload,scheduled_at,next_attempt_at)
      values(r.telegram_user_id,'ticket_full_warning',v_key,jsonb_build_object('text',v_text,'timer_at',r.next_ticket_at),v_each_warning_at,now())
      on conflict(telegram_user_id,dedupe_key) do nothing;
      if found then v_added:=v_added+1; end if;
    else
      if v_each_due then
        v_key:='ticket-each:'||r.telegram_user_id||':'||to_char(r.next_ticket_at at time zone 'UTC','YYYYMMDDHH24MISS');
        v_text:='Скоро восстановится следующий билет.';
        insert into public.telegram_notification_deliveries(telegram_user_id,category,dedupe_key,payload,scheduled_at,next_attempt_at)
        values(r.telegram_user_id,'ticket_restored_warning',v_key,jsonb_build_object('text',v_text,'timer_at',r.next_ticket_at),v_each_warning_at,now())
        on conflict(telegram_user_id,dedupe_key) do nothing;
        if found then v_added:=v_added+1; end if;
      end if;
      if v_full_due then
        v_key:='ticket-full:'||r.telegram_user_id||':'||to_char(v_full_at at time zone 'UTC','YYYYMMDDHH24MISS');
        v_text:='Скоро запас билетов заполнится полностью.';
        insert into public.telegram_notification_deliveries(telegram_user_id,category,dedupe_key,payload,scheduled_at,next_attempt_at)
        values(r.telegram_user_id,'ticket_full_warning',v_key,jsonb_build_object('text',v_text,'timer_at',v_full_at),v_full_warning_at,now())
        on conflict(telegram_user_id,dedupe_key) do nothing;
        if found then v_added:=v_added+1; end if;
      end if;
    end if;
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
      coalesce(s.timezone,'UTC') as timezone,
      coalesce(s.ticket_notifications_enabled,false) as ticket_notifications_enabled,
      coalesce(s.store_notifications_enabled,false) as store_notifications_enabled,
      coalesce(s.ticket_dnd_enabled,false) as ticket_dnd_enabled,
      s.ticket_dnd_start,s.ticket_dnd_end
    from public.telegram_notification_deliveries d
    join public.telegram_notification_users u using(telegram_user_id)
    left join public.telegram_notification_settings s using(telegram_user_id)
    where d.scheduled_at<=now() and (
      (d.status in('queued','failed') and d.next_attempt_at<=now())
      or (d.status='sending' and d.updated_at<=now()-interval '10 minutes' and d.next_attempt_at<=now())
    )
    order by d.scheduled_at,d.created_at
    limit 50 for update of d skip locked
  loop
    if r.category<>'store_update' and not r.ticket_notifications_enabled then
      update public.telegram_notification_deliveries set status='failed',next_attempt_at='infinity'::timestamptz,
        last_error='Ticket notifications disabled',updated_at=now() where id=r.id;
      continue;
    end if;
    if r.category='store_update' and not r.store_notifications_enabled then
      update public.telegram_notification_deliveries set status='failed',next_attempt_at='infinity'::timestamptz,
        last_error='Store notifications disabled',updated_at=now() where id=r.id;
      continue;
    end if;
    v_in_dnd:=false;
    if r.category<>'store_update' and r.ticket_dnd_enabled and r.ticket_dnd_start is not null and r.ticket_dnd_end is not null then
      v_local:=timezone(r.timezone,now()); v_local_time:=v_local::time;
      if r.ticket_dnd_start<r.ticket_dnd_end then v_in_dnd:=v_local_time>=r.ticket_dnd_start and v_local_time<r.ticket_dnd_end;
      else v_in_dnd:=v_local_time>=r.ticket_dnd_start or v_local_time<r.ticket_dnd_end; end if;
      if v_in_dnd then
        v_end_date:=v_local::date;
        if r.ticket_dnd_start>r.ticket_dnd_end and v_local_time>=r.ticket_dnd_start then v_end_date:=v_end_date+1; end if;
        v_next_allowed:=(v_end_date+r.ticket_dnd_end) at time zone r.timezone;
        update public.telegram_notification_deliveries
        set next_attempt_at=greatest(v_next_allowed,now()+interval '1 minute'),updated_at=now()
        where id=r.id;
        continue;
      end if;
    end if;
    update public.telegram_notification_deliveries set status='sending',attempt_count=attempt_count+1,updated_at=now() where id=r.id;
    v_items:=v_items||jsonb_build_array(jsonb_build_object('id',r.id,'chat_id',r.chat_id,'category',r.category,'payload',r.payload,'attempt_count',r.attempt_count+1));
  end loop;
  return v_items;
end; $$;

create or replace function public.notification_finish_delivery(p_delivery_id uuid,p_success boolean,p_error text default null)
returns boolean language plpgsql security definer
set search_path=public,pg_temp
as $$
declare v_attempts integer;
begin
  select attempt_count into v_attempts from public.telegram_notification_deliveries
  where id=p_delivery_id and status='sending' for update;
  if not found then return false; end if;
  if p_success then
    update public.telegram_notification_deliveries set status='sent',sent_at=now(),last_error=null,updated_at=now() where id=p_delivery_id;
  elsif v_attempts>=5 then
    update public.telegram_notification_deliveries set status='failed',next_attempt_at='infinity'::timestamptz,
      last_error=left(coalesce(p_error,'Telegram delivery failed'),500),updated_at=now() where id=p_delivery_id;
  else
    update public.telegram_notification_deliveries set status='queued',
      next_attempt_at=now()+make_interval(mins=>least(60,power(2,v_attempts)::integer)),
      last_error=left(coalesce(p_error,'Telegram delivery failed'),500),updated_at=now() where id=p_delivery_id;
  end if;
  return true;
end; $$;

revoke all on function public.notification_enqueue_ticket_warnings() from public,anon,authenticated;
revoke all on function public.notification_claim_deliveries() from public,anon,authenticated;
revoke all on function public.notification_finish_delivery(uuid,boolean,text) from public,anon,authenticated;
grant execute on function public.notification_enqueue_ticket_warnings() to service_role;
grant execute on function public.notification_claim_deliveries() to service_role;
grant execute on function public.notification_finish_delivery(uuid,boolean,text) to service_role;
