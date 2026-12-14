-- SantaPool — Supabase schema (Postgres 15+).
-- Run in Supabase → SQL Editor on a fresh project, or with psql as the `postgres` role.
-- Re-runnable: tables use IF NOT EXISTS, functions/views are replaced, policies are recreated.
--
-- Golden privacy rule, enforced here and not in the app. A member never sees, for their own pool:
--   1. who manages it          → `assignments` rows are visible to their manager only
--   2. contributions / total   → `contributions` hide rows where recipient_id = auth.uid()
--   3. expenses                → `expenses` hide rows where recipient_id = auth.uid()
--   4. secret ideas            → `wishlist_items` hide secret rows where owner_id = auth.uid()
-- Everything is row-level: RLS cannot hide a column for one row only, so each secret lives in a
-- table whose rows can be hidden whole (`pools` and `assignments` are separate from
-- `event_members` for that reason).
--
-- Managers are hidden from everyone, not just from the recipient. With a single-cycle draw every
-- member manages exactly one pool, so seeing the manager of every other pool reveals one's own
-- manager by elimination. For the same reason no table records which user created an expense or
-- confirmed a transfer.

-- ---------------------------------------------------------------------------------------------
-- Schemas
-- ---------------------------------------------------------------------------------------------

-- Helpers used by policies. `private` is not exposed by the Data API, so they cannot be called
-- as RPCs.
create schema if not exists private;
revoke all on schema private from public;
grant usage on schema private to authenticated;

-- ---------------------------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------------------------

