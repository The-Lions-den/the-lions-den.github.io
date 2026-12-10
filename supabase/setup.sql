-- The Lions Den v2.0: shared data setup for Supabase
-- Paste all of this into Supabase → SQL Editor → New query, then press Run.
-- It's safe to run again: it only adds what's missing and updates the functions. Nothing is deleted.

-- 1. Squad members who can sign in, and what they can do
create table if not exists public.people (
  pid        text primary key,                       -- squad player id from the app, e.g. p10
  role       text not null default 'none' check (role in ('admin','scorer','none')),
  uid        uuid unique references auth.users(id) on delete set null,
  requested  boolean not null default false,          -- signed up but not yet allowed to score
  name       text,                                    -- display name, e.g. A. Nancollis
  updated_at timestamptz not null default now()
);

-- The three admins (Andy Nancollis, Dave Dibble, Adam Watt)
insert into public.people (pid, role, name) values
  ('p10','admin','A. Nancollis'),
  ('p9','admin','D. Dibble'),
  ('p13','admin','A. Watt')
on conflict (pid) do nothing;

-- 2. Team data: one row per shared item (fixtures, squad, rules, each match, each team sheet, subs)
create table if not exists public.docs (
  key        text primary key,
  data       jsonb not null,
  updated_at timestamptz not null default now(),
  updated_by text
);

-- 3. Helper checks, used by the security rules below
create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.people where uid = auth.uid() and requested = false
$$;
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() = 'admin', false)
$$;
create or replace function public.is_editor() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() in ('admin','scorer'), false)
$$;
-- Items a scorer may change on match night; everything else is admin only
create or replace function public.scorer_key(k text) returns boolean
language sql immutable as $$
  select k in ('players','oppNames') or k like 'sel:%' or k like 'match:%'
$$;

-- Keep updated_at current
create or replace function public.touch() returns trigger
language plpgsql as $$ begin new.updated_at = now(); return new; end $$;
drop trigger if exists docs_touch on public.docs;
create trigger docs_touch before insert or update on public.docs for each row execute function public.touch();
drop trigger if exists people_touch on public.people;
create trigger people_touch before update on public.people for each row execute function public.touch();

-- 4. Security rules (enforced by the database, whatever app is used)
alter table public.docs enable row level security;
alter table public.people enable row level security;

drop policy if exists docs_read on public.docs;
create policy docs_read on public.docs for select
  using ((key not like 'subs:%' or public.is_admin())
     and (key not like 'sel:%' or public.is_editor()));  -- v3.11: team selections (availability, line-up, reserves) for scorers and admins only
drop policy if exists docs_insert on public.docs;
create policy docs_insert on public.docs for insert
  with check (public.is_admin() or (public.is_editor() and public.scorer_key(key)));
drop policy if exists docs_update on public.docs;
create policy docs_update on public.docs for update
  using (public.is_admin() or (public.is_editor() and public.scorer_key(key)))
  with check (public.is_admin() or (public.is_editor() and public.scorer_key(key)));
drop policy if exists docs_delete on public.docs;
create policy docs_delete on public.docs for delete using (public.is_admin());

drop policy if exists people_read on public.people;
create policy people_read on public.people for select using (true);
drop policy if exists people_admin on public.people;
create policy people_admin on public.people for all
  using (public.is_admin()) with check (public.is_admin());

grant select on public.docs, public.people to anon, authenticated;
grant insert, update, delete on public.docs, public.people to authenticated;

-- 5. Signing up: link a new sign-in to a squad name.
-- Every new sign-in waits as a request until an admin approves it (the role set beforehand is what they get).
create or replace function public.claim_player(p_pid text, p_name text) returns text
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); r public.people%rowtype;
begin
  if me is null then raise exception 'Not signed in'; end if;
  if exists (select 1 from public.people where uid = me and pid <> p_pid) then
    raise exception 'This sign-in is already linked to another player';
  end if;
  select * into r from public.people where pid = p_pid;
  if found and r.uid is not null and r.uid <> me then
    raise exception 'That player already has a sign-in. Ask an admin to unlink it.';
  end if;
  if found and r.uid = me then   -- already linked: no change
    return case when r.requested or r.role = 'none' then 'requested' else r.role end;
  end if;
  if not found then
    insert into public.people (pid, role, uid, requested, name) values (p_pid, 'none', me, true, p_name);
  else
    update public.people set uid = me, requested = true, name = coalesce(r.name, p_name) where pid = p_pid;
  end if;
  return 'requested';
end $$;
revoke all on function public.claim_player(text, text) from public, anon;
grant execute on function public.claim_player(text, text) to authenticated;

-- Admins only: the email used for each waiting request, so they can check who it is
create or replace function public.admin_requests() returns table(pid text, email text)
language sql stable security definer set search_path = public, auth as $$
  select p.pid, u.email::text from public.people p join auth.users u on u.id = p.uid
  where p.requested and public.is_admin()
