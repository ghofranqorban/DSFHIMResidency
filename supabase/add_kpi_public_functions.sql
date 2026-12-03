-- DSFH Residency Portal — add_kpi_public_functions.sql
-- Run in: Supabase → SQL Editor → New query.  Safe to run more than once.
--
-- STAGE 1 of "a resident reads only their own KPI rows" (PD decision, 15 Nov 2026).
-- This file ONLY ADDS functions. It changes no table, no rule and no data, and nothing in the
-- portal behaves differently until the matching portal code is live. Nobody loses access to
-- anything by running it.
--
-- WHY: today every signed-in account downloads every resident's attendance, quiz marks, KPI
-- scores, submissions and research rows, because the rankings are worked out in the browser.
-- These functions work the same figures out in the database and hand back only what the screens
-- show: a count, a share, a top-five, a top-three. Once the portal reads them (stage 1), the
-- tables themselves can be closed to own-row reading (stage 2, separate files).
--
-- The rules below are a second copy of rules that also live in index.html (calcKPI,
-- canmedsVerdicts, brKpiParts, quizTop). Change one, change the other, then compare the two for
-- every resident with kpi_stats_check(ay), which answers leadership only. Built against 90
-- randomised data sets on 15 Nov 2026, each matching the portal's own figures exactly.
--
-- Public (any signed-in account):
--   kpi_report(ay)             the Performance Report's figures and podiums, live year
--   best_resident_kpi(ay, q)   one KPI score per candidate for the Best Resident standings
--   quiz_board(ay, active)     per quiz: average, number marked, and who holds the top places
--   kpi_campaign_years()       the years in which any awareness campaign is on record
--   kpi_sees_all()             true for PD, Deputy, DIO, CEO, Chief
-- Leadership only:
--   kpi_stats_check(ay)        the per-resident figures, for the parity check
-- Internal (nobody can call them directly):
--   _kpi_round, _kpi_num, _kpi_note_json, _kpi_note, _kpi_pub_stage, _kpi_cfg, _kpi_stats

-- ─── 0. Small helpers ───────────────────────────────────────────────────────────────────────────
-- JavaScript's Math.round, on a double. numeric round() would differ on values such as
-- 23/40*100, which a double holds as 57.49999999999999 (the portal shows 57, numeric says 58).
create or replace function public._kpi_round(x double precision)
returns int language sql immutable
as $$ select floor(x + 0.5)::int $$;

