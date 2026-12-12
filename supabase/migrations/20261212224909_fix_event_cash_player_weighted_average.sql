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
  ),
  attempt_stats as (
    select
      s.event_id,
      round(avg(s.amount)::numeric, 2) as average_amount,
      percentile_cont(0.5) within group (order by s.amount)::numeric as median_amount,
      min(s.amount)::integer as min_amount,
      max(s.amount)::integer as max_amount,
      count(distinct s.telegram_user_id)::bigint as player_count,
      count(*)::bigint as attempt_count
    from scoped s
    group by s.event_id
  ),
  player_stats as (
    select p.event_id, round(avg(p.player_average)::numeric, 2) as average_player_amount
    from per_player p
    group by p.event_id
  )
  select
    a.event_id,
    a.average_amount,
    a.median_amount,
    a.min_amount,
    a.max_amount,
    a.player_count,
    a.attempt_count,
    p.average_player_amount
  from attempt_stats a
  join player_stats p using (event_id);
$$;

revoke all on function public.get_event_cash_stats(uuid[]) from public;
grant execute on function public.get_event_cash_stats(uuid[]) to anon, authenticated;
