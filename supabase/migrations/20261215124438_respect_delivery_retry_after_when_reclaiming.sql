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
      update public.telegram_notification_deliveries set status='failed',next_attempt_at='infinity'::timestamptz,last_error='Ticket notifications disabled',updated_at=now() where id=r.id;
      continue;
    end if;
    if r.category='store_update' and not r.store_notifications_enabled then
      update public.telegram_notification_deliveries set status='failed',next_attempt_at='infinity'::timestamptz,last_error='Store notifications disabled',updated_at=now() where id=r.id;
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
        update public.telegram_notification_deliveries set next_attempt_at=greatest(v_next_allowed,now()+interval '1 minute'),updated_at=now() where id=r.id;
        continue;
      end if;
    end if;
    update public.telegram_notification_deliveries set status='sending',attempt_count=attempt_count+1,updated_at=now() where id=r.id;
    v_items:=v_items||jsonb_build_array(jsonb_build_object('id',r.id,'chat_id',r.chat_id,'category',r.category,'payload',r.payload,'attempt_count',r.attempt_count+1));
  end loop;
  return v_items;
end; $$;
revoke all on function public.notification_claim_deliveries() from public,anon,authenticated;
grant execute on function public.notification_claim_deliveries() to service_role;
