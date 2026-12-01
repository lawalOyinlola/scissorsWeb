-- Verification for supabase/migrations/20261201120000_short_links_rls.sql.
--
-- Run the whole file in the Supabase SQL editor (it runs as `postgres`).
-- It creates two throwaway users and links inside one transaction, checks
-- every policy as user A and as anon, then rolls everything back.
--
-- Pass: the last result row reads "PASS: short_links RLS checks passed".
-- Fail: the run stops with an error that starts with "FAIL".

begin;

-- 0. The table has RLS on and exactly the three policies from the migration.
--    Any other policy is ORed in and can widen access.
do $$
declare
  extra text;
begin
  if not (select relrowsecurity from pg_class where oid = 'public.short_links'::regclass) then
    raise exception 'FAIL setup: row-level security is off on public.short_links';
  end if;

  select string_agg(format('%s (%s, %s)', policyname, cmd, permissive), ', ')
  into extra
  from pg_policies
  where schemaname = 'public'
    and tablename = 'short_links'
    and policyname not in (
      'short_links_select_own',
      'short_links_insert_own',
      'short_links_delete_own'
    );
  if extra is not null then
    raise exception 'FAIL setup: unexpected policies on short_links: %', extra;
  end if;

  if (select count(*) from pg_policies
      where schemaname = 'public' and tablename = 'short_links') <> 3 then
    raise exception 'FAIL setup: short_links does not have all three owner policies';
  end if;
end
$$;

-- Two throwaway users and one link each, created as postgres (bypasses RLS).
insert into auth.users (id, email)
values
  ('00000000-0000-4000-8000-00000000000a', 'rls-test-a@example.invalid'),
  ('00000000-0000-4000-8000-00000000000b', 'rls-test-b@example.invalid');

insert into public.short_links (user_id, long_link, short_link)
values
  ('00000000-0000-4000-8000-00000000000a', 'https://example.com/a', 'https://spoo.me/rls-a'),
  ('00000000-0000-4000-8000-00000000000b', 'https://example.com/b', 'https://spoo.me/rls-b');

-- Act as user A.
set local role authenticated;
select set_config(
  'request.jwt.claims',
  '{"sub":"00000000-0000-4000-8000-00000000000a","role":"authenticated"}',
  true
);

do $$
declare
  n integer;
begin
  -- 1. A sees only A's rows, even with no user_id filter.
  select count(*) into n
  from public.short_links
  where user_id in (
    '00000000-0000-4000-8000-00000000000a',
    '00000000-0000-4000-8000-00000000000b'
  );
  if n <> 1 then
    raise exception 'FAIL select: user A sees % test rows, expected 1', n;
  end if;

  select count(*) into n
  from public.short_links
  where user_id <> auth.uid() or user_id is null;
  if n <> 0 then
    raise exception 'FAIL select: user A sees % rows owned by someone else', n;
  end if;

  -- 2. A cannot delete B's row. RLS hides it, so zero rows are affected.
  delete from public.short_links
  where user_id = '00000000-0000-4000-8000-00000000000b';
  get diagnostics n = row_count;
  if n <> 0 then
    raise exception 'FAIL delete: user A deleted % of user B''s rows', n;
  end if;

  -- 3. A cannot insert a row owned by B.
  begin
    insert into public.short_links (user_id, long_link, short_link)
    values ('00000000-0000-4000-8000-00000000000b', 'https://example.com/x', 'https://spoo.me/rls-x');
    raise exception 'FAIL insert: user A inserted a row with user_id set to user B';
  exception
    when insufficient_privilege then null; -- expected: RLS violation (42501)
  end;

  -- 4. An insert with no user_id gets A as the owner.
  insert into public.short_links (long_link, short_link)
  values ('https://example.com/a2', 'https://spoo.me/rls-a2');
  select count(*) into n
  from public.short_links
  where short_link = 'https://spoo.me/rls-a2'
    and user_id = '00000000-0000-4000-8000-00000000000a';
  if n <> 1 then
    raise exception 'FAIL insert: default owner is not the caller';
  end if;

  -- 5. A cannot update any row, including A's own.
  begin
    update public.short_links set long_link = 'https://evil.example' where true;
    raise exception 'FAIL update: authenticated role can update short_links';
  exception
    when insufficient_privilege then null; -- expected: no UPDATE grant
  end;

  -- 6. A can delete A's own row.
  delete from public.short_links
  where user_id = '00000000-0000-4000-8000-00000000000a';
  get diagnostics n = row_count;
  if n <> 2 then
    raise exception 'FAIL delete: user A deleted % own rows, expected 2', n;
  end if;
end
$$;

-- Act as an anonymous visitor (anon key, no session).
reset role;
set local role anon;
select set_config('request.jwt.claims', '{"role":"anon"}', true);

do $$
begin
  begin
    perform 1 from public.short_links limit 1;
    raise exception 'FAIL anon: anon role can read short_links';
  exception
    when insufficient_privilege then null; -- expected: no grant to anon
  end;
end
$$;

reset role;
select 'PASS: short_links RLS checks passed' as result;

rollback;
