-- Privacy and draw tests for schema.sql. Each step runs as the `authenticated` role with a stubbed
-- JWT, so RLS, column grants and triggers apply exactly as they would through the Supabase API.
\set ON_ERROR_STOP 1
set client_min_messages = warning;

drop schema if exists tests cascade;
create schema tests;
grant usage on schema tests to authenticated, anon;

create table tests.ctx (key text primary key, value text not null);
grant select on tests.ctx to authenticated;

create function tests.uid(p_name text) returns uuid language sql immutable as $$
  select md5(p_name)::uuid;
$$;

create function tests.ctx(p_key text) returns text language sql stable as $$
  select value from tests.ctx where key = p_key;
$$;

create function tests.act_as(p_name text) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', tests.uid(p_name), 'role', 'authenticated')::text, false);
  execute 'set role authenticated';
end;
$$;

create function tests.act_as_admin() returns void language plpgsql as $$
begin
  execute 'reset role';
  perform set_config('request.jwt.claims', '', false);
end;
$$;

create function tests.check(p_ok boolean, p_label text) returns void language plpgsql as $$
begin
  if p_ok is distinct from true then
    raise exception 'FAILED: %', p_label;
  end if;
end;
$$;

create function tests.check_eq(p_actual anyelement, p_expected anyelement, p_label text)
returns void language plpgsql as $$
begin
  if p_actual is distinct from p_expected then
    raise exception 'FAILED: % (expected %, got %)', p_label, p_expected, p_actual;
  end if;
end;
$$;

-- Runs p_sql and fails unless it raises an error whose message contains p_fragment.
create function tests.check_raises(p_sql text, p_fragment text, p_label text)
returns void language plpgsql as $$
declare
  v_raised boolean := false;
begin
  begin
    execute p_sql;
  exception when others then
    v_raised := true;
    if position(p_fragment in sqlerrm) = 0 then
      raise exception 'FAILED: % (unexpected error: %)', p_label, sqlerrm;
    end if;
  end;
  if not v_raised then
    raise exception 'FAILED: % (no error raised)', p_label;
  end if;
end;
$$;

-- Runs a DML statement and returns the number of affected rows.
create function tests.affected(p_sql text) returns integer language plpgsql as $$
declare
  v_count integer;
begin
  execute p_sql;
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

grant execute on all functions in schema tests to authenticated, anon;

insert into auth.users (id)
select tests.uid(n) from unnest(array['alice', 'bob', 'chloe', 'david', 'emma', 'zoe']) n;
insert into auth.users (id)
select tests.uid('m' || i) from generate_series(1, 8) i;

-- ---------------------------------------------------------------------------------------------
-- 1. Lobby: create, join, exclusions, draw permissions
-- ---------------------------------------------------------------------------------------------
do $$
declare
  v_event public.events;
  v_id uuid;
  v_name text;
