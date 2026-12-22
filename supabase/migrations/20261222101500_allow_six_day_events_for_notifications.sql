alter table public.telegram_event_notification_state
  drop constraint if exists telegram_event_notification_state_event_days_check;

alter table public.telegram_event_notification_state
  add constraint telegram_event_notification_state_event_days_check
  check (event_days in (5, 6, 7));