create table if not exists public.events (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(btrim(name)) between 1 and 60),
  invite_code text not null unique check (invite_code ~ '^[A-HJ-NP-Z2-9]{6}$'),
  creator_id uuid not null references auth.users (id) on delete cascade,
  status text not null default 'lobby' check (status in ('lobby', 'drawn')),
  drawn_at timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists public.event_members (
  event_id uuid not null references public.events (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  display_name text not null check (char_length(btrim(display_name)) between 1 and 30),
  avatar text not null check (char_length(avatar) between 1 and 16),
  joined_at timestamptz not null default now(),
  primary key (event_id, user_id)
);
create index if not exists event_members_user_idx on public.event_members (user_id);

-- Symmetric: neither member may manage the other's pool.
create table if not exists public.exclusions (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events (id) on delete cascade,
  member_a uuid not null,
  member_b uuid not null,
  created_at timestamptz not null default now(),
  check (member_a <> member_b),
  foreign key (event_id, member_a) references public.event_members (event_id, user_id) on delete cascade,
  foreign key (event_id, member_b) references public.event_members (event_id, user_id) on delete cascade
);
create unique index if not exists exclusions_pair_uidx
  on public.exclusions (event_id, least(member_a, member_b), greatest(member_a, member_b));

-- Result of the draw: manager_id manages recipient_id's pool. Written only by draw_secret_santa.
create table if not exists public.assignments (
  event_id uuid not null references public.events (id) on delete cascade,
  recipient_id uuid not null,
  manager_id uuid not null,
  primary key (event_id, recipient_id),
  unique (event_id, manager_id),
  check (manager_id <> recipient_id),
  foreign key (event_id, recipient_id) references public.event_members (event_id, user_id) on delete cascade,
  foreign key (event_id, manager_id) references public.event_members (event_id, user_id) on delete cascade
);

-- One pool per member, created by the draw. Settings are edited by the pool's manager.
create table if not exists public.pools (
  event_id uuid not null,
  recipient_id uuid not null,
  deadline date,
  target_cents integer check (target_cents is null or target_cents between 0 and 10000000),
  payment_method text check (payment_method in ('lydia', 'paypal', 'wero', 'iban', 'other')),
  payment_value text check (char_length(payment_value) <= 500),
  updated_at timestamptz not null default now(),
  primary key (event_id, recipient_id),
  foreign key (event_id, recipient_id) references public.event_members (event_id, user_id) on delete cascade
);

create table if not exists public.contributions (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null,
  recipient_id uuid not null,
  contributor_id uuid not null,
  amount_cents integer not null check (amount_cents between 1 and 10000000),
  note text check (char_length(note) <= 200),
  status text not null default 'pledged' check (status in ('pledged', 'confirmed')),
  confirmed_at timestamptz,
  created_at timestamptz not null default now(),
  check (contributor_id <> recipient_id),
  foreign key (event_id, recipient_id) references public.pools (event_id, recipient_id) on delete cascade,
  foreign key (event_id, contributor_id) references public.event_members (event_id, user_id) on delete cascade
);
create index if not exists contributions_pool_idx on public.contributions (event_id, recipient_id);

create table if not exists public.expenses (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null,
  recipient_id uuid not null,
  label text not null check (char_length(btrim(label)) between 1 and 120),
  amount_cents integer not null check (amount_cents between 1 and 10000000),
  spent_on date not null default current_date,
  created_at timestamptz not null default now(),
  foreign key (event_id, recipient_id) references public.pools (event_id, recipient_id) on delete cascade
);
create index if not exists expenses_pool_idx on public.expenses (event_id, recipient_id);

-- is_secret = false: the owner's own wishlist item. is_secret = true: an idea added by another
-- member, visible to everyone in the event except the owner.
create table if not exists public.wishlist_items (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null,
  owner_id uuid not null,
  added_by uuid not null,
  is_secret boolean not null default false,
  title text not null check (char_length(btrim(title)) between 1 and 200),
  url text check (url ~* '^https?://' and char_length(url) <= 2000),
  price_cents integer check (price_cents is null or price_cents between 0 and 10000000),
  notes text check (char_length(notes) <= 2000),
  created_at timestamptz not null default now(),
  check ((is_secret and added_by <> owner_id) or (not is_secret and added_by = owner_id)),
  foreign key (event_id, owner_id) references public.event_members (event_id, user_id) on delete cascade,
  foreign key (event_id, added_by) references public.event_members (event_id, user_id) on delete cascade
);
create index if not exists wishlist_items_owner_idx on public.wishlist_items (event_id, owner_id);

-- ---------------------------------------------------------------------------------------------
-- Policy helpers (SECURITY DEFINER so policies on event_members can query event_members without
-- recursing; each one is scoped to auth.uid() and returns a boolean only).
-- ---------------------------------------------------------------------------------------------

create or replace function private.is_event_member(p_event_id uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.event_members m
    where m.event_id = p_event_id and m.user_id = (select auth.uid())
  );
$$;

create or replace function private.is_event_creator(p_event_id uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.events e
    where e.id = p_event_id and e.creator_id = (select auth.uid())
  );
$$;

create or replace function private.is_event_in_lobby(p_event_id uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.events e where e.id = p_event_id and e.status = 'lobby');
$$;

create or replace function private.is_pool_manager(p_event_id uuid, p_recipient_id uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.assignments a
    where a.event_id = p_event_id
      and a.recipient_id = p_recipient_id
      and a.manager_id = (select auth.uid())
  );
$$;

revoke all on all functions in schema private from public;
grant execute on all functions in schema private to authenticated;

-- ---------------------------------------------------------------------------------------------
-- Privileges: deny by default, then grant exactly what the policies below allow.
-- Supabase grants ALL on new public tables to anon/authenticated; anonymous sign-ins use the
-- `authenticated` role, so `anon` (no session at all) gets nothing.
-- ---------------------------------------------------------------------------------------------

revoke all on public.events, public.event_members, public.exclusions, public.assignments,
  public.pools, public.contributions, public.expenses, public.wishlist_items
  from anon, authenticated;

grant select, delete on public.events to authenticated;
grant update (name) on public.events to authenticated;

grant select, delete on public.event_members to authenticated;
grant update (display_name, avatar) on public.event_members to authenticated;

grant select, delete on public.exclusions to authenticated;
grant insert (event_id, member_a, member_b) on public.exclusions to authenticated;

grant select on public.assignments to authenticated;

grant select on public.pools to authenticated;
grant update (deadline, target_cents, payment_method, payment_value) on public.pools to authenticated;

grant select, delete on public.contributions to authenticated;
grant insert (event_id, recipient_id, contributor_id, amount_cents, note) on public.contributions to authenticated;
grant update (amount_cents, note, status) on public.contributions to authenticated;

grant select, delete on public.expenses to authenticated;
grant insert (event_id, recipient_id, label, amount_cents, spent_on) on public.expenses to authenticated;
grant update (label, amount_cents, spent_on) on public.expenses to authenticated;

grant select, delete on public.wishlist_items to authenticated;
grant insert (event_id, owner_id, added_by, is_secret, title, url, price_cents, notes)
  on public.wishlist_items to authenticated;
grant update (title, url, price_cents, notes) on public.wishlist_items to authenticated;

-- ---------------------------------------------------------------------------------------------
-- Row Level Security
-- ---------------------------------------------------------------------------------------------

alter table public.events enable row level security;
alter table public.event_members enable row level security;
alter table public.exclusions enable row level security;
alter table public.assignments enable row level security;
alter table public.pools enable row level security;
alter table public.contributions enable row level security;
alter table public.expenses enable row level security;
alter table public.wishlist_items enable row level security;

-- events: inserted only through create_event().
drop policy if exists events_select on public.events;
create policy events_select on public.events for select to authenticated
  using ((select private.is_event_member(id)));

drop policy if exists events_update on public.events;
create policy events_update on public.events for update to authenticated
  using (creator_id = (select auth.uid()))
  with check (creator_id = (select auth.uid()));

drop policy if exists events_delete on public.events;
create policy events_delete on public.events for delete to authenticated
  using (creator_id = (select auth.uid()));

-- event_members: inserted only through create_event() / join_event().
drop policy if exists event_members_select on public.event_members;
create policy event_members_select on public.event_members for select to authenticated
  using ((select private.is_event_member(event_id)));

drop policy if exists event_members_update on public.event_members;
create policy event_members_update on public.event_members for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()));