begin
  perform tests.act_as('alice');
  v_event := public.create_event('Noël 2026', 'Alice', '🎅');
  perform tests.check(v_event.invite_code ~ '^[A-HJ-NP-Z2-9]{6}$', 'invite code format');
  perform tests.act_as_admin();
  insert into tests.ctx values ('event', v_event.id::text), ('code', v_event.invite_code);

  foreach v_name in array array['bob', 'chloe', 'david', 'emma'] loop
    perform tests.act_as(v_name);
    v_id := public.join_event(lower(' ' || v_event.invite_code || ' '), initcap(v_name), '🎁');
    perform tests.check_eq(v_id, v_event.id, 'join_event returns the event id');
  end loop;
  perform tests.check_eq(public.join_event(v_event.invite_code, 'Emma', '🎁'), v_event.id,
    'join_event is idempotent');

  perform tests.act_as('bob');
  perform tests.check_eq((select count(*) from public.events)::int, 1, 'member sees the event');
  perform tests.check_eq((select count(*) from public.event_members)::int, 5, 'member sees all members');
  perform tests.check_raises(format('select public.draw_secret_santa(%L)', v_event.id),
    'Seul le créateur', 'non-creator cannot draw');
  perform tests.check_raises(
    format('insert into public.exclusions (event_id, member_a, member_b) values (%L, %L, %L)',
      v_event.id, tests.uid('bob'), tests.uid('chloe')),
    'row-level security', 'non-creator cannot add exclusions');
  perform tests.check_raises(
    format('insert into public.events (name, invite_code, creator_id) values (%L, %L, %L)',
      'X', 'ABCDEF', tests.uid('bob')),
    'permission denied', 'events cannot be inserted directly');
  perform tests.check_raises(
    format('insert into public.event_members (event_id, user_id, display_name, avatar) values (%L, %L, %L, %L)',
      v_event.id, tests.uid('zoe'), 'Zoé', 'x'),
    'permission denied', 'members cannot be inserted directly');

  perform tests.act_as('alice');
  insert into public.exclusions (event_id, member_a, member_b)
  values (v_event.id, tests.uid('alice'), tests.uid('bob')),
         (v_event.id, tests.uid('david'), tests.uid('chloe'));
  perform tests.check_raises(
    format('insert into public.exclusions (event_id, member_a, member_b) values (%L, %L, %L)',
      v_event.id, tests.uid('bob'), tests.uid('alice')),
    'duplicate key', 'exclusion pairs are unordered and unique');
  perform tests.check_eq((select count(*) from public.exclusions)::int, 2, 'creator sees exclusions');

  perform tests.act_as('bob');
  perform tests.check_eq((select count(*) from public.exclusions)::int, 0, 'members do not see exclusions');

  perform tests.act_as('zoe');
  perform tests.check_eq((select count(*) from public.events)::int, 0, 'outsider sees no event');
  perform tests.check_eq((select count(*) from public.event_members)::int, 0, 'outsider sees no member');
  perform tests.check_raises(format('select public.draw_secret_santa(%L)', v_event.id),
    'Seul le créateur', 'outsider cannot draw');
  perform tests.check_raises('select public.join_event(''ZZZZZZ'', ''Zoé'', ''x'')',
    'Code d''invitation inconnu', 'unknown invite code');

  perform tests.act_as('alice');
  perform public.draw_secret_santa(v_event.id);
  perform tests.check_raises(format('select public.draw_secret_santa(%L)', v_event.id),
    'déjà eu lieu', 'draw runs once');
  perform tests.check_eq((select status from public.events), 'drawn', 'event is drawn');

  perform tests.act_as('zoe');
  perform tests.check_raises(format('select public.join_event(%L, %L, %L)', v_event.invite_code, 'Zoé', 'x'),
    'déjà eu lieu', 'no join after the draw');

  perform tests.act_as('bob');
  perform tests.check_eq(tests.affected('delete from public.event_members where user_id = auth.uid()'), 0,
    'members cannot leave after the draw');
  perform tests.act_as_admin();
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- 2. Draw result: one cycle covering everyone, no self-management, exclusions respected
-- ---------------------------------------------------------------------------------------------
do $$
declare
  v_event uuid := tests.ctx('event')::uuid;
  v_current uuid := tests.uid('alice');
  v_seen uuid[] := array[]::uuid[];
begin
  perform tests.check_eq((select count(*) from public.assignments where event_id = v_event)::int, 5,
    'one assignment per member');
  for i in 1..5 loop
    v_seen := v_seen || v_current;
    select recipient_id into v_current from public.assignments
    where event_id = v_event and manager_id = v_current;
  end loop;
  perform tests.check_eq(v_current, tests.uid('alice'), 'assignments form a single cycle');
  perform tests.check_eq((select count(distinct s) from unnest(v_seen) s)::int, 5, 'cycle visits everyone');
  perform tests.check_eq((
    select count(*) from public.assignments a
    join public.exclusions x on x.event_id = a.event_id
      and least(x.member_a, x.member_b) = least(a.manager_id, a.recipient_id)
      and greatest(x.member_a, x.member_b) = greatest(a.manager_id, a.recipient_id)
    where a.event_id = v_event)::int, 0, 'no excluded pair in the draw');
  perform tests.check_eq((select count(*) from public.pools where event_id = v_event)::int, 5,
    'one pool per member');
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- 3. Activity: everyone pledges to every other pool, adds a secret idea to every other list and
--    one item to their own list; each manager configures their pool, confirms and spends.
-- ---------------------------------------------------------------------------------------------
do $$
declare
  v_event uuid := tests.ctx('event')::uuid;
  v_names text[] := array['alice', 'bob', 'chloe', 'david', 'emma'];
  v_me text;
  v_other text;
  v_target uuid;
