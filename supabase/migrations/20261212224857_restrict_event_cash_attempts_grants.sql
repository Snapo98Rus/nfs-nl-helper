revoke all on table public.event_cash_attempts from anon, authenticated;
grant select, insert, update, delete on table public.event_cash_attempts to anon, authenticated;
revoke all on function public.enforce_event_cash_attempt_limit() from public, anon, authenticated;
revoke all on function public.get_event_cash_stats(uuid[]) from public;
grant execute on function public.get_event_cash_stats(uuid[]) to anon, authenticated;