-- Before the draw only: a member may leave, the creator may remove others (but not themselves).
drop policy if exists event_members_delete on public.event_members;
create policy event_members_delete on public.event_members for delete to authenticated
  using (
    (select private.is_event_in_lobby(event_id))
    and (
      (user_id = (select auth.uid()) and not (select private.is_event_creator(event_id)))
      or (user_id <> (select auth.uid()) and (select private.is_event_creator(event_id)))
    )
  );

-- exclusions: creator only, before the draw.
drop policy if exists exclusions_select on public.exclusions;
create policy exclusions_select on public.exclusions for select to authenticated
  using ((select private.is_event_creator(event_id)));

drop policy if exists exclusions_insert on public.exclusions;
create policy exclusions_insert on public.exclusions for insert to authenticated
  with check ((select private.is_event_creator(event_id)) and (select private.is_event_in_lobby(event_id)));

drop policy if exists exclusions_delete on public.exclusions;
create policy exclusions_delete on public.exclusions for delete to authenticated
  using ((select private.is_event_creator(event_id)) and (select private.is_event_in_lobby(event_id)));

-- assignments: a manager sees only the pool they manage. Rule 1.
drop policy if exists assignments_select on public.assignments;
create policy assignments_select on public.assignments for select to authenticated
  using (manager_id = (select auth.uid()));

-- pools: everyone in the event except the recipient. Payment details are hidden too, because a
-- payment link usually names the manager.
drop policy if exists pools_select on public.pools;
create policy pools_select on public.pools for select to authenticated
  using (recipient_id <> (select auth.uid()) and (select private.is_event_member(event_id)));