begin
  foreach v_me in array v_names loop
    perform tests.act_as(v_me);
    insert into public.wishlist_items (event_id, owner_id, added_by, title, price_cents)
    values (v_event, auth.uid(), auth.uid(), 'Livre de ' || v_me, 2500);
    foreach v_other in array v_names loop
      continue when v_other = v_me;
      insert into public.contributions (event_id, recipient_id, contributor_id, amount_cents)
      values (v_event, tests.uid(v_other), auth.uid(), 1000);
      insert into public.wishlist_items (event_id, owner_id, added_by, is_secret, title)
      values (v_event, tests.uid(v_other), auth.uid(), true, 'Idée secrète de ' || v_me);
    end loop;
  end loop;

  foreach v_me in array v_names loop
    perform tests.act_as(v_me);
    perform tests.check_eq((select count(*) from public.assignments)::int, 1,
      v_me || ': rule 1, only the managed pool''s assignment is visible');
    select recipient_id into strict v_target from public.assignments;
    perform tests.check_eq(tests.affected(format(
      'update public.pools set deadline = %L, payment_method = %L, payment_value = %L, target_cents = 6000 where recipient_id = %L',
      date '2026-12-20', 'lydia', 'https://lydia.me/pot', v_target)), 1, 'manager updates their pool');
    perform tests.check_eq(tests.affected(format(
      'update public.contributions set status = %L where recipient_id = %L', 'confirmed', v_target)), 4,
      'manager confirms transfers on their pool');
    insert into public.expenses (event_id, recipient_id, label, amount_cents)
    values (v_event, v_target, 'Cadeau', 1500);
  end loop;
  perform tests.act_as_admin();
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- 4. The four golden rules, checked from every member's point of view
-- ---------------------------------------------------------------------------------------------
do $$
declare
  v_names text[] := array['alice', 'bob', 'chloe', 'david', 'emma'];
  v_me text;
  v_uid uuid;
  v_own public.safe_event_members;
begin
  foreach v_me in array v_names loop
    perform tests.act_as(v_me);
    v_uid := auth.uid();

    -- Rule 1: who manages my pool
    perform tests.check_eq((select count(*) from public.assignments where recipient_id = v_uid)::int, 0,
      v_me || ': rule 1, own manager hidden');
    perform tests.check_eq((select count(*) from public.assignments)::int, 1,
      v_me || ': sees only the assignment they manage');
    perform tests.check_eq((select count(*) from public.safe_event_members where managed_by_me)::int, 1,
      v_me || ': exactly one pool managed by me');
    perform tests.check_eq((select count(*) from public.pools where recipient_id = v_uid)::int, 0,
      v_me || ': own pool settings hidden');

    -- Rule 2: contributions on my pool
    perform tests.check_eq((select count(*) from public.contributions where recipient_id = v_uid)::int, 0,
      v_me || ': rule 2, own contributions hidden');
    perform tests.check_eq((select count(*) from public.contributions)::int, 16,
      v_me || ': sees contributions to the 4 other pools');

    -- Rule 3: expenses on my pool
    perform tests.check_eq((select count(*) from public.expenses where recipient_id = v_uid)::int, 0,
      v_me || ': rule 3, own expenses hidden');
    perform tests.check_eq((select count(*) from public.expenses)::int, 4,
      v_me || ': sees expenses of the 4 other pools');

    -- Rule 4: secret ideas on my wishlist
    perform tests.check_eq((select count(*) from public.wishlist_items where owner_id = v_uid and is_secret)::int, 0,
      v_me || ': rule 4, secret ideas on own list hidden');
    perform tests.check_eq((select count(*) from public.wishlist_items where owner_id = v_uid)::int, 1,
      v_me || ': sees own list item');
    perform tests.check_eq((select count(*) from public.wishlist_items)::int, 5 + 16,
      v_me || ': sees every public item and secret ideas on other lists');

    -- Secure view: nothing about my own pool, full totals for the others
    select * into strict v_own from public.safe_event_members where is_me;
    perform tests.check(
      v_own.deadline is null and v_own.target_cents is null and v_own.payment_method is null
      and v_own.payment_value is null and v_own.pledged_cents is null and v_own.confirmed_cents is null
      and v_own.spent_cents is null and v_own.remaining_cents is null and not v_own.managed_by_me,
      v_me || ': own row in safe_event_members carries no pool data');
    perform tests.check_eq((
      select count(*) from public.safe_event_members
      where not is_me and confirmed_cents = 4000 and pledged_cents = 0 and spent_cents = 1500
        and remaining_cents = 2500 and payment_method = 'lydia' and deadline = date '2026-12-20')::int, 4,
      v_me || ': other pools show their totals');
  end loop;
  perform tests.act_as_admin();
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- 5. Writes that must be refused
-- ---------------------------------------------------------------------------------------------
do $$
declare
  v_event uuid := tests.ctx('event')::uuid;
  v_bob uuid := tests.uid('bob');
  v_target uuid;
  v_other uuid;
  v_pledge uuid;
  v_confirmed uuid;
