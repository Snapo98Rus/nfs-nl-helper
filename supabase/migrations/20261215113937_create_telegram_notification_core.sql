create table if not exists public.telegram_notification_settings (
  telegram_user_id text primary key references public.telegram_notification_users(telegram_user_id) on delete cascade,
  timezone text not null default 'UTC',
  ticket_notifications_enabled boolean not null default false,
  ticket_each_warning_minutes smallint,
  ticket_full_warning_minutes smallint,
  ticket_dnd_enabled boolean not null default false,
  ticket_dnd_start time,
  ticket_dnd_end time,
  store_notifications_enabled boolean not null default false,
  store_window_start time,
  store_window_end time,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint telegram_notification_settings_timezone_check check (length(btrim(timezone)) between 1 and 100),
  constraint telegram_notification_settings_each_warning_check check (ticket_each_warning_minutes is null or ticket_each_warning_minutes between 0 and 180),
  constraint telegram_notification_settings_full_warning_check check (ticket_full_warning_minutes is null or ticket_full_warning_minutes between 0 and 180),
  constraint telegram_notification_settings_dnd_window_check check (
    (ticket_dnd_start is null and ticket_dnd_end is null)
    or (ticket_dnd_start is not null and ticket_dnd_end is not null and ticket_dnd_start <> ticket_dnd_end)
  ),
  constraint telegram_notification_settings_dnd_enabled_check check (
    not ticket_dnd_enabled or (ticket_dnd_start is not null and ticket_dnd_end is not null)
  ),
  constraint telegram_notification_settings_store_window_check check (
    (store_window_start is null and store_window_end is null)
    or (store_window_start is not null and store_window_end is not null and store_window_start <> store_window_end)
  ),
  constraint telegram_notification_settings_store_enabled_check check (
    not store_notifications_enabled or (store_window_start is not null and store_window_end is not null)
  )
);

create table if not exists public.telegram_ticket_state (
  telegram_user_id text primary key references public.telegram_notification_users(telegram_user_id) on delete cascade,
  current_tickets integer not null default 0 check (current_tickets >= 0),
  max_tickets integer check (max_tickets is null or max_tickets > 0),
  next_ticket_at timestamptz,
  last_accelerated_at timestamptz,
  last_synced_at timestamptz,
  last_sync_source text check (last_sync_source is null or last_sync_source in ('app', 'bot')),
  updated_at timestamptz not null default now(),
  constraint telegram_ticket_state_current_limit_check check (max_tickets is null or current_tickets <= max_tickets)
);

create index if not exists telegram_ticket_state_next_ticket_idx
  on public.telegram_ticket_state(next_ticket_at) where next_ticket_at is not null;

create table if not exists public.telegram_notification_event_snapshots (
  id uuid primary key default gen_random_uuid(),
  telegram_user_id text not null references public.telegram_notification_users(telegram_user_id) on delete cascade,
  car_id text not null,
  event_id text not null,
  car_name text not null,
  event_name text not null,
  snapshot jsonb not null default '{}'::jsonb,
  is_active boolean not null default true,
  calculated_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (telegram_user_id, car_id, event_id),
  constraint telegram_notification_event_snapshots_snapshot_object_check check (jsonb_typeof(snapshot) = 'object')
);

create index if not exists telegram_notification_event_snapshots_active_idx
  on public.telegram_notification_event_snapshots(telegram_user_id, is_active, updated_at desc);

create table if not exists public.telegram_notification_deliveries (
  id uuid primary key default gen_random_uuid(),
  telegram_user_id text not null references public.telegram_notification_users(telegram_user_id) on delete cascade,
  category text not null check (category in ('ticket_cycle_started','ticket_restored_warning','ticket_full_warning','store_update')),
  dedupe_key text not null,
  payload jsonb not null default '{}'::jsonb,
  status text not null default 'queued' check (status in ('queued','sending','sent','failed')),
  scheduled_at timestamptz not null default now(),
  next_attempt_at timestamptz not null default now(),
  attempt_count integer not null default 0 check (attempt_count >= 0),
  last_error text,
  sent_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (telegram_user_id, dedupe_key),
  constraint telegram_notification_deliveries_payload_object_check check (jsonb_typeof(payload) = 'object')
);

create index if not exists telegram_notification_deliveries_queue_idx
  on public.telegram_notification_deliveries(status, next_attempt_at, scheduled_at)
  where status in ('queued','failed');
create index if not exists telegram_notification_deliveries_user_created_idx
  on public.telegram_notification_deliveries(telegram_user_id, created_at desc);

alter table public.telegram_notification_settings enable row level security;
alter table public.telegram_ticket_state enable row level security;
alter table public.telegram_notification_event_snapshots enable row level security;
alter table public.telegram_notification_deliveries enable row level security;

revoke all on table public.telegram_notification_settings, public.telegram_ticket_state,
  public.telegram_notification_event_snapshots, public.telegram_notification_deliveries
from public, anon, authenticated;

grant all on table public.telegram_notification_settings, public.telegram_ticket_state,
  public.telegram_notification_event_snapshots, public.telegram_notification_deliveries
to service_role;