$$;
revoke all on function public.admin_requests() from public, anon;
grant execute on function public.admin_requests() to authenticated;

-- 5b. v3.18: sign-in emails for the averages email drop-down (admins only; emails stay in auth.users, never in the public tables)
create or replace function public.member_emails() returns table(pid text, email text)
language sql stable security definer set search_path = public, auth as $$
  select p.pid, u.email::text from public.people p join auth.users u on u.id = p.uid
  where not p.requested and public.is_admin()
$$;
revoke all on function public.member_emails() from public, anon;
grant execute on function public.member_emails() to authenticated;

-- 5c. v4.02: anonymous page-view counts for the admins' Stats page (More → Site stats).
-- Each phone sends a random id (no names, emails or internet addresses), the page, and whether it is the home-screen app.
-- The role (viewer / scorer / admin) is worked out here from the sign-in. Nobody can read or change the table directly:
-- only log_view() adds to it and only view_stats() (admins) reads it. Counts older than 400 days are deleted.
create table if not exists public.views (
  id bigserial primary key,
  at timestamptz not null default now(),
  dev text not null,
  page text not null,
  role text not null default 'viewer',
  inst boolean not null default false,
  live boolean not null default false
);
create index if not exists views_at on public.views (at);
alter table public.views enable row level security;

create or replace function public.log_view(p_dev text, p_page text, p_inst boolean, p_live boolean) returns void
language sql volatile security definer set search_path = public as $$
  insert into public.views (dev, page, role, inst, live)
  select p_dev, p_page, case when public.my_role() in ('admin', 'scorer') then public.my_role() else 'viewer' end, coalesce(p_inst, false), coalesce(p_live, false)
  where p_dev ~ '^[a-z0-9]{6,40}$' and p_page ~ '^[a-z0-9-]{1,30}$'
$$;
revoke all on function public.log_view(text, text, boolean, boolean) from public;
grant execute on function public.log_view(text, text, boolean, boolean) to anon, authenticated;

create or replace function public.view_stats(p_from timestamptz, p_season timestamptz) returns json
language plpgsql volatile security definer set search_path = public as $$
declare
  tz constant text := 'Europe/London';
  d0 timestamptz := (date_trunc('day', now() at time zone tz)) at time zone tz;
  r json;
begin
  if not public.is_admin() then return null; end if;
  delete from public.views where at < now() - interval '400 days';
  select json_build_object(
    'now', now(),
    'first', (select min(at) from public.views),
    'today',  (select json_build_object('v', count(*), 'u', count(distinct dev)) from public.views where at >= d0),
    'week',   (select json_build_object('v', count(*), 'u', count(distinct dev)) from public.views where at >= now() - interval '7 days'),
    'season', (select json_build_object('v', count(*), 'u', count(distinct dev)) from public.views where at >= p_season),
    'range',  (select json_build_object('v', count(*), 'u', count(distinct dev)) from public.views where at >= p_from),
    'pages', (select coalesce(json_agg(x order by x.v desc), '[]'::json) from
              (select page as p, count(*) as v, count(distinct dev) as u from public.views where at >= p_from group by page) x),
    'roles', (select coalesce(json_agg(x), '[]'::json) from
              (select role as k, count(*) as v, count(distinct dev) as u from public.views where at >= p_from group by role) x),
    'inst',  (select coalesce(json_agg(x), '[]'::json) from
              (select inst as k, count(distinct dev) as u from public.views where at >= p_from group by inst) x),
    'days',  (select coalesce(json_agg(x order by x.d), '[]'::json) from
              (select (at at time zone tz)::date as d, count(*) as v, count(distinct dev) as u,
                      count(distinct dev) filter (where live) as lu from public.views where at >= p_from group by 1) x),
    'dow',   (select coalesce(json_agg(x order by x.k), '[]'::json) from
              (select extract(isodow from at at time zone tz)::int as k, count(*) as v from public.views where at >= p_from group by 1) x),
    'hours', (select coalesce(json_agg(x order by x.k), '[]'::json) from
              (select extract(hour from at at time zone tz)::int as k, count(*) as v from public.views where at >= p_from group by 1) x),
    'live',  (select coalesce(json_agg(x order by x.d desc), '[]'::json) from
              (select (at at time zone tz)::date as d, count(distinct dev) as u, count(*) as v,
                      count(distinct dev) filter (where role = 'viewer') as vu
               from public.views where live and at >= p_season group by 1 order by 1 desc limit 12) x)
  ) into r;
  return r;
end $$;
revoke all on function public.view_stats(timestamptz, timestamptz) from public, anon;
grant execute on function public.view_stats(timestamptz, timestamptz) to authenticated;

-- 6. Live updates to every phone
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'docs') then
    alter publication supabase_realtime add table public.docs;
  end if;
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'people') then
    alter publication supabase_realtime add table public.people;
  end if;
end $$;

select 'Lions Den setup complete' as result;
