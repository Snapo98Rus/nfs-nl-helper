-- Add second-precision synchronization for per-event ticket timers.
-- Keep the existing minute-based RPC intact for older clients.
create or replace function public.notification_sync_event_ticket_state_seconds(
  p_telegram_user_id text,
  p_car_id text,
  p_event_id text,
  p_current_tickets integer,
  p_max_tickets integer,
  p_seconds_until_next integer default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_state public.telegram_event_notification_state%rowtype;
begin
  if p_car_id is null or length(btrim(p_car_id)) not between 1 and 160
    or p_event_id is null or length(btrim(p_event_id)) not between 1 and 160
    or p_current_tickets is null or p_max_tickets is null
    or p_current_tickets < 0 or p_max_tickets < 1 or p_current_tickets > p_max_tickets
    or (p_seconds_until_next is not null and p_seconds_until_next not between 0 and 3300) then
    raise exception 'invalid_ticket_counts' using errcode='22023';
  end if;

  insert into public.telegram_event_notification_state
    (telegram_user_id, car_id, event_id, current_tickets, max_tickets, next_ticket_at, last_synced_at, last_sync_source)
  values (
    p_telegram_user_id,
    p_car_id,
    p_event_id,
    p_current_tickets,
    p_max_tickets,
    case
      when p_current_tickets < p_max_tickets and p_seconds_until_next is not null
        then now() + make_interval(secs => p_seconds_until_next)
      else null
    end,
    now(),
    'app'
  )
  on conflict (telegram_user_id, car_id, event_id) do update set
    current_tickets = excluded.current_tickets,
    max_tickets = excluded.max_tickets,
    next_ticket_at = excluded.next_ticket_at,
    last_synced_at = now(),
    last_sync_source = 'app',
    updated_at = now()
  returning * into v_state;

  return to_jsonb(v_state);
end;
$function$;

revoke all on function public.notification_sync_event_ticket_state_seconds(text, text, text, integer, integer, integer) from public, anon, authenticated;
grant execute on function public.notification_sync_event_ticket_state_seconds(text, text, text, integer, integer, integer) to service_role;
