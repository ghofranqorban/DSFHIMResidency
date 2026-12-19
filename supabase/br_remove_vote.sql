-- Best Resident: the Program Director can remove a vote, and put it back.
--
-- A vote is never deleted. It is marked removed (removed_at, removed_by) and from then on it is
-- not counted anywhere; "Restore" clears the mark. Why a mark and not a delete:
--   * a deleted form vote would come straight back the next time the response sheet's syncAll()
--     is run, or the person resubmits the form;
--   * the PD can see what was removed, when, and undo a mistake.
--
-- Rules:
--   * Only role 'pd' can remove or restore (the function below checks; nobody gets a new table rule).
--   * Not once the quarter's winners are locked (best_resident_winners.announced): the result is final.
--   * A voter cannot bring their own removed vote back by voting again: the mark stays.
--
-- RUN THIS BEFORE the new external-vote function is deployed and before the page change goes
-- live: both read the new columns. Changes no existing vote. Idempotent.
-- Needs br_tally_portal_votes_by_role.sql and br_block_double_vote.sql to have been run (they were,
-- 19 Dec 2026): this file replaces best_resident_tally() and br_votes_block_double() again.

-- ── 1. Stop before changing anything if what this relies on is not there ─────────────────────
do $$
begin
  if to_regprocedure('public.app_role()') is null
     or to_regprocedure('public.br_is_lead()') is null
     or to_regprocedure('public.br_public(integer,integer)') is null
     or to_regprocedure('public.br_name_key(text)') is null then
    raise exception 'An earlier Best Resident file has not been run. Nothing has been changed.';
  end if;
  perform v.profile_id, v.academic_year, v.quarter from public.best_resident_votes v limit 1;
  perform e.id, e.source, e.academic_year, e.quarter from public.best_resident_external_votes e limit 1;
  perform w.academic_year, w.quarter, w.announced from public.best_resident_winners w limit 1;
end $$;

-- ── 2. The mark ──────────────────────────────────────────────────────────────────────────────
alter table public.best_resident_votes
  add column if not exists removed_at timestamptz,
  add column if not exists removed_by uuid;
alter table public.best_resident_external_votes
  add column if not exists removed_at timestamptz,
  add column if not exists removed_by uuid;

-- A voter may change their own vote (br_votes_change), but not the mark: whatever an update
-- from anyone but the PD says about removed_at / removed_by is put back as it was.
create or replace function br_votes_guard_removed()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  if tg_op = 'INSERT' then
    if not coalesce(app_role() = 'pd', false) then
      new.removed_at := null; new.removed_by := null;
    end if;
  elsif (new.removed_at is distinct from old.removed_at or new.removed_by is distinct from old.removed_by)
        and not coalesce(app_role() = 'pd', false) then
    new.removed_at := old.removed_at;
    new.removed_by := old.removed_by;
  end if;
  return new;
end $$;

drop trigger if exists br_votes_guard_removed on public.best_resident_votes;
create trigger br_votes_guard_removed
  before insert or update on public.best_resident_votes
  for each row execute function br_votes_guard_removed();

-- ── 3. Remove / restore: the PD only, and only until the winners are locked ──────────────────
-- kind 'portal': ref is the voter's profile id.   kind 'form': ref is the external vote's id.
create or replace function br_set_vote_removed(kind text, ref uuid, ay int, q int, removed boolean)
returns void
language plpgsql security definer set search_path = public
as $$
declare n int;
begin
  if not coalesce(app_role() = 'pd', false) then
    raise exception 'Only the Program Director can remove or restore a vote.';
  end if;
  if exists (select 1 from best_resident_winners w
              where w.academic_year = ay and w.quarter = q and coalesce(w.announced, false)) then
    raise exception 'The winners of this quarter are locked. Votes can no longer be removed or restored.';
  end if;

  if kind = 'portal' then
    update best_resident_votes v
       set removed_at = case when removed then now() end,
           removed_by = case when removed then auth.uid() end
     where v.profile_id = ref and v.academic_year = ay and v.quarter = q;
  elsif kind = 'form' then
    update best_resident_external_votes e
       set removed_at = case when removed then now() end,
           removed_by = case when removed then auth.uid() end
     where e.id = ref and e.academic_year = ay and e.quarter = q;
  else
    raise exception 'Unknown kind of vote: %', kind;
  end if;
  get diagnostics n = row_count;
  if n = 0 then raise exception 'That vote was not found.'; end if;
end $$;

revoke all on function br_set_vote_removed(text, uuid, int, int, boolean) from public;
grant execute on function br_set_vote_removed(text, uuid, int, int, boolean) to authenticated;