begin
  perform tests.act_as('bob');
  select recipient_id into strict v_target from public.assignments;
  select user_id into v_other from public.event_members
  where user_id not in (v_bob, v_target) limit 1;

  perform tests.check_raises(format(
    'insert into public.contributions (event_id, recipient_id, contributor_id, amount_cents) values (%L, %L, %L, 500)',
    v_event, v_bob, v_bob), 'violates', 'cannot pledge to own pool');
  perform tests.check_raises(format(
    'insert into public.contributions (event_id, recipient_id, contributor_id, amount_cents) values (%L, %L, %L, 500)',
    v_event, v_other, v_target), 'row-level security', 'cannot pledge on behalf of someone else');
  perform tests.check_raises(format(
    'insert into public.wishlist_items (event_id, owner_id, added_by, is_secret, title) values (%L, %L, %L, true, %L)',
    v_event, v_bob, v_bob, 'x'), 'violates', 'cannot add a secret idea to own list');
  perform tests.check_raises(format(
    'insert into public.wishlist_items (event_id, owner_id, added_by, is_secret, title) values (%L, %L, %L, false, %L)',
    v_event, v_other, v_bob, 'x'), 'violates', 'cannot add a public item to someone else''s list');
  perform tests.check_raises('update public.wishlist_items set is_secret = false where added_by = auth.uid()',
    'permission denied', 'is_secret cannot be changed');
  perform tests.check_raises(format(
    'insert into public.expenses (event_id, recipient_id, label, amount_cents) values (%L, %L, %L, 100)',
    v_event, v_other, 'x'), 'row-level security', 'expenses only by the pool manager');
  perform tests.check_raises(format(
    'insert into public.assignments (event_id, recipient_id, manager_id) values (%L, %L, %L)',
    v_event, v_bob, v_bob), 'permission denied', 'assignments are read-only');

  perform tests.check_eq(tests.affected(format(
    'update public.pools set payment_value = %L where recipient_id = %L', 'x', v_bob)), 0,
    'cannot edit own pool');
  perform tests.check_eq(tests.affected(format(
    'update public.pools set payment_value = %L where recipient_id = %L', 'x', v_other)), 0,
    'cannot edit a pool one does not manage');
  perform tests.check_eq(tests.affected(format(
    'delete from public.expenses where recipient_id = %L', v_other)), 0,
    'cannot delete expenses of a pool one does not manage');
  perform tests.check_eq(tests.affected(format(
    'update public.contributions set status = %L where recipient_id = %L and contributor_id <> auth.uid()',
    'pledged', v_other)), 0, 'cannot touch other members'' contributions');

  insert into public.contributions (event_id, recipient_id, contributor_id, amount_cents)
  values (v_event, v_other, v_bob, 700) returning id into v_pledge;
  perform tests.check_raises(format(
    'update public.contributions set status = %L where id = %L', 'confirmed', v_pledge),
    'Seul le responsable', 'contributor cannot confirm their own pledge');
  perform tests.check_eq(tests.affected(format(
    'update public.contributions set amount_cents = 800 where id = %L', v_pledge)), 1,
    'contributor can edit a pending pledge');
  perform tests.check_eq(tests.affected(format('delete from public.contributions where id = %L', v_pledge)), 1,
    'contributor can withdraw a pending pledge');

  select id into strict v_confirmed from public.contributions
  where contributor_id = v_bob and recipient_id = v_other;
  perform tests.check_raises(format(
    'update public.contributions set amount_cents = 1 where id = %L', v_confirmed),
    'promesse non confirmée', 'confirmed amounts are frozen');
  perform tests.check_eq(tests.affected(format('delete from public.contributions where id = %L', v_confirmed)), 0,
    'contributor cannot delete a confirmed contribution');

  perform tests.check_raises('update public.events set status = ''lobby''', 'permission denied',
    'event status cannot be changed directly');

  perform tests.act_as('zoe');
  perform tests.check_eq((
    (select count(*) from public.pools) + (select count(*) from public.contributions)
    + (select count(*) from public.expenses) + (select count(*) from public.wishlist_items)
    + (select count(*) from public.assignments) + (select count(*) from public.safe_event_members))::int, 0,
    'outsider sees nothing');

  perform tests.act_as_admin();
  perform set_config('request.jwt.claims', '', false);
  execute 'set role anon';
  perform tests.check_raises('select count(*) from public.events', 'permission denied', 'anon: events');
  perform tests.check_raises('select count(*) from public.safe_event_members', 'permission denied', 'anon: view');
  perform tests.check_raises('select public.create_event(''x'', ''x'', ''x'')', 'permission denied',
    'anon: create_event');
  perform tests.act_as_admin();
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- 6. Draw with exclusions: 100 draws of 8 members with 6 exclusions, plus infeasible setups
-- ---------------------------------------------------------------------------------------------
create function tests.make_event(p_size integer, p_exclusions integer[][]) returns uuid
language plpgsql as $$
declare
  v_event public.events;
