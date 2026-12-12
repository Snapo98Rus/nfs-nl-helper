create table if not exists public.event_cash_attempts (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null,
  telegram_user_id text not null check (telegram_user_id <> ''),
  amount integer not null check (amount between 1 and 1000000),
  created_at timestamptz not null default now()
);

create index if not exists event_cash_attempts_event_id_idx
  on public.event_cash_attempts (event_id);
create index if not exists event_cash_attempts_user_event_idx
  on public.event_cash_attempts (telegram_user_id, event_id, created_at desc);

alter table public.event_cash_attempts enable row level security;

create policy event_cash_attempts_select_own
  on public.event_cash_attempts for select to anon, authenticated
  using (request_telegram_user_id() <> '' and telegram_user_id = request_telegram_user_id());

create policy event_cash_attempts_insert_own
  on public.event_cash_attempts for insert to anon, authenticated
  with check (request_telegram_user_id() <> '' and telegram_user_id = request_telegram_user_id());

create policy event_cash_attempts_update_own
  on public.event_cash_attempts for update to anon, authenticated
  using (request_telegram_user_id() <> '' and telegram_user_id = request_telegram_user_id())
  with check (request_telegram_user_id() <> '' and telegram_user_id = request_telegram_user_id());

create policy event_cash_attempts_delete_own
  on public.event_cash_attempts for delete to anon, authenticated
  using (request_telegram_user_id() <> '' and telegram_user_id = request_telegram_user_id());

grant select, insert, update, delete on public.event_cash_attempts to anon, authenticated;

create or replace function public.enforce_event_cash_attempt_limit()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
declare
  attempt_count integer;
begin
  if tg_op = 'UPDATE' then
    if new.id <> old.id
      or new.event_id <> old.event_id
      or new.telegram_user_id <> old.telegram_user_id then
      raise exception 'Attempt identity cannot be changed';
    end if;
    return new;
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended(new.telegram_user_id || ':' || new.event_id::text, 0)
  );

  select count(*) into attempt_count
  from public.event_cash_attempts
  where telegram_user_id = new.telegram_user_id
    and event_id = new.event_id;

  if attempt_count >= 24 then
    raise exception 'Maximum 24 attempts per player per event';
  end if;

  return new;
end;
$$;

create trigger event_cash_attempts_limit_trigger
before insert or update on public.event_cash_attempts
for each row execute function public.enforce_event_cash_attempt_limit();

create or replace function public.get_event_cash_stats(p_event_ids uuid[])
returns table (
  event_id uuid,
  average_amount numeric,
  median_amount numeric,
  min_amount integer,
  max_amount integer,
  player_count bigint,
  attempt_count bigint,
  average_player_amount numeric
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  with scoped as (
    select a.event_id, a.telegram_user_id, a.amount
    from public.event_cash_attempts a
    where a.event_id = any(coalesce(p_event_ids, array[]::uuid[]))
  ),
  per_player as (
    select s.event_id, s.telegram_user_id, avg(s.amount)::numeric as player_average
    from scoped s
    group by s.event_id, s.telegram_user_id
  )
  select
    s.event_id,
    round(avg(s.amount)::numeric, 2) as average_amount,
    percentile_cont(0.5) within group (order by s.amount)::numeric as median_amount,
    min(s.amount)::integer as min_amount,
    max(s.amount)::integer as max_amount,
    count(distinct s.telegram_user_id)::bigint as player_count,
    count(*)::bigint as attempt_count,
    round(avg(p.player_average)::numeric, 2) as average_player_amount
  from scoped s
  join per_player p
    on p.event_id = s.event_id
   and p.telegram_user_id = s.telegram_user_id
  group by s.event_id;
$$;

revoke all on function public.get_event_cash_stats(uuid[]) from public;
grant execute on function public.get_event_cash_stats(uuid[]) to anon, authenticated;

update public.cars_templates c
set daily_sub_events = coalesce((
  select jsonb_object_agg(day_key, event_list)
  from (
    select
      day_entry.key as day_key,
      jsonb_agg(
        case
          when jsonb_typeof(event_entry.value) = 'object'
            and coalesce(event_entry.value->>'eventId', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
          then event_entry.value
          else coalesce(event_entry.value, '{}'::jsonb)
            || jsonb_build_object('eventId', gen_random_uuid()::text)
        end
        order by event_entry.ordinality
      ) as event_list
    from jsonb_each(
      case when jsonb_typeof(c.daily_sub_events) = 'object' then c.daily_sub_events else '{}'::jsonb end
    ) as day_entry
    cross join lateral jsonb_array_elements(
      case when jsonb_typeof(day_entry.value) = 'array' then day_entry.value else '[]'::jsonb end
    ) with ordinality as event_entry(value, ordinality)
    group by day_entry.key
  ) normalized_days
), '{}'::jsonb);