-- ── 4. Counting: a removed vote is not counted ───────────────────────────────────────────────
-- best_resident_tally() from br_tally_portal_votes_by_role.sql, with "removed_at is null" added
-- to both branches of allv. Nothing else differs.
create or replace function best_resident_tally(ay int, q int)
returns jsonb
language sql stable security definer set search_path = public
as $$
  with allv as (
    select case when p.role in ('consultant', 'pd', 'deputy_pd', 'dio', 'ceo')
                then 'consultant' else 'resident' end as src,
           v.voted_senior_id as sid, v.voted_junior_id as jid
      from best_resident_votes v
      left join profiles p on p.id = v.profile_id
     where v.academic_year = ay and v.quarter = q and v.removed_at is null
    union all
    select e.source, e.voted_senior_id, e.voted_junior_id
      from best_resident_external_votes e
     where e.academic_year = ay and e.quarter = q and e.removed_at is null
  ),
  shown as (select br_is_lead() or br_public(ay, q) as ok)
  select jsonb_build_object(
    'academic_year', ay,
    'quarter',       q,
    'total',         (select count(*) from allv),
    'by_source',     jsonb_build_object(
                       'resident',   (select count(*) from allv where src = 'resident'),
                       'nurse',      (select count(*) from allv where src = 'nurse'),
                       'consultant', (select count(*) from allv where src = 'consultant')),
    'senior', case when (select ok from shown) then coalesce((
                select jsonb_object_agg(t.rid, t.n) from (
                  select sid::text as rid, count(*) as n from allv
                  where sid is not null group by sid) t), '{}'::jsonb)
              else '{}'::jsonb end,
    'junior', case when (select ok from shown) then coalesce((
                select jsonb_object_agg(t.rid, t.n) from (
                  select jid::text as rid, count(*) as n from allv
                  where jid is not null group by jid) t), '{}'::jsonb)
              else '{}'::jsonb end,
    'senior_by_source', case when (select ok from shown) then coalesce((
                select jsonb_object_agg(t.rid, t.s) from (
                  select sid::text as rid,
                         jsonb_build_object(
                           'resident',   count(*) filter (where src = 'resident'),
                           'nurse',      count(*) filter (where src = 'nurse'),
                           'consultant', count(*) filter (where src = 'consultant')) as s
                  from allv where sid is not null group by sid) t), '{}'::jsonb)
              else '{}'::jsonb end,
    'junior_by_source', case when (select ok from shown) then coalesce((
                select jsonb_object_agg(t.rid, t.s) from (
                  select jid::text as rid,
                         jsonb_build_object(
                           'resident',   count(*) filter (where src = 'resident'),
                           'nurse',      count(*) filter (where src = 'nurse'),
                           'consultant', count(*) filter (where src = 'consultant')) as s
                  from allv where jid is not null group by jid) t), '{}'::jsonb)
              else '{}'::jsonb end);
$$;

revoke all on function best_resident_tally(int, int) from public;
grant execute on function best_resident_tally(int, int) to authenticated;

-- ── 5. Double-vote rule: a removed form vote no longer blocks the portal vote ────────────────
-- br_votes_block_double() from br_block_double_vote.sql, with "e.removed_at is null" added.
create or replace function br_votes_block_double()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  r   text;
  hit text;
begin
  -- Changing a vote already cast is not a second vote.
  if exists (select 1 from best_resident_votes v
              where v.profile_id = new.profile_id
                and v.academic_year = new.academic_year and v.quarter = new.quarter) then
    return new;
  end if;

  select p.role into r from profiles p where p.id = new.profile_id;
  if r is null or r not in ('consultant', 'pd', 'deputy_pd', 'dio', 'ceo') then
    return new;
  end if;

  select e.voter_name into hit
    from best_resident_external_votes e
   where e.source = 'consultant'
     and e.removed_at is null
     and e.academic_year = new.academic_year and e.quarter = new.quarter
     and br_name_key(e.voter_name) <> ''
     and br_name_key(e.voter_name) in (
           select br_name_key(p.display_name) from profiles p where p.id = new.profile_id
           union all
           select br_name_key(c.name)
             from profiles p join consultants c on c.id = p.consultant_id
            where p.id = new.profile_id
              and (string_to_array(br_name_key(c.name), ' ') @> string_to_array(br_name_key(p.display_name), ' ')
                or string_to_array(br_name_key(p.display_name), ' ') @> string_to_array(br_name_key(c.name), ' ')))
   limit 1;

  if hit is not null then
    raise exception 'Your vote for this quarter was already received from the consultants'' form, under the name "%". Each person has one vote.', hit;
  end if;
  return new;
end $$;

-- ── 6. Check what you got ────────────────────────────────────────────────────────────────────
-- Expect: nothing removed yet, and the same total and split as before this file.
select (select count(*) from public.best_resident_votes          where removed_at is not null) as portal_votes_removed,
       (select count(*) from public.best_resident_external_votes where removed_at is not null) as form_votes_removed,
       best_resident_tally(2026, 1) -> 'total'     as total,
       best_resident_tally(2026, 1) -> 'by_source' as by_source;
