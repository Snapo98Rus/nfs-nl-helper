create table if not exists public.telegram_notification_users (
  telegram_user_id text primary key,
  chat_id text not null unique,
  username text,
  first_name text,
  last_name text,
  bot_started_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.telegram_notification_users enable row level security;

revoke all on table public.telegram_notification_users from public, anon, authenticated;
grant all on table public.telegram_notification_users to service_role;

create index if not exists telegram_notification_users_bot_started_at_idx
  on public.telegram_notification_users (bot_started_at desc);