begin
  perform tests.act_as('m1');
  v_event := public.create_event('Tirage', 'M1', 'x');
  for i in 2..p_size loop
    perform tests.act_as('m' || i);
    perform public.join_event(v_event.invite_code, 'M' || i, 'x');
  end loop;
  perform tests.act_as('m1');
  if p_exclusions is not null then
    for i in 1..array_length(p_exclusions, 1) loop
      insert into public.exclusions (event_id, member_a, member_b)
      values (v_event.id, tests.uid('m' || p_exclusions[i][1]), tests.uid('m' || p_exclusions[i][2]));
    end loop;
  end if;
  return v_event.id;
end;
$$;
grant execute on function tests.make_event(integer, integer[][]) to authenticated;

do $$
declare
  v_event uuid;
  v_current uuid;
  v_first_targets uuid[] := array[]::uuid[];
begin
  for trial in 1..100 loop
    v_event := tests.make_event(8, array[[1, 2], [3, 4], [5, 6], [7, 8], [1, 3], [2, 4]]);
    perform public.draw_secret_santa(v_event);
    perform tests.act_as_admin();

    perform tests.check_eq((
      select count(*) from public.assignments a
      join public.exclusions x on x.event_id = a.event_id
        and least(x.member_a, x.member_b) = least(a.manager_id, a.recipient_id)
        and greatest(x.member_a, x.member_b) = greatest(a.manager_id, a.recipient_id)
      where a.event_id = v_event)::int, 0, 'trial ' || trial || ': exclusions respected');

    v_current := tests.uid('m1');
    for i in 1..8 loop
      select recipient_id into strict v_current from public.assignments
      where event_id = v_event and manager_id = v_current;
      perform tests.check(i = 8 or v_current <> tests.uid('m1'), 'trial ' || trial || ': single cycle');
    end loop;
    perform tests.check_eq(v_current, tests.uid('m1'), 'trial ' || trial || ': cycle closes');

    v_first_targets := v_first_targets
      || (select recipient_id from public.assignments where event_id = v_event and manager_id = tests.uid('m1'));
  end loop;
  perform tests.check((select count(distinct t) from unnest(v_first_targets) t) >= 3,
    'draws are randomized');

  -- Bowtie: m3 is the only bridge between {m1, m2} and {m4, m5}; every member has two allowed
  -- partners, but no single cycle exists.
  v_event := tests.make_event(5, array[[1, 4], [1, 5], [2, 4], [2, 5]]);
  perform tests.check_raises(format('select public.draw_secret_santa(%L)', v_event),
    'Tirage impossible avec ces exclusions', 'infeasible exclusions are reported');
  perform tests.check_eq((select status from public.events where id = v_event), 'lobby',
    'failed draw leaves the event in the lobby');

  v_event := tests.make_event(4, array[[1, 2], [1, 3]]);
  perform tests.check_raises(format('select public.draw_secret_santa(%L)', v_event),
    'trop d''exclusions', 'member with fewer than two allowed partners');

  v_event := tests.make_event(3, null);
  perform tests.check_raises(format('select public.draw_secret_santa(%L)', v_event),
    'au moins 4', 'minimum group size');

  perform tests.act_as_admin();
end;
$$;

-- Leave no test helpers behind in the database.
drop schema tests cascade;
