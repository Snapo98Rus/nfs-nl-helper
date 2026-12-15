create or replace function public.notification_process_due_ticket_recoveries()
returns integer language plpgsql security definer
set search_path=public,pg_temp
as $$
declare v_count integer:=0;
begin
  with due as (
    select telegram_user_id,current_tickets,max_tickets,next_ticket_at,
      (1+floor(extract(epoch from(now()-next_ticket_at))/3300))::integer as cycles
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
    returning ts.telegram_user_id,due.next_ticket_at as old_timer_at
  ),
  deleted as (
    delete from public.telegram_notification_deliveries d
    using updated u
    where d.telegram_user_id=u.telegram_user_id
      and d.category in('ticket_restored_warning','ticket_full_warning')
      and d.status in('queued','failed')
      and (d.payload->>'timer_at' is null
        or (d.payload->>'timer_at')::timestamptz is distinct from u.old_timer_at)
    returning d.id
  )
  select count(*)::integer into v_count from updated;
  return v_count;
end; $$;
revoke all on function public.notification_process_due_ticket_recoveries() from public,anon,authenticated;
grant execute on function public.notification_process_due_ticket_recoveries() to service_role;