drop policy if exists pools_update on public.pools;
create policy pools_update on public.pools for update to authenticated
  using ((select private.is_pool_manager(event_id, recipient_id)))
  with check ((select private.is_pool_manager(event_id, recipient_id)));

-- contributions: Rule 2.
drop policy if exists contributions_select on public.contributions;
create policy contributions_select on public.contributions for select to authenticated
  using (recipient_id <> (select auth.uid()) and (select private.is_event_member(event_id)));

drop policy if exists contributions_insert on public.contributions;
create policy contributions_insert on public.contributions for insert to authenticated
  with check (
    contributor_id = (select auth.uid())
    and recipient_id <> (select auth.uid())
    and (select private.is_event_member(event_id))
  );

-- Column-level rules (who may change status vs amount) live in contributions_guard().
drop policy if exists contributions_update on public.contributions;
create policy contributions_update on public.contributions for update to authenticated
  using (
    recipient_id <> (select auth.uid())
    and (contributor_id = (select auth.uid()) or (select private.is_pool_manager(event_id, recipient_id)))
  )
  with check (
    recipient_id <> (select auth.uid())
    and (contributor_id = (select auth.uid()) or (select private.is_pool_manager(event_id, recipient_id)))
  );

drop policy if exists contributions_delete on public.contributions;
create policy contributions_delete on public.contributions for delete to authenticated
  using (
    recipient_id <> (select auth.uid())
    and (
      (contributor_id = (select auth.uid()) and status = 'pledged')
      or (select private.is_pool_manager(event_id, recipient_id))
    )
  );

-- expenses: Rule 3. Written by the pool manager only.
drop policy if exists expenses_select on public.expenses;
create policy expenses_select on public.expenses for select to authenticated
  using (recipient_id <> (select auth.uid()) and (select private.is_event_member(event_id)));

drop policy if exists expenses_insert on public.expenses;
create policy expenses_insert on public.expenses for insert to authenticated
  with check ((select private.is_pool_manager(event_id, recipient_id)));

drop policy if exists expenses_update on public.expenses;
create policy expenses_update on public.expenses for update to authenticated
  using ((select private.is_pool_manager(event_id, recipient_id)))
  with check ((select private.is_pool_manager(event_id, recipient_id)));

drop policy if exists expenses_delete on public.expenses;
create policy expenses_delete on public.expenses for delete to authenticated
  using ((select private.is_pool_manager(event_id, recipient_id)));

-- wishlist_items: Rule 4. The owner adds public items to their own list; other members add
-- secret ideas to someone else's list. is_secret cannot be updated (no column grant).
drop policy if exists wishlist_items_select on public.wishlist_items;
create policy wishlist_items_select on public.wishlist_items for select to authenticated
  using (
    (select private.is_event_member(event_id))
    and (owner_id <> (select auth.uid()) or not is_secret)
  );

drop policy if exists wishlist_items_insert on public.wishlist_items;
create policy wishlist_items_insert on public.wishlist_items for insert to authenticated
  with check (
    added_by = (select auth.uid())
    and (select private.is_event_member(event_id))
    and (
      (owner_id = (select auth.uid()) and not is_secret)
      or (owner_id <> (select auth.uid()) and is_secret)
    )
  );

drop policy if exists wishlist_items_update on public.wishlist_items;
create policy wishlist_items_update on public.wishlist_items for update to authenticated
  using (added_by = (select auth.uid()))
  with check (added_by = (select auth.uid()));

drop policy if exists wishlist_items_delete on public.wishlist_items;
create policy wishlist_items_delete on public.wishlist_items for delete to authenticated
  using (added_by = (select auth.uid()));

-- ---------------------------------------------------------------------------------------------
-- Triggers
-- ---------------------------------------------------------------------------------------------

-- Only the pool manager changes status; only the contributor changes a still-pledged amount/note.
create or replace function private.contributions_guard()
returns trigger language plpgsql set search_path = '' as $$
declare
  v_uid uuid := (select auth.uid());
