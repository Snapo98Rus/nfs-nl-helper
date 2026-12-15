create or replace function public.notification_spend_ticket(
  p_telegram_user_id text,
  p_source text default 'app'
)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_state public.telegram_ticket_state%rowtype;
  v_current integer;
  v_next timestamptz;
  v_recovered integer;
  v_elapsed_seconds double precision;
begin
  if p_source not in ('app','bot') then raise exception 'invalid_ticket_source' using errcode='22023'; end if;
  select * into v_state from public.telegram_ticket_state
  where telegram_user_id=p_telegram_user_id for update;
  if not found then raise exception 'ticket_state_not_initialized' using errcode='P0002'; end if;
  if v_state.max_tickets is null then raise exception 'ticket_maximum_not_initialized' using errcode='22023'; end if;
  v_current:=v_state.current_tickets;
  v_next:=v_state.next_ticket_at;
  if v_next is not null and v_next<=now() and v_current<v_state.max_tickets then
    v_elapsed_seconds:=extract(epoch from (now()-v_next));
    v_recovered:=1+floor(v_elapsed_seconds/3300)::integer;
    v_current:=least(v_state.max_tickets,v_current+v_recovered);
    if v_current>=v_state.max_tickets then v_next:=null;
    else v_next:=v_next+make_interval(secs=>(v_recovered*3300)::double precision); end if;
  end if;
  if v_current<=0 then raise exception 'no_tickets_available' using errcode='22023'; end if;
  v_current:=v_current-1;
  if v_current<v_state.max_tickets and v_next is null then v_next:=now()+interval '55 minutes'; end if;
  update public.telegram_ticket_state set current_tickets=v_current,next_ticket_at=v_next,
    last_synced_at=now(),last_sync_source=p_source,updated_at=now()
  where telegram_user_id=p_telegram_user_id returning * into v_state;
  return to_jsonb(v_state);
end; $$;

create or replace function public.notification_accelerate_ticket(
  p_telegram_user_id text,
  p_source text default 'app'
)
returns jsonb language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_state public.telegram_ticket_state%rowtype;
  v_remaining_seconds double precision;
  v_next timestamptz;
begin
  if p_source not in ('app','bot') then raise exception 'invalid_ticket_source' using errcode='22023'; end if;
  select * into v_state from public.telegram_ticket_state
  where telegram_user_id=p_telegram_user_id for update;
  if not found then raise exception 'ticket_state_not_initialized' using errcode='P0002'; end if;
  if v_state.max_tickets is null or v_state.current_tickets>=v_state.max_tickets then
    raise exception 'ticket_recovery_not_running' using errcode='22023';
  end if;
  if v_state.next_ticket_at is null then raise exception 'ticket_timer_not_initialized' using errcode='22023'; end if;
  v_remaining_seconds:=extract(epoch from (v_state.next_ticket_at-now()));
  if v_remaining_seconds<=0 then raise exception 'ticket_due_already' using errcode='22023'; end if;
  v_next:=now()+make_interval(secs=>(v_remaining_seconds*0.75)::double precision);
  update public.telegram_ticket_state set next_ticket_at=v_next,last_accelerated_at=now(),
    last_synced_at=now(),last_sync_source=p_source,updated_at=now()
  where telegram_user_id=p_telegram_user_id returning * into v_state;
  return to_jsonb(v_state);
end; $$;

revoke all on function public.notification_spend_ticket(text,text) from public,anon,authenticated;
revoke all on function public.notification_accelerate_ticket(text,text) from public,anon,authenticated;
grant execute on function public.notification_spend_ticket(text,text) to service_role;
grant execute on function public.notification_accelerate_ticket(text,text) to service_role;
