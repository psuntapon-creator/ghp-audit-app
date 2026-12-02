-- KCG GHP Audit Report - secured Supabase schema
-- Access requires a permanent @kcgcorporation.com account.

create schema if not exists private;
revoke all on schema private from public;

create table if not exists public.profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  email text not null unique,
  display_name text,
  role text not null default 'auditor' check (role in ('auditor', 'admin')),
  active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.audits (
  id text primary key,
  payload jsonb not null,
  site text,
  zone text,
  area text,
  audit_month text,
  audit_date date,
  audit_type text,
  status text not null default 'draft',
  created_by uuid,
  updated_by uuid,
  updated_at timestamptz not null default now()
);

alter table public.audits add column if not exists updated_by uuid;
create index if not exists audits_updated_at_idx on public.audits (updated_at desc);
create index if not exists audits_site_month_idx on public.audits (site, audit_month);

create table if not exists public.app_settings (
  id text primary key,
  payload jsonb not null,
  updated_at timestamptz not null default now()
);

create or replace function private.is_active_user()
returns boolean
language sql
stable
security definer
set search_path = pg_catalog
as $$
  select exists (
    select 1 from public.profiles
    where user_id = (select auth.uid()) and active is true
  );
$$;

create or replace function private.is_admin()
returns boolean
language sql
stable
security definer
set search_path = pg_catalog
as $$
  select exists (
    select 1 from public.profiles
    where user_id = (select auth.uid()) and active is true and role = 'admin'
  );
$$;

create or replace function private.handle_new_auth_user()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog
as $$
declare
  first_admin boolean;
begin
  if coalesce(new.is_anonymous, false) is true
     or lower(split_part(coalesce(new.email, ''), '@', 2)) <> 'kcgcorporation.com' then
    return new;
  end if;

  perform pg_advisory_xact_lock(864221501);
  select not exists (
    select 1 from public.profiles where role = 'admin' and active is true
  ) into first_admin;

  insert into public.profiles (user_id, email, display_name, role, active)
  values (
    new.id,
    lower(new.email),
    coalesce(new.raw_user_meta_data ->> 'full_name', split_part(new.email, '@', 1)),
    case when first_admin then 'admin' else 'auditor' end,
    true
  )
  on conflict (user_id) do update set
    email = excluded.email,
    display_name = excluded.display_name,
    updated_at = now();

  return new;
end;
$$;

drop trigger if exists on_auth_user_created_ghp on auth.users;
create trigger on_auth_user_created_ghp
  after insert or update of email on auth.users
  for each row execute function private.handle_new_auth_user();

create or replace function private.protect_audit_ownership()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog
as $$
begin
  new.created_by := old.created_by;
  new.updated_by := (select auth.uid());
  return new;
end;
$$;

drop trigger if exists protect_audit_ownership_ghp on public.audits;
create trigger protect_audit_ownership_ghp
  before update on public.audits
  for each row execute function private.protect_audit_ownership();

revoke all on function private.is_active_user() from public;
revoke all on function private.is_admin() from public;
revoke all on function private.handle_new_auth_user() from public;
revoke all on function private.protect_audit_ownership() from public;
grant usage on schema private to authenticated;
grant execute on function private.is_active_user() to authenticated;
grant execute on function private.is_admin() to authenticated;

alter table public.profiles enable row level security;
alter table public.audits enable row level security;
alter table public.app_settings enable row level security;

revoke all on public.profiles from anon, authenticated;
revoke all on public.audits from anon, authenticated;
revoke all on public.app_settings from anon, authenticated;
grant select, delete on public.profiles to authenticated;
grant select, insert, update, delete on public.audits to authenticated;
grant select, insert, update on public.app_settings to authenticated;

drop policy if exists "users read own profile" on public.profiles;
drop policy if exists "admins read profiles" on public.profiles;
drop policy if exists "admins delete profiles" on public.profiles;
create policy "users read own profile" on public.profiles
  for select to authenticated
  using ((select auth.uid()) = user_id and private.is_active_user());
create policy "admins read profiles" on public.profiles
  for select to authenticated
  using (private.is_admin());
create policy "admins delete profiles" on public.profiles
  for delete to authenticated
  using (private.is_admin() and user_id <> (select auth.uid()));

drop policy if exists "authenticated read audits" on public.audits;
drop policy if exists "authenticated insert audits" on public.audits;
drop policy if exists "authenticated update audits" on public.audits;
drop policy if exists "authenticated delete audits" on public.audits;
drop policy if exists "employees read audits" on public.audits;
drop policy if exists "employees create audits" on public.audits;
drop policy if exists "employees update audits" on public.audits;
drop policy if exists "admins delete audits" on public.audits;
create policy "employees read audits" on public.audits
  for select to authenticated using (private.is_active_user());
create policy "employees create audits" on public.audits
  for insert to authenticated
  with check (private.is_active_user() and (select auth.uid()) = created_by);
create policy "employees update audits" on public.audits
  for update to authenticated
  using (private.is_active_user())
  with check (private.is_active_user());
create policy "admins delete audits" on public.audits
  for delete to authenticated using (private.is_admin());

drop policy if exists "authenticated read settings" on public.app_settings;
drop policy if exists "authenticated insert settings" on public.app_settings;
drop policy if exists "authenticated update settings" on public.app_settings;
drop policy if exists "employees read settings" on public.app_settings;
drop policy if exists "admins insert settings" on public.app_settings;
drop policy if exists "admins update settings" on public.app_settings;
create policy "employees read settings" on public.app_settings
  for select to authenticated using (private.is_active_user());
create policy "admins insert settings" on public.app_settings
  for insert to authenticated with check (private.is_admin());
create policy "admins update settings" on public.app_settings
  for update to authenticated
  using (private.is_admin()) with check (private.is_admin());

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'audit-photos',
  'audit-photos',
  false,
  5242880,
  array['image/jpeg', 'image/png', 'image/webp']
)
on conflict (id) do update set
  public = false,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "authenticated upload audit photos" on storage.objects;
drop policy if exists "authenticated read audit photos" on storage.objects;
drop policy if exists "authenticated update audit photos" on storage.objects;
drop policy if exists "authenticated delete audit photos" on storage.objects;
drop policy if exists "employees read audit photos" on storage.objects;
drop policy if exists "employees upload own audit photos" on storage.objects;
drop policy if exists "owners update audit photos" on storage.objects;
drop policy if exists "owners delete audit photos" on storage.objects;
create policy "employees read audit photos" on storage.objects
  for select to authenticated
  using (bucket_id = 'audit-photos' and private.is_active_user());
create policy "employees upload own audit photos" on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'audit-photos'
    and private.is_active_user()
    and (storage.foldername(name))[1] = (select auth.uid())::text
  );
create policy "owners update audit photos" on storage.objects
  for update to authenticated
  using (
    bucket_id = 'audit-photos'
    and private.is_active_user()
    and ((storage.foldername(name))[1] = (select auth.uid())::text or private.is_admin())
  )
  with check (
    bucket_id = 'audit-photos'
    and private.is_active_user()
    and ((storage.foldername(name))[1] = (select auth.uid())::text or private.is_admin())
  );
create policy "owners delete audit photos" on storage.objects
  for delete to authenticated
  using (
    bucket_id = 'audit-photos'
    and private.is_active_user()
    and ((storage.foldername(name))[1] = (select auth.uid())::text or private.is_admin())
  );

-- This event trigger helper must never be callable through the Data API.
revoke execute on function public.rls_auto_enable() from public, anon, authenticated;