begin
  if v_uid is null then
    return new; -- service role / SQL editor
  end if;

  if new.status is distinct from old.status
     and not private.is_pool_manager(old.event_id, old.recipient_id) then
    raise exception 'Seul le responsable de la cagnotte peut confirmer un virement'
      using errcode = '42501';
  end if;

  if (new.amount_cents, new.note) is distinct from (old.amount_cents, old.note)
     and (old.contributor_id <> v_uid or old.status <> 'pledged') then
    raise exception 'Seul le participant peut modifier une promesse non confirmée'
      using errcode = '42501';
  end if;

  new.confirmed_at := case
    when new.status = 'confirmed' and old.status <> 'confirmed' then now()
    when new.status = 'pledged' then null
    else old.confirmed_at
  end;
  return new;
end;
$$;

drop trigger if exists contributions_guard on public.contributions;
create trigger contributions_guard before update on public.contributions
  for each row execute function private.contributions_guard();

create or replace function private.touch_updated_at()
returns trigger language plpgsql set search_path = '' as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists pools_touch on public.pools;
create trigger pools_touch before update on public.pools
  for each row execute function private.touch_updated_at();

revoke all on all functions in schema private from public;
grant execute on all functions in schema private to authenticated;

-- ---------------------------------------------------------------------------------------------
-- Secure view. security_invoker = true makes the caller's RLS apply to every table read below;
-- without it the view would run as its owner and bypass RLS entirely.
-- For the caller's own row every pool column is NULL (pools/contributions/expenses rows are
-- hidden). managed_by_me is true on exactly one row: the pool the caller manages.
-- ---------------------------------------------------------------------------------------------

create or replace view public.safe_event_members with (security_invoker = true) as
select
  m.event_id,
  m.user_id,
  m.display_name,
  m.avatar,
  m.joined_at,
  m.user_id = (select auth.uid()) as is_me,
  e.creator_id = m.user_id as is_creator,
  exists (
    select 1 from public.assignments a
    where a.event_id = m.event_id and a.recipient_id = m.user_id
  ) as managed_by_me,
  p.deadline,
  p.target_cents,
  p.payment_method,
  p.payment_value,
  case when p.recipient_id is not null then coalesce(c.pledged_cents, 0) end as pledged_cents,
  case when p.recipient_id is not null then coalesce(c.confirmed_cents, 0) end as confirmed_cents,
  case when p.recipient_id is not null then coalesce(x.spent_cents, 0) end as spent_cents,
  case when p.recipient_id is not null
    then coalesce(c.confirmed_cents, 0) - coalesce(x.spent_cents, 0) end as remaining_cents
from public.event_members m
join public.events e on e.id = m.event_id
left join public.pools p on p.event_id = m.event_id and p.recipient_id = m.user_id
left join lateral (
  select
    sum(amount_cents) filter (where status = 'pledged')::integer as pledged_cents,
    sum(amount_cents) filter (where status = 'confirmed')::integer as confirmed_cents
  from public.contributions c
  where c.event_id = m.event_id and c.recipient_id = m.user_id
) c on true
left join lateral (
  select sum(amount_cents)::integer as spent_cents
  from public.expenses x
  where x.event_id = m.event_id and x.recipient_id = m.user_id
) x on true;

revoke all on public.safe_event_members from anon, authenticated;
grant select on public.safe_event_members to authenticated;

-- ---------------------------------------------------------------------------------------------
-- RPCs (SECURITY DEFINER: they bypass RLS, so each one checks auth.uid() and returns only what
-- the caller may already see).
-- ---------------------------------------------------------------------------------------------

create or replace function private.generate_invite_code()
returns text language plpgsql volatile set search_path = '' as $$
declare
  -- No 0/O, 1/I: codes are read aloud and typed.
  v_alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  v_bytes bytea := decode(replace(gen_random_uuid()::text, '-', ''), 'hex');
  v_code text := '';
