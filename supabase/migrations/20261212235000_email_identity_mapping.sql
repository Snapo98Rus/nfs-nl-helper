-- Email identity mapping for existing Telegram profiles.
-- Additive migration. Apply only during coordinated client cutover.
create schema if not exists private;
revoke all on schema private from public, anon, authenticated;
grant usage on schema private to service_role;

create table if not exists private.telegram_profiles (
  telegram_user_id text primary key,
  auth_user_id uuid not null unique references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint telegram_profiles_telegram_id_nonempty check (length(trim(telegram_user_id)) > 0)
);
alter table private.telegram_profiles enable row level security;
revoke all on private.telegram_profiles from public, anon, authenticated;
grant all on private.telegram_profiles to service_role;

create table if not exists private.telegram_admins (
  telegram_user_id text primary key,
  created_at timestamptz not null default now()
);
alter table private.telegram_admins enable row level security;
revoke all on private.telegram_admins from public, anon, authenticated;
grant all on private.telegram_admins to service_role;
insert into private.telegram_admins (telegram_user_id)
values ('697614248')
on conflict (telegram_user_id) do nothing;

create or replace function public.current_telegram_user_id()
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select p.telegram_user_id
    from private.telegram_profiles p
    where p.auth_user_id = (select auth.uid())
  ), '');
$$;
revoke all on function public.current_telegram_user_id() from public, anon;
grant execute on function public.current_telegram_user_id() to authenticated, service_role;

create or replace function public.request_telegram_user_id()
returns text
language sql
stable
security definer
set search_path = ''
as $$
  -- Compatibility name only: the caller-supplied HTTP header is deliberately ignored.
  select public.current_telegram_user_id();
$$;
revoke all on function public.request_telegram_user_id() from public, anon;
grant execute on function public.request_telegram_user_id() to authenticated, service_role;

create or replace function public.is_template_admin(target_car_id text default null)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.current_telegram_user_id() <> ''
    and (
      exists (
        select 1 from private.telegram_admins a
        where a.telegram_user_id = public.current_telegram_user_id()
      )
      or (
        target_car_id is not null
        and exists (
          select 1 from public.cars_templates ct
          where ct.id = target_car_id
            and ct.admin_telegram_id = public.current_telegram_user_id()
        )
      )
    );
$$;
revoke all on function public.is_template_admin(text) from public, anon;
grant execute on function public.is_template_admin(text) to authenticated, service_role;

create or replace function public.register_telegram_identity(p_auth_user_id uuid, p_telegram_user_id text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  existing_tg text;
  existing_auth uuid;
begin
  if p_auth_user_id is null or p_telegram_user_id is null or length(trim(p_telegram_user_id)) = 0 then
    raise exception 'invalid_identity' using errcode = '22023';
  end if;
  if not exists (select 1 from auth.users u where u.id = p_auth_user_id) then
    raise exception 'auth_user_not_found' using errcode = '23503';
  end if;

  select p.telegram_user_id into existing_tg
  from private.telegram_profiles p where p.auth_user_id = p_auth_user_id;
  if existing_tg is not null then
    if existing_tg <> p_telegram_user_id then
      raise exception 'auth_user_already_linked' using errcode = '23505';
    end if;
    return true;
  end if;

  select p.auth_user_id into existing_auth
  from private.telegram_profiles p where p.telegram_user_id = p_telegram_user_id;
  if existing_auth is not null and existing_auth <> p_auth_user_id then
    raise exception 'telegram_profile_already_linked' using errcode = '23505';
  end if;

  insert into private.telegram_profiles (telegram_user_id, auth_user_id)
  values (p_telegram_user_id, p_auth_user_id)
  on conflict do nothing;

  select p.auth_user_id into existing_auth
  from private.telegram_profiles p where p.telegram_user_id = p_telegram_user_id;
  if existing_auth <> p_auth_user_id then
    raise exception 'identity_conflict' using errcode = '23505';
  end if;
  return true;
end;
$$;
revoke all on function public.register_telegram_identity(uuid, text) from public, anon, authenticated;
grant execute on function public.register_telegram_identity(uuid, text) to service_role;

-- Replace every legacy header-trusting policy on the affected tables.
drop policy if exists user_progress_delete_own on public.user_progress;
drop policy if exists user_progress_insert_own on public.user_progress;
drop policy if exists user_progress_select_own on public.user_progress;
drop policy if exists user_progress_update_own on public.user_progress;
drop policy if exists cars_templates_delete_admin_only on public.cars_templates;
drop policy if exists cars_templates_insert_admin_only on public.cars_templates;
drop policy if exists cars_templates_select_all on public.cars_templates;
drop policy if exists cars_templates_update_admin_only on public.cars_templates;
drop policy if exists suggestions_delete_admin_only on public.template_suggestions;
drop policy if exists suggestions_insert_player on public.template_suggestions;
drop policy if exists suggestions_select_admin_or_author on public.template_suggestions;
drop policy if exists suggestions_update_admin_only on public.template_suggestions;

create policy cars_templates_select_all on public.cars_templates
for select to anon, authenticated using (true);
create policy cars_templates_insert_admin_only on public.cars_templates
for insert to authenticated
with check (public.is_template_admin(id) and admin_telegram_id = public.current_telegram_user_id());
create policy cars_templates_update_admin_only on public.cars_templates
for update to authenticated
using (public.is_template_admin(id))
with check (public.is_template_admin(id));
create policy cars_templates_delete_admin_only on public.cars_templates
for delete to authenticated using (public.is_template_admin(id));

create policy user_progress_select_own on public.user_progress
for select to authenticated
using (telegram_user_id = public.current_telegram_user_id() and public.current_telegram_user_id() <> '');
create policy user_progress_insert_own on public.user_progress
for insert to authenticated
with check (telegram_user_id = public.current_telegram_user_id() and public.current_telegram_user_id() <> '');
create policy user_progress_update_own on public.user_progress
for update to authenticated
using (telegram_user_id = public.current_telegram_user_id() and public.current_telegram_user_id() <> '')
with check (telegram_user_id = public.current_telegram_user_id() and public.current_telegram_user_id() <> '');
create policy user_progress_delete_own on public.user_progress
for delete to authenticated
using (telegram_user_id = public.current_telegram_user_id() and public.current_telegram_user_id() <> '');

create policy suggestions_insert_player on public.template_suggestions
for insert to authenticated
with check (
  author_tg_id = public.current_telegram_user_id()
  and public.current_telegram_user_id() <> ''
  and status = 'pending'
);
create policy suggestions_select_admin_or_author on public.template_suggestions
for select to authenticated
using (
  public.is_template_admin(car_id)
  or (author_tg_id = public.current_telegram_user_id() and public.current_telegram_user_id() <> '')
);
create policy suggestions_update_admin_only on public.template_suggestions
for update to authenticated
using (public.is_template_admin(car_id))
with check (public.is_template_admin(car_id));
create policy suggestions_delete_admin_only on public.template_suggestions
for delete to authenticated using (public.is_template_admin(car_id));

revoke all on public.user_progress from anon;
grant select, insert, update, delete on public.user_progress to authenticated;
revoke insert, update, delete on public.cars_templates from anon;
grant select on public.cars_templates to anon, authenticated;
grant insert, update, delete on public.cars_templates to authenticated;
revoke all on public.template_suggestions from anon;
grant select, insert, update, delete on public.template_suggestions to authenticated;
