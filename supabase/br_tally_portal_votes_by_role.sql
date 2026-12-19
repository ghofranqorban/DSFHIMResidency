-- Best Resident: count a portal vote under the group of the account that cast it.
--
-- Until now best_resident_tally() labelled EVERY vote cast inside the portal as 'resident',
-- so a consultant who voted from their portal account was shown among the residents in the
-- "Votes from" line of the rankings and in the Hall of Fame podium card. From now on:
--   consultant, pd, deputy_pd, dio, ceo  ->  'consultant'
--   everyone else (resident, chief, an account that no longer exists)  ->  'resident'
-- Votes from the two Google Forms are untouched. No vote is added, removed or re-weighted:
-- 'total', 'senior' and 'junior' come out exactly as before, only the split by group moves.
-- The Votes cast tab in index.html applies the same rule (portalGroup).
--
-- This is the function from add_best_resident_external_votes.sql with one change: the first
-- branch of "allv". If the live function was edited by hand since that file was run, compare
-- first:   select pg_get_functiondef('best_resident_tally(int,int)'::regprocedure);
--
-- Winners locked BEFORE this is run keep the split saved in their podium at the time.
-- Idempotent. To go back, run section 3 of add_best_resident_external_votes.sql again.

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
     where v.academic_year = ay and v.quarter = q
    union all
    select e.source, e.voted_senior_id, e.voted_junior_id
      from best_resident_external_votes e
     where e.academic_year = ay and e.quarter = q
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

-- Check, for the quarter being voted on now (AY 2026-27, Q1). As of 19 Dec 2026 expect
-- total 6 and by_source {"resident": 5, "nurse": 0, "consultant": 1}.
select best_resident_tally(2026, 1) -> 'total'     as total,
       best_resident_tally(2026, 1) -> 'by_source' as by_source;