begin
  for i in 0..5 loop
    v_code := v_code || substr(v_alphabet, (get_byte(v_bytes, i) % 32) + 1, 1);
  end loop;
  return v_code;
end;
$$;

create or replace function public.create_event(p_name text, p_display_name text, p_avatar text)
returns public.events language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := (select auth.uid());
  v_event public.events;
begin
  if v_uid is null then
    raise exception 'Non authentifié' using errcode = '42501';
  end if;

  for attempt in 1..10 loop
    begin
      insert into public.events (name, invite_code, creator_id)
      values (btrim(p_name), private.generate_invite_code(), v_uid)
      returning * into v_event;
      exit;
    exception when unique_violation then
      if attempt = 10 then raise; end if;
    end;
  end loop;

  insert into public.event_members (event_id, user_id, display_name, avatar)
  values (v_event.id, v_uid, btrim(p_display_name), p_avatar);

  return v_event;
end;
$$;

-- Idempotent: joining an event one already belongs to returns its id.
create or replace function public.join_event(p_invite_code text, p_display_name text, p_avatar text)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := (select auth.uid());
  v_event public.events;
begin
  if v_uid is null then
    raise exception 'Non authentifié' using errcode = '42501';
  end if;

  select * into v_event from public.events
  where invite_code = upper(btrim(p_invite_code))
  for update;

  if not found then
    raise exception 'Code d''invitation inconnu' using errcode = 'P0002';
  end if;

  if exists (select 1 from public.event_members where event_id = v_event.id and user_id = v_uid) then
    return v_event.id;
  end if;

  if v_event.status <> 'lobby' then
    raise exception 'Le tirage a déjà eu lieu pour cet évènement' using errcode = 'P0001';
  end if;

  if (select count(*) from public.event_members where event_id = v_event.id) >= 50 then
    raise exception 'Évènement complet (50 participants maximum)' using errcode = 'P0001';
  end if;

  insert into public.event_members (event_id, user_id, display_name, avatar)
  values (v_event.id, v_uid, btrim(p_display_name), p_avatar);

  return v_event.id;
end;
$$;