-- A scoring number as the portal's scoringFrom() reads it: a number from 0 to 100, else the default.
create or replace function public._kpi_num(v jsonb, d int)
returns int language sql immutable
as $$
  select case when jsonb_typeof(v) = 'number' and (v #>> '{}')::numeric between 0 and 100
              then floor((v #>> '{}')::double precision + 0.5)::int
              else d end
$$;

-- A submission's note is JSON when the form wrote it and free text when a person did
-- (the portal's parseProposalNote). INTERNAL: the whole note.
create or replace function public._kpi_note_json(note text)
returns jsonb language plpgsql immutable
as $$
declare j jsonb;
begin
  if note is null or btrim(note) = '' then return '{}'::jsonb; end if;
  begin
    j := note::jsonb;
  exception when others then
    return jsonb_build_object('raw', note);
  end;
  if jsonb_typeof(j) <> 'object' then return jsonb_build_object('raw', note); end if;
  return j;
end $$;

-- Only the fields the Resident Research wall prints ever leave the database.
create or replace function public._kpi_note(note text)
returns jsonb language sql immutable
as $$
  select coalesce((select jsonb_object_agg(e.key, e.value) from jsonb_each(public._kpi_note_json(note)) e
                    where e.key in ('title', 'journal', 'year', 'type', 'authors', 'raw')), '{}'::jsonb)
$$;

-- A research submission carries its stage (IRB approved / submitted / published) in the note.
-- Older ones carry none and were all published articles. Only a PUBLISHED one is a publication
-- (the portal's pubStage / propFieldKey).
create or replace function public._kpi_pub_stage(note text)
returns text language sql immutable
as $$ select coalesce(nullif(public._kpi_note_json(note) ->> 'stage', ''), 'published') $$;

-- Who reads every resident's rows. is_pd_or_chief() leaves the CEO out, so it is not reused here.
create or replace function public.kpi_sees_all()
returns boolean language sql stable security definer set search_path = public
as $$ select coalesce(app_role() in ('pd', 'deputy_pd', 'dio', 'ceo', 'chief'), false) $$;

-- The scoring settings (Control Centre > Scoring), read the way scoringFrom() reads them:
-- a Best Resident split that does not add up falls back to the standard one as a whole.
create or replace function public._kpi_cfg()
returns table (std_quiz int, std_att int, br_quiz int, br_mm int, br_teach int)
language sql stable security definer set search_path = public
as $$
  with v as (select coalesce((select value from portal_settings where key = 'scoring'), '{}'::jsonb) as j),
  n as (
    select _kpi_num(j #> '{standards,quiz}', 60)       as sq,
           _kpi_num(j #> '{standards,attendance}', 75) as sa,
           _kpi_num(j #> '{br,kpiPct}', 60)  as bk, _kpi_num(j #> '{br,votePct}', 40) as bv,
           _kpi_num(j #> '{br,quiz}', 30)    as bq, _kpi_num(j #> '{br,mm}', 15)      as bm,
           _kpi_num(j #> '{br,teach}', 15)   as bt
      from v
  )
  select sq, sa,
         case when bk + bv = 100 and bq + bm + bt = bk then bq else 30 end,
         case when bk + bv = 100 and bq + bm + bt = bk then bm else 15 end,
         case when bk + bv = 100 and bq + bm + bt = bk then bt else 15 end
    from n;
$$;

-- ─── 1. Per-resident figures for one academic year ──────────────────────────────────────────────
-- One row per resident on the live roster (active, not an outside rotator, cohort already started),
-- carrying what calcKPI() and canmedsVerdicts() compute in the browser. INTERNAL: these are the
-- very details residents must not read about each other, so nobody is granted this function.
create or replace function public._kpi_stats(p_ay int)
returns table (
  resident_id bigint, name text, level text,
  mm_total int, mm_att int, mm_pct int,
  t_total int,  t_att int,  t_pct int,
  quiz_n int, quiz_avg int, pres_count int,
  seats int, chief boolean, pub_count int, irb_open boolean,
  qi boolean, f_publication boolean, f_oral boolean, f_poster boolean,
  f_awards boolean, f_volunteering boolean,
  met int, not_met int, states jsonb)
language sql stable security definer set search_path = public
as $$
  with cfg as (select * from _kpi_cfg()),
  ros as (
    select r.id, r.name, r.level, r.chief_role
      from residents r
     where r.active
       and not coalesce(r.outside_rotator, false)
       and (r.year_started is null or now() >= make_timestamptz(r.year_started, 10, 1, 0, 0, 0, 'Asia/Riyadh'))
  ),
  -- Attendance: one mark per resident per session date within a block (the last one saved wins),
  -- exactly as the attendance grid holds it. 'O' (off / not rostered) is not counted at all.
  mm as (
    select x.resident_id,
           count(*)::int as total,
           count(*) filter (where x.status in ('P', 'E', 'L'))::int as att,
           sum(case when x.status in ('P', 'E') then 1.0 when x.status = 'L' then 0.5 else 0 end)::double precision as score
      from (select distinct on (s.block_number, s.session_date, a.resident_id) a.resident_id, a.status
              from mm_attendance a join mm_sessions s on s.id = a.session_id
             where s.academic_year::text = p_ay::text
             order by s.block_number, s.session_date, a.resident_id, a.id desc) x
     where x.status is not null and x.status <> '' and x.status <> 'O'
     group by x.resident_id
  ),
  te as (
    select x.resident_id,
           count(*)::int as total,
           count(*) filter (where x.status in ('P', 'E', 'L'))::int as att,
           sum(case when x.status in ('P', 'E') then 1.0 when x.status = 'L' then 0.5 else 0 end)::double precision as score
      from (select distinct on (s.block_number, s.session_date, a.resident_id) a.resident_id, a.status
              from teaching_attendance a join teaching_sessions s on s.id = a.session_id
             where s.academic_year::text = p_ay::text
             order by s.block_number, s.session_date, a.resident_id, a.id desc) x
     where x.status is not null and x.status <> '' and x.status <> 'O'
     group by x.resident_id
  ),
  -- Quiz average: each published quiz as a whole percent, then the mean of those, rounded.
  qz as (
    select s.resident_id, count(*)::int as n,
           _kpi_round(sum(_kpi_round(coalesce(s.score::double precision / nullif(q.max_score, 0)::double precision * 100, 0)))::double precision / count(*)) as avg
      from quiz_scores s join quizzes q on q.id = s.quiz_id
     where q.academic_year::text = p_ay::text and q.published and s.score is not null
     group by s.resident_id
  ),
  pres as (
    select u.rid, count(*)::int as n
      from (select m.id, m.presenter_resident_id as rid from mm_sessions m
             where m.academic_year::text = p_ay::text and m.presenter_resident_id is not null
            union
            select m.id, m.moderator_resident_id from mm_sessions m
             where m.academic_year::text = p_ay::text and m.moderator_resident_id is not null) u
     group by u.rid
  ),
  seat as (
    select c.resident_id, count(*)::int as n from committee_memberships c
     where c.academic_year::text = p_ay::text group by c.resident_id
  ),
  -- Research is per training, not per year, so it is not filtered by year.
  rp as (
    select p.resident_id, count(*)::int as n,
           count(*) filter (where p.status = 'published')::int as pub,
           coalesce(bool_or(p.status in ('irb_approved', 'submitted')), false) as irb
      from research_projects p group by p.resident_id
  ),
  -- Approved yearly submissions of this year, by kind (quarterly ones carry their quarter and do not count here).
  kp as (
    select k.resident_id::bigint as rid,
           bool_or(k.field_key = 'publication' and _kpi_pub_stage(k.note) = 'published') as publication,
           bool_or(k.field_key = 'qi')           as qi,
           bool_or(k.field_key = 'oral')         as oral,
           bool_or(k.field_key = 'poster')       as poster,
           bool_or(k.field_key = 'awards')       as awards,
           bool_or(k.field_key = 'volunteering') as volunteering
      from kpi_proposals k
     where k.status = 'approved' and k.academic_year::text = p_ay::text and coalesce(k.quarter, 0) = 0
     group by k.resident_id
  ),
  ks as (select * from kpi_scores s where s.academic_year::text = p_ay::text),
  -- A QI project counts for the whole training: anything approved or flagged in an earlier year.
  qip as (
    select k.resident_id::bigint as rid from kpi_proposals k
     where k.field_key = 'qi' and k.status = 'approved' and k.quarter is null and k.academic_year::int < p_ay
    union
    select s.resident_id from kpi_scores s where s.qi_participated and s.academic_year::int < p_ay
  ),
  camp as (
    select a.resident_id, count(*)::int as n from advocacy_activities a
     where a.academic_year::text = p_ay::text and a.kind = 'awareness_campaign' group by a.resident_id
  ),
  anyc as (select exists (select 1 from camp) as yes),
  base as (
    select r.id, r.name, r.level, (r.chief_role is not null) as chief,
           coalesce(mm.total, 0) as mm_total, coalesce(mm.att, 0) as mm_att,
           case when mm.total > 0 then _kpi_round(mm.score / mm.total * 100) end as mm_pct,
           coalesce(te.total, 0) as t_total, coalesce(te.att, 0) as t_att,
           case when te.total > 0 then _kpi_round(te.score / te.total * 100) end as t_pct,
           coalesce(qz.n, 0) as quiz_n, qz.avg as quiz_avg,
           coalesce(pres.n, 0) as pres_count,
           coalesce(seat.n, 0) as seats,
           coalesce(rp.n, 0) as proj_n, coalesce(rp.pub, 0) as pub_count, coalesce(rp.irb, false) as irb_open,
           (coalesce(ks.qi_participated, false) or coalesce(kp.qi, false)
              or exists (select 1 from qip where qip.rid = r.id)) as qi,
           (coalesce(kp.publication, false) or coalesce(ks.bonus_published, false) or coalesce(rp.pub, 0) > 0) as f_publication,
           (coalesce(kp.oral, false) or coalesce(ks.bonus_oral, false)) as f_oral,
           (coalesce(kp.poster, false) or coalesce(ks.bonus_poster, false)) as f_poster,
           (coalesce(kp.awards, false) or coalesce(ks.awards_honors, false)) as f_awards,
           (coalesce(kp.volunteering, false) or coalesce(ks.volunteering, false)) as f_volunteering,
           (ks.canmeds_verified_at is not null) as complete,
           coalesce(camp.n, 0) as camps,
           rr.ramp_state
      from ros r
      left join mm   on mm.resident_id = r.id
      left join te   on te.resident_id = r.id
      left join qz   on qz.resident_id = r.id
      left join pres on pres.rid = r.id
      left join seat on seat.resident_id = r.id
      left join rp   on rp.resident_id = r.id
      left join kp   on kp.rid = r.id
      left join ks   on ks.resident_id = r.id
      left join camp on camp.resident_id = r.id
      left join research_ramp rr on rr.resident_id = r.id
  ),
  -- The six judged CanMEDS standards. An empty domain is "awaiting" until the PD has confirmed
  -- the resident's record complete, and only then "not_met": not recorded is not the same as not met.
  v as (
    select b.*,
      case when b.quiz_n > 0 then case when b.quiz_avg >= c.std_quiz then 'met' else 'not_met' end
           else 'awaiting' end as s_expert,
      case when b.chief or b.seats > 0 then 'met'
           when b.complete then 'not_met' else 'awaiting' end as s_collab,
      case when b.qi then 'met'
           when b.complete then 'not_met' else 'awaiting' end as s_manager,
      case when b.camps > 0 then 'met'
           when not (select yes from anyc) then 'awaiting'
           when b.complete then 'not_met' else 'awaiting' end as s_advocate,
      case when b.ramp_state is null then 'awaiting'
           when b.ramp_state = 'met' then 'met'
           when b.ramp_state in ('on_track', 'at_risk', 'not_yet_due') then 'in_progress'
           when b.ramp_state in ('behind', 'not_met') then
                case when b.proj_n = 0 and not b.complete then 'awaiting' else 'not_met' end
           else 'awaiting' end as s_scholar,
      case when b.mm_pct is null or b.t_pct is null then 'awaiting'
           when b.mm_pct < c.std_att or b.t_pct < c.std_att then 'not_met'
           else 'met' end as s_prof
    from base b cross join cfg c
  )
  select v.id, v.name, v.level,
         v.mm_total, v.mm_att, v.mm_pct, v.t_total, v.t_att, v.t_pct,
         v.quiz_n, v.quiz_avg, v.pres_count,
         v.seats, v.chief, v.pub_count, v.irb_open,
         v.qi, v.f_publication, v.f_oral, v.f_poster, v.f_awards, v.f_volunteering,
         ((s_expert = 'met')::int + (s_collab = 'met')::int + (s_manager = 'met')::int
            + (s_advocate = 'met')::int + (s_scholar = 'met')::int + (s_prof = 'met')::int) as met,
         ((s_expert = 'not_met')::int + (s_collab = 'not_met')::int + (s_manager = 'not_met')::int
            + (s_advocate = 'not_met')::int + (s_scholar = 'not_met')::int + (s_prof = 'not_met')::int) as not_met,
         jsonb_build_object('expert', s_expert, 'collab', s_collab, 'manager', s_manager,
                            'advocate', s_advocate, 'scholar', s_scholar, 'prof', s_prof) as states
    from v;
$$;

-- Leadership only: the same rows, for the portal's parity check. Everyone else gets nothing.
create or replace function public.kpi_stats_check(p_ay int)
returns setof jsonb
language sql stable security definer set search_path = public
as $$
  select to_jsonb(s) from _kpi_stats(p_ay) s where kpi_sees_all();
$$;

-- ─── 2. The Performance Report ──────────────────────────────────────────────────────────────────
-- Everything the report prints for the live year, and nothing else: cohort figures, counts,
-- the podium (top five by standards met), the five performance podiums as ORDER ONLY (no value
-- leaves the database: PD decision 15 Nov 2026), and the published-research wall.
create or replace function public.kpi_report(p_ay int)
returns jsonb
language sql stable security definer set search_path = public
as $$
  with cfg as (select * from _kpi_cfg()),
  st as (select * from _kpi_stats(p_ay)),
  agg as (
    select count(*)::int as total,
           coalesce(_kpi_round(sum(st.mm_pct)::double precision / nullif(count(st.mm_pct), 0)), 0) as avg_mm,
           coalesce(_kpi_round(sum(st.t_pct)::double precision / nullif(count(st.t_pct), 0)), 0)   as avg_teach,
           coalesce(_kpi_round(sum(st.quiz_avg)::double precision / nullif(count(st.quiz_avg), 0)), 0) as avg_quiz,
           count(*) filter (where st.chief or st.seats > 0)::int as comm_n,
           count(*) filter (where st.f_publication)::int  as a_publication,
           count(*) filter (where st.qi)::int             as a_qi,
           count(*) filter (where st.f_oral)::int         as a_oral,
           count(*) filter (where st.f_poster)::int       as a_poster,
           count(*) filter (where st.f_awards)::int       as a_awards,
           count(*) filter (where st.f_volunteering)::int as a_volunteering,
           count(st.mm_pct)::int as mm_den,
           count(*) filter (where st.mm_pct >= c.std_att)::int as mm_n,
           count(st.quiz_avg)::int as qz_den,
           count(*) filter (where st.quiz_avg >= c.std_quiz)::int as qz_n,
           count(*) filter (where st.pub_count > 0)::int as pub_n,
           count(*) filter (where st.pub_count = 0 and st.irb_open)::int as irb_n,
           coalesce(sum(st.met), 0)::int as met,
           coalesce(sum(st.met + st.not_met), 0)::int as applicable
      from st cross join cfg c
  )
  select case when auth.uid() is null then null else jsonb_build_object(
    'ay', p_ay,
    'total', a.total,
    'avg', jsonb_build_object('mm', a.avg_mm, 'teach', a.avg_teach, 'quiz', a.avg_quiz,
             'comm', case when a.total > 0 then _kpi_round(a.comm_n::double precision / a.total * 100) else 0 end),
    'ach', jsonb_build_object('publication', a.a_publication, 'qi', a.a_qi, 'oral', a.a_oral,
             'poster', a.a_poster, 'awards', a.a_awards, 'volunteering', a.a_volunteering),
    'pk', jsonb_build_object('mmN', a.mm_n, 'mmDen', a.mm_den, 'qzN', a.qz_n, 'qzDen', a.qz_den,
             'pubN', a.pub_n, 'irbN', a.irb_n, 'commN', a.comm_n),
    'std', jsonb_build_object('met', a.met, 'applicable', a.applicable),
    'podium', coalesce((select jsonb_agg(jsonb_build_object('id', p.resident_id, 'met', p.met, 'applicable', p.met + p.not_met)
                                         order by p.met desc, p.not_met, lower(p.name), p.name)
                          from (select * from st where st.met + st.not_met > 0
                                 order by st.met desc, st.not_met, lower(st.name), st.name limit 5) p), '[]'::jsonb),
    'perf', jsonb_build_object(
      'quiz',  coalesce((select jsonb_agg(p.resident_id order by p.quiz_avg desc, lower(p.name), p.name)
                           from (select * from st where st.quiz_n > 0
                                  order by st.quiz_avg desc, lower(st.name), st.name limit 3) p), '[]'::jsonb),
      'mm',    coalesce((select jsonb_agg(p.resident_id order by p.mm_pct desc, lower(p.name), p.name)
                           from (select * from st where st.mm_pct is not null
                                  order by st.mm_pct desc, lower(st.name), st.name limit 3) p), '[]'::jsonb),
      'teach', coalesce((select jsonb_agg(p.resident_id order by p.t_pct desc, lower(p.name), p.name)
                           from (select * from st where st.t_pct is not null
                                  order by st.t_pct desc, lower(st.name), st.name limit 3) p), '[]'::jsonb),
      'pres',  coalesce((select jsonb_agg(p.resident_id order by p.pres_count desc, lower(p.name), p.name)
                           from (select * from st where st.pres_count > 0
                                  order by st.pres_count desc, lower(st.name), st.name limit 3) p), '[]'::jsonb),
      'pubs',  coalesce((select jsonb_agg(p.resident_id order by p.pub_count desc, lower(p.name), p.name)
                           from (select * from st where st.pub_count > 0
                                  order by st.pub_count desc, lower(st.name), st.name limit 3) p), '[]'::jsonb)),
    'pub_records', coalesce((select jsonb_agg(jsonb_build_object('rid', p.resident_id, 'title', p.title,
                                'journal', p.journal, 'published_at', p.published_at, 'started_year', p.started_year)
                                order by p.published_at desc nulls last, p.id)
                               from research_projects p
                              where p.status = 'published' and p.resident_id in (select st.resident_id from st)), '[]'::jsonb),
    'pub_props', coalesce((select jsonb_agg(jsonb_build_object('rid', k.resident_id, 'd', _kpi_note(k.note))
                                order by k.proposed_at desc nulls last)
                             from kpi_proposals k
                            where k.status = 'approved' and k.field_key = 'publication'
                              and _kpi_pub_stage(k.note) = 'published'
                              and k.academic_year::text = p_ay::text), '[]'::jsonb)
  ) end
  from agg a;
$$;

-- ─── 3. Best Resident: the KPI part of the score, per candidate, for one quarter ───────────────
-- { "<resident id>": score 0-100 }. Quiz, morning meeting and Academic Day of the quarter's
-- blocks, each weighted as Control Centre > Scoring says; a part the quarter never offered
-- (no quiz was set, say) is left out for everyone. A resident with nothing on record is simply
-- absent, which the portal reads as 0, as it does today.
-- Handed out on the same terms as the vote counts: to PD and Deputy always, to everyone else
-- only while the standings are public (br_public).
create or replace function public.best_resident_kpi(p_ay int, p_q int)
returns jsonb
language sql stable security definer set search_path = public
as $$
  with cfg as (select * from _kpi_cfg()),
  bl as (select unnest(case p_q when 1 then array[1, 2, 3] when 2 then array[4, 5, 6]
                                when 3 then array[7, 8, 9] when 4 then array[10, 11, 12, 13]
                                else array[]::int[] end) as b),
  mm as (
    select x.resident_id, count(*)::int as total,
           sum(case when x.status in ('P', 'E') then 1.0 when x.status = 'L' then 0.5 else 0 end)::double precision as score
      from (select distinct on (s.block_number, s.session_date, a.resident_id) a.resident_id, a.status
              from mm_attendance a join mm_sessions s on s.id = a.session_id
             where s.academic_year::text = p_ay::text and s.block_number in (select b from bl)
             order by s.block_number, s.session_date, a.resident_id, a.id desc) x
     where x.status is not null and x.status <> '' and x.status <> 'O'
     group by x.resident_id
  ),
  te as (
    select x.resident_id, count(*)::int as total,
           sum(case when x.status in ('P', 'E') then 1.0 when x.status = 'L' then 0.5 else 0 end)::double precision as score
      from (select distinct on (s.block_number, s.session_date, a.resident_id) a.resident_id, a.status
              from teaching_attendance a join teaching_sessions s on s.id = a.session_id
             where s.academic_year::text = p_ay::text and s.block_number in (select b from bl)
             order by s.block_number, s.session_date, a.resident_id, a.id desc) x
     where x.status is not null and x.status <> '' and x.status <> 'O'
     group by x.resident_id
  ),
  qz as (
    select s.resident_id,
           _kpi_round(sum(_kpi_round(coalesce(s.score::double precision / nullif(q.max_score, 0)::double precision * 100, 0)))::double precision / count(*)) as avg
      from quiz_scores s join quizzes q on q.id = s.quiz_id
     where q.academic_year::text = p_ay::text and q.published and s.score is not null
       and q.block_number in (select b from bl)
     group by s.resident_id
  ),
  held as (
    select exists (select 1 from quizzes q where q.academic_year::text = p_ay::text and q.published
                                             and q.block_number in (select b from bl)) as hq,
           exists (select 1 from mm) as hm,
           exists (select 1 from te) as ht
  ),
  ids as (select resident_id from mm union select resident_id from te union select resident_id from qz),
  sc as (
    select i.resident_id,
           (case when h.hq then c.br_quiz else 0 end + case when h.hm then c.br_mm else 0 end
              + case when h.ht then c.br_teach else 0 end) as w,
           (case when h.hq then coalesce(qz.avg, 0)::double precision * c.br_quiz / 100 else 0 end
              + case when h.hm then coalesce(case when mm.total > 0 then _kpi_round(mm.score / mm.total * 100) end, 0)::double precision * c.br_mm / 100 else 0 end
              + case when h.ht then coalesce(case when te.total > 0 then _kpi_round(te.score / te.total * 100) end, 0)::double precision * c.br_teach / 100 else 0 end) as raw
      from ids i
      cross join held h cross join cfg c
      left join mm on mm.resident_id = i.resident_id
      left join te on te.resident_id = i.resident_id
      left join qz on qz.resident_id = i.resident_id
  )
  select case
    when auth.uid() is null then null
    when not (br_is_lead() or kpi_sees_all() or br_public(p_ay, p_q)) then null
    else coalesce((select jsonb_object_agg(sc.resident_id::text,
                            case when sc.w > 0 then _kpi_round(sc.raw / sc.w * 100) else 0 end) from sc), '{}'::jsonb)
  end;
$$;

-- ─── 4. The quiz list: average, number marked, and the top places, per quiz ─────────────────────
-- { "<quiz id>": { "avg": 71, "marked": 30, "places": [[1, id], [1, id], [2, id], ...] } }
-- Places are by mark, ties share a place (two residents on 1st are followed by 2nd), and the first
-- five places are returned so the portal can still show three after leaving out anyone who is not
-- on the roster it is showing. No individual mark leaves the function.
-- Published quizzes, plus a consultant's own assigned drafts (they already open those).
-- p_active_only: true for the live year (the live roster), false for a closed year.
create or replace function public.quiz_board(p_ay int, p_active_only boolean)
returns jsonb
language sql stable security definer set search_path = public
as $$
  with qs as (
    select q.id, q.max_score from quizzes q
     where q.academic_year::text = p_ay::text
       and (q.published or kpi_sees_all()
            or (app_role() = 'consultant' and q.assigned_mentor_id = app_consultant_id()))
  ),
  sc as (
    select s.quiz_id, s.resident_id, s.score,
           _kpi_round(coalesce(s.score::double precision / nullif(q.max_score, 0)::double precision * 100, 0)) as pct
      from quiz_scores s join qs q on q.id = s.quiz_id
      join residents r on r.id = s.resident_id
     where s.score is not null
       and (not p_active_only
            or (r.active and not coalesce(r.outside_rotator, false)
                and (r.year_started is null or now() >= make_timestamptz(r.year_started, 10, 1, 0, 0, 0, 'Asia/Riyadh'))))
  ),
  rk as (select sc.*, dense_rank() over (partition by sc.quiz_id order by sc.score desc) as place from sc),
  per as (
    select rk.quiz_id,
           _kpi_round(sum(rk.pct)::double precision / count(*)) as avg,
           count(*)::int as marked,
           coalesce(jsonb_agg(jsonb_build_array(rk.place, rk.resident_id) order by rk.place, rk.resident_id)
                      filter (where rk.place <= 5), '[]'::jsonb) as places
      from rk group by rk.quiz_id
  )
  select case when auth.uid() is null then null
              else coalesce((select jsonb_object_agg(per.quiz_id::text,
                               jsonb_build_object('avg', per.avg, 'marked', per.marked, 'places', per.places)) from per),
                            '{}'::jsonb) end;
$$;

-- ─── 5. The years in which any awareness campaign is on record ──────────────────────────────────
-- A resident's own Health Advocate line reads "no campaign has been run this year" until the
-- first one exists anywhere in the programme. That is a yes/no about everyone's rows, so it
-- comes from here once those rows are closed.
create or replace function public.kpi_campaign_years()
returns jsonb
language sql stable security definer set search_path = public
as $$
  select case when auth.uid() is null then null
              else coalesce((select jsonb_agg(distinct a.academic_year::int) from advocacy_activities a
                              where a.kind = 'awareness_campaign'), '[]'::jsonb) end;
$$;

-- ─── 6. Who may call what ───────────────────────────────────────────────────────────────────────
-- Supabase grants every new function to the signed-out role as well, so each one is taken away
-- from everybody first and then handed to signed-in accounts only where intended.
revoke all on function public._kpi_round(double precision)   from public, anon, authenticated;
revoke all on function public._kpi_num(jsonb, int)           from public, anon, authenticated;
revoke all on function public._kpi_note(text)                from public, anon, authenticated;
revoke all on function public._kpi_note_json(text)           from public, anon, authenticated;
revoke all on function public._kpi_pub_stage(text)           from public, anon, authenticated;
revoke all on function public._kpi_cfg()                     from public, anon, authenticated;
revoke all on function public._kpi_stats(int)                from public, anon, authenticated;
revoke all on function public.kpi_sees_all()                 from public, anon;
revoke all on function public.kpi_stats_check(int)           from public, anon;
revoke all on function public.kpi_report(int)                from public, anon;
revoke all on function public.best_resident_kpi(int, int)    from public, anon;
revoke all on function public.quiz_board(int, boolean)       from public, anon;
revoke all on function public.kpi_campaign_years()           from public, anon;
grant execute on function public.kpi_sees_all()              to authenticated;
grant execute on function public.kpi_stats_check(int)        to authenticated;
grant execute on function public.kpi_report(int)             to authenticated;
grant execute on function public.best_resident_kpi(int, int) to authenticated;
grant execute on function public.quiz_board(int, boolean)    to authenticated;
grant execute on function public.kpi_campaign_years()        to authenticated;

-- ─── 7. Check ───────────────────────────────────────────────────────────────────────────────────
-- One row: how many residents were scored for the live year and the totals behind the report.
-- (The public functions answer nothing here, because the SQL editor is not a signed-in account.)
select count(*)                          as residents_scored,
       sum(met)                          as standards_met,
       sum(met + not_met)                as standards_judged,
       count(*) filter (where quiz_n > 0) as sat_a_quiz,
       count(*) filter (where mm_total > 0) as have_mm_attendance
  from public._kpi_stats(2026);
