create table if not exists public.telegram_ticket_action_updates (
  telegram_update_id bigint primary key,
  telegram_user_id text not null references public.telegram_notification_users(telegram_user_id) on delete cascade,
  action text not null check (action in ('spend','accelerate')),
  result jsonb not null,
  created_at timestamptz not null default now(),
  constraint telegram_ticket_action_updates_result_object_check check (jsonb_typeof(result)='object')
);
create index if not exists telegram_ticket_action_updates_user_created_idx
  on public.telegram_ticket_action_updates(telegram_user_id,created_at desc);
alter table public.telegram_ticket_action_updates enable row level security;
revoke all on table public.telegram_ticket_action_updates from public,anon,authenticated;
grant all on table public.telegram_ticket_action_updates to service_role;

create or replace function public.notification_spend_ticket_once(
  p_telegram_user_id text,p_source text,p_telegram_update_id bigint
)
returns jsonb language plpgsql security definer
set search_path=public,pg_temp
as $$
declare v_existing public.telegram_ticket_action_updates%rowtype; v_result jsonb;
begin
  if p_telegram_update_id is null or p_telegram_update_id<0 then
    raise exception 'invalid_telegram_update_id' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_telegram_update_id::text,0));
  select * into v_existing from public.telegram_ticket_action_updates where telegram_update_id=p_telegram_update_id;
  if found then
    if v_existing.telegram_user_id<>p_telegram_user_id or v_existing.action<>'spend' then
      raise exception 'telegram_update_action_mismatch' using errcode='22023';
    end if;
    return v_existing.result;
  end if;
  v_result:=public.notification_spend_ticket(p_telegram_user_id,p_source);
  insert into public.telegram_ticket_action_updates(telegram_update_id,telegram_user_id,action,result)
  values(p_telegram_update_id,p_telegram_user_id,'spend',v_result);
  return v_result;
end; $$;

create or replace function public.notification_accelerate_ticket_once(
  p_telegram_user_id text,p_source text,p_telegram_update_id bigint
)
returns jsonb language plpgsql security definer
set search_path=public,pg_temp
as $$
declare v_existing public.telegram_ticket_action_updates%rowtype; v_result jsonb;
begin
  if p_telegram_update_id is null or p_telegram_update_id<0 then
    raise exception 'invalid_telegram_update_id' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_telegram_update_id::text,0));
  select * into v_existing from public.telegram_ticket_action_updates where telegram_update_id=p_telegram_update_id;
  if found then
    if v_existing.telegram_user_id<>p_telegram_user_id or v_existing.action<>'accelerate' then
      raise exception 'telegram_update_action_mismatch' using errcode='22023';
    end if;
    return v_existing.result;
  end if;
  v_result:=public.notification_accelerate_ticket(p_telegram_user_id,p_source);
  insert into public.telegram_ticket_action_updates(telegram_update_id,telegram_user_id,action,result)
  values(p_telegram_update_id,p_telegram_user_id,'accelerate',v_result);
  return v_result;
end; $$;

revoke all on function public.notification_spend_ticket_once(text,text,bigint) from public,anon,authenticated;
revoke all on function public.notification_accelerate_ticket_once(text,text,bigint) from public,anon,authenticated;
grant execute on function public.notification_spend_ticket_once(text,text,bigint) to service_role;
grant execute on function public.notification_accelerate_ticket_once(text,text,bigint) to service_role;