-- Circular draw: a single cycle m1 → m2 → … → mn → m1 where each member manages the next one's
-- pool, no member manages someone they are excluded with, and nobody manages their own pool.
-- Finding such a cycle is a Hamiltonian-cycle search; randomized backtracking with a step budget
-- is instant for realistic groups (≤ 50, a few exclusions each) and reports infeasible setups.
create or replace function public.draw_secret_santa(p_event_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := (select auth.uid());
  v_event public.events;
  v_members uuid[];
  v_n integer;
  v_excluded boolean[];
  v_path integer[];
  v_used boolean[];
  v_next integer[];
  v_offset integer[];
  v_k integer;
  v_c integer;
  v_found boolean;
  v_steps integer := 0;
  v_max_steps constant integer := 200000;
  v_ex record;
  v_a integer;
  v_b integer;
begin
  if v_uid is null then
    raise exception 'Non authentifié' using errcode = '42501';
  end if;

  select * into v_event from public.events where id = p_event_id for update;
  if not found or v_event.creator_id <> v_uid then
    raise exception 'Seul le créateur peut lancer le tirage' using errcode = '42501';
  end if;
  if v_event.status <> 'lobby' then
    raise exception 'Le tirage a déjà eu lieu' using errcode = 'P0001';
  end if;

  select array_agg(user_id order by random()) into v_members
  from public.event_members where event_id = p_event_id;
  v_n := coalesce(array_length(v_members, 1), 0);

  -- With 3 members a single cycle lets everyone deduce their manager (it can't be the person they
  -- manage), so 4 is the minimum that keeps rule 1 meaningful.
  if v_n < 4 then
    raise exception 'Il faut au moins 4 participants pour le tirage' using errcode = 'P0001';
  end if;

  v_excluded := array_fill(false, array[v_n * v_n]);
  for v_ex in select member_a, member_b from public.exclusions where event_id = p_event_id loop
    v_a := array_position(v_members, v_ex.member_a);
    v_b := array_position(v_members, v_ex.member_b);
    v_excluded[(v_a - 1) * v_n + v_b] := true;
    v_excluded[(v_b - 1) * v_n + v_a] := true;
  end loop;

  -- In a cycle every member has two neighbours, so each needs at least two allowed partners.
  for i in 1..v_n loop
    if (select count(*) from generate_series(1, v_n) j
        where j <> i and not v_excluded[(i - 1) * v_n + j]) < 2 then
      raise exception 'Tirage impossible : trop d''exclusions pour un participant' using errcode = 'P0001';
    end if;
  end loop;

  v_path := array_fill(0, array[v_n]);
  v_used := array_fill(false, array[v_n]);
  v_next := array_fill(0, array[v_n]);
  v_offset := array_fill(0, array[v_n]);

  v_path[1] := 1;
  v_used[1] := true;
  v_k := 2;
  v_offset[2] := floor(random() * v_n)::integer;

  loop
    v_steps := v_steps + 1;
    if v_steps > v_max_steps then
      raise exception 'Tirage impossible avec ces exclusions' using errcode = 'P0001';
    end if;

    v_found := false;
    while v_next[v_k] < v_n loop
      v_c := ((v_offset[v_k] + v_next[v_k]) % v_n) + 1;
      v_next[v_k] := v_next[v_k] + 1;
      if not v_used[v_c]
         and not v_excluded[(v_path[v_k - 1] - 1) * v_n + v_c]
         and (v_k < v_n or not v_excluded[(v_c - 1) * v_n + v_path[1]]) then
        v_path[v_k] := v_c;
        v_used[v_c] := true;
        v_found := true;
        exit;
      end if;
    end loop;

    if v_found then
      exit when v_k = v_n;
      v_k := v_k + 1;
      v_next[v_k] := 0;
      v_offset[v_k] := floor(random() * v_n)::integer;
    else
      v_k := v_k - 1;
      if v_k = 1 then
        raise exception 'Tirage impossible avec ces exclusions' using errcode = 'P0001';
      end if;
      v_used[v_path[v_k]] := false;
    end if;
  end loop;

  insert into public.assignments (event_id, manager_id, recipient_id)
  select p_event_id, v_members[v_path[i]], v_members[v_path[(i % v_n) + 1]]
  from generate_series(1, v_n) i;

  insert into public.pools (event_id, recipient_id)
  select p_event_id, user_id from public.event_members where event_id = p_event_id;

  update public.events set status = 'drawn', drawn_at = now() where id = p_event_id;
end;
$$;

revoke all on function public.create_event(text, text, text) from public, anon;
revoke all on function public.join_event(text, text, text) from public, anon;
revoke all on function public.draw_secret_santa(uuid) from public, anon;
grant execute on function public.create_event(text, text, text) to authenticated;
grant execute on function public.join_event(text, text, text) to authenticated;
grant execute on function public.draw_secret_santa(uuid) to authenticated;

-- ---------------------------------------------------------------------------------------------
-- Realtime (Postgres Changes). Realtime checks each subscriber's SELECT policies before
-- delivering INSERT/UPDATE, so hidden rows are not pushed. DELETE events are not RLS-checked and
-- carry only the primary key: keep REPLICA IDENTITY at its default, never FULL, on these tables.
-- ---------------------------------------------------------------------------------------------

do $$
declare
  v_table text;
begin
  if not exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    create publication supabase_realtime;
  end if;
  foreach v_table in array array[
    'events', 'event_members', 'pools', 'contributions', 'expenses', 'wishlist_items'
  ] loop
    if not exists (
      select 1 from pg_publication_tables
      where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = v_table
    ) then
      execute format('alter publication supabase_realtime add table public.%I', v_table);
    end if;
  end loop;
end;
$$;
