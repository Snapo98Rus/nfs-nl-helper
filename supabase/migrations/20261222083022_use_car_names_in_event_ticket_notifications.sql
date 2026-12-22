-- Use the saved human-readable car name in per-event Telegram notifications.
-- car_id/event_id remain technical identifiers for joins and deduplication.

create or replace function public.notification_enqueue_event_ticket_warnings()
returns integer
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  r record;
  v_added integer := 0;
  v_full timestamptz;
  v_warn timestamptz;
  v_key text;
begin
  for r in
    select
      t.*,
      coalesce(nullif(btrim(e.car_name), ''), t.car_id) as display_car_name,
      s.ticket_each_warning_minutes,
      s.ticket_full_warning_minutes
    from public.telegram_event_notification_state t
    join public.telegram_notification_settings s using (telegram_user_id)
    left join public.telegram_notification_event_snapshots e
      on e.telegram_user_id = t.telegram_user_id
      and e.car_id = t.car_id
      and e.event_id = t.event_id
    where s.ticket_notifications_enabled = true
      and t.max_tickets is not null
      and t.current_tickets < t.max_tickets
      and t.next_ticket_at > now() - interval '1 minute'
  loop
    v_full := r.next_ticket_at + make_interval(mins => ((r.max_tickets - r.current_tickets - 1) * 55));

    if r.ticket_each_warning_minutes is not null then
      v_warn := r.next_ticket_at - make_interval(mins => r.ticket_each_warning_minutes);
      if now() >= v_warn and now() < r.next_ticket_at then
        v_key := 'event-ticket-each:' || r.car_id || ':' || r.event_id || ':' || extract(epoch from r.next_ticket_at)::bigint;
        insert into public.telegram_notification_deliveries
          (telegram_user_id, category, dedupe_key, payload, scheduled_at, next_attempt_at)
        values (
          r.telegram_user_id,
          'ticket_restored_warning',
          v_key,
          jsonb_build_object(
            'text', '[' || r.display_car_name || '] Скоро восстановится следующий билет.',
            'car_name', r.display_car_name,
            'car_id', r.car_id,
            'event_id', r.event_id
          ),
          v_warn,
          now()
        )
        on conflict (telegram_user_id, dedupe_key) do nothing;
        if found then v_added := v_added + 1; end if;
      end if;
    end if;

    if r.ticket_full_warning_minutes is not null then
      v_warn := v_full - make_interval(mins => r.ticket_full_warning_minutes);
      if now() >= v_warn and now() < v_full then
        v_key := 'event-ticket-full:' || r.car_id || ':' || r.event_id || ':' || extract(epoch from v_full)::bigint;
        insert into public.telegram_notification_deliveries
          (telegram_user_id, category, dedupe_key, payload, scheduled_at, next_attempt_at)
        values (
          r.telegram_user_id,
          'ticket_full_warning',
          v_key,
          jsonb_build_object(
            'text', '[' || r.display_car_name || '] Скоро запас билетов заполнится полностью.',
            'car_name', r.display_car_name,
            'car_id', r.car_id,
            'event_id', r.event_id
          ),
          v_warn,
          now()
        )
        on conflict (telegram_user_id, dedupe_key) do nothing;
        if found then v_added := v_added + 1; end if;
      end if;
    end if;
  end loop;

  return v_added;
end;
$function$;


create or replace function public.notification_enqueue_event_day_notifications()
returns integer
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  r record;
  v_day integer;
  v_text text;
  v_key text;
  v_added integer := 0;
begin
  for r in
    select
      t.*,
      coalesce(nullif(btrim(e.car_name), ''), t.car_id) as display_car_name
    from public.telegram_event_notification_state t
    left join public.telegram_notification_event_snapshots e
      on e.telegram_user_id = t.telegram_user_id
      and e.car_id = t.car_id
      and e.event_id = t.event_id
    where t.event_started_at is not null
      and t.event_started_at <= now()
  loop
    if r.event_days = 7 and now() >= r.event_started_at + interval '5 days' then
      v_day := 7;
    else
      v_day := least(r.event_days, 1 + floor(extract(epoch from (now() - r.event_started_at)) / 86400)::integer);
    end if;

    if v_day <= r.last_notified_day then continue; end if;

    if r.event_days = 7 and v_day = 7 then
      v_text := 'Открылись дни 6 и 7 события.';
    else
      v_text := 'Открылся день ' || v_day::text || ' события.';
    end if;

    v_key := 'event-day:' || r.car_id || ':' || r.event_id || ':' || v_day::text || ':' ||
      to_char(r.event_started_at at time zone 'UTC', 'YYYYMMDDHH24MISS');

    insert into public.telegram_notification_deliveries
      (telegram_user_id, category, dedupe_key, payload, scheduled_at, next_attempt_at)
    values (
      r.telegram_user_id,
      'event_day_started',
      v_key,
      jsonb_build_object(
        'text', r.display_car_name || E'\n' || v_text,
        'car_name', r.display_car_name,
        'car_id', r.car_id,
        'event_id', r.event_id,
        'day', v_day
      ),
      now(),
      now()
    )
    on conflict (telegram_user_id, dedupe_key) do nothing;

    update public.telegram_event_notification_state
    set last_notified_day = v_day, updated_at = now()
    where telegram_user_id = r.telegram_user_id
      and car_id = r.car_id
      and event_id = r.event_id;

    if found then v_added := v_added + 1; end if;
  end loop;

  return v_added;
end;
$function$;

revoke all on function public.notification_enqueue_event_ticket_warnings() from public, anon, authenticated;
revoke all on function public.notification_enqueue_event_day_notifications() from public, anon, authenticated;
grant execute on function public.notification_enqueue_event_ticket_warnings() to service_role;
grant execute on function public.notification_enqueue_event_day_notifications() to service_role;
