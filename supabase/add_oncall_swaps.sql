-- ============================================================================
-- On-call swaps and covers: request, colleague's answer, approval, record.
--
-- A resident asks a colleague of the same seniority group (R1/R2 together,
-- R3/R4 together) either to SWAP (each takes the other's on-call) or to COVER
-- (the colleague takes the on-call, nothing in return). The colleague accepts
-- or declines. An accepted request then waits for whoever may edit the on-call
-- schedule (PD, deputy, chief, the on-call privilege) to approve it. Only the
-- approval changes oncall_schedule. Those same accounts can also record a swap
-- directly, with no request, for one agreed by phone or already done.
--
-- Nobody writes to this table from the portal. Every change goes through the
-- functions below, which check who is calling and that the schedule still says
-- what the request says. That is also what lets a resident's request end in a
-- change to oncall_schedule, a table residents cannot write to.
--
-- Who reads a row: the two residents in it, and whoever may edit the on-call
-- schedule. Other residents do not see their colleagues' requests.
--
-- Run in the Supabase SQL Editor. Safe to re-run. It changes no existing table
-- and no existing row.
-- ============================================================================

do $$
begin
  if to_regprocedure('public.oncall_can_edit()') is null then
    raise exception 'oncall_can_edit() does not exist (add_oncall_prefs.sql). Nothing has been changed. Send this message back.';
  end if;
  if to_regprocedure('public.app_resident_id()') is null then
    raise exception 'app_resident_id() does not exist. Nothing has been changed. Send this message back.';
  end if;
  if to_regprocedure('public.app_role()') is null then
    raise exception 'app_role() does not exist. Nothing has been changed. Send this message back.';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema='public' and table_name='oncall_schedule' and column_name='published') then
    raise exception 'oncall_schedule.published does not exist (add_oncall_draft_publish.sql). Nothing has been changed. Send this message back.';
  end if;
end $$;

-- ── 1. The table ────────────────────────────────────────────────────────────
create table if not exists oncall_swaps (
  id                  bigint generated always as identity primary key,
  academic_year       int    not null,
  kind                text   not null check (kind in ('swap','cover')),
  -- the resident giving up an on-call, and the shift given up
  requester_id        bigint not null references residents(id),
  from_date           date   not null,
  from_slot           text   not null,
  -- the colleague taking it; for a swap, the shift they give in return
  partner_id          bigint not null references residents(id),
  to_date             date,
  to_slot             text,
  reason              text,
  -- pending   = waiting for the colleague
  -- accepted  = colleague said yes, waiting for approval
  -- approved  = applied to the schedule
  -- declined  = colleague said no;  rejected = approver said no
  -- cancelled = withdrawn by the requester
  status              text   not null default 'pending'
                      check (status in ('pending','accepted','approved','declined','rejected','cancelled')),
  direct              boolean not null default false,   -- recorded by staff, no request
  created_by          uuid,
  created_by_role     text,
  created_at          timestamptz not null default now(),
  answered_at         timestamptz,
  decided_by          uuid,
  decided_by_role     text,
  decided_by_resident bigint,
  decided_at          timestamptz,
  decision_note       text,
  constraint oncall_swaps_two_people check (requester_id <> partner_id),
  constraint oncall_swaps_return_shift check ((kind = 'swap') = (to_date is not null and to_slot is not null))
);

create index if not exists oncall_swaps_year_idx      on oncall_swaps (academic_year, status);
create index if not exists oncall_swaps_requester_idx on oncall_swaps (requester_id);
create index if not exists oncall_swaps_partner_idx   on oncall_swaps (partner_id);

alter table oncall_swaps enable row level security;

drop policy if exists oncall_swaps_read on oncall_swaps;
create policy oncall_swaps_read on oncall_swaps
  for select to authenticated
  using ( requester_id = app_resident_id() or partner_id = app_resident_id() or oncall_can_edit() );
-- No insert, update or delete policy on purpose: the functions below are the only way in.

-- ── 2. Small helpers ────────────────────────────────────────────────────────
-- Today's date at the hospital, not on the database server (which runs on UTC).
create or replace function oncall_swap_today() returns date
language sql stable as $$
  select (now() at time zone 'Asia/Riyadh')::date;
$$;

-- R3 and R4 are seniors and swap among themselves; everyone else is a junior.
create or replace function oncall_swap_group(p_resident bigint) returns text
language sql stable security definer set search_path = public as $$
  select case when upper(coalesce(level,'')) in ('R3','R4') then 'senior' else 'junior' end
    from residents where id = p_resident;
$$;

-- Every rule a swap or cover must pass, in one place, so the request, the
-- approval and a direct record cannot drift apart. Raises with a sentence the
-- portal shows as it is. Returns the academic year of the shift given up.
create or replace function oncall_swap_check(
  p_kind text, p_requester bigint, p_from_date date, p_from_slot text,
  p_partner bigint, p_to_date date, p_to_slot text,
  p_need_published boolean, p_any_level boolean, p_skip_id bigint
) returns int
language plpgsql stable security definer set search_path = public as $$
declare
  f oncall_schedule%rowtype;
  t oncall_schedule%rowtype;
begin
  if p_kind not in ('swap','cover') then
    raise exception 'Choose swap or cover.';
  end if;
  if p_requester is null or p_partner is null or p_requester = p_partner then
    raise exception 'A swap needs two different residents.';
  end if;
  if not exists (select 1 from residents where id = p_partner) then
    raise exception 'That colleague is not in the residents list.';
  end if;

  select * into f from oncall_schedule where schedule_date = p_from_date and slot_key = p_from_slot;
  if not found or f.resident_id is distinct from p_requester then
    raise exception 'The schedule has changed: that on-call on % is no longer assigned to the resident giving it up.', to_char(p_from_date,'DD/MM/YYYY');
  end if;
  if p_need_published and not f.published then
    raise exception 'That block is not published yet.';
  end if;
  if coalesce(f.is_extra,false) then
    raise exception 'An extra (penalty) on-call cannot be swapped or covered.';
  end if;

  if not p_any_level and oncall_swap_group(p_requester) is distinct from oncall_swap_group(p_partner) then
    raise exception 'Seniors (R3, R4) swap with seniors and juniors (R1, R2) with juniors.';
  end if;

  -- the colleague must be free on the day they take
  if exists (select 1 from oncall_schedule
              where schedule_date = p_from_date and resident_id = p_partner
                and not (p_kind = 'swap' and schedule_date = p_to_date and slot_key = p_to_slot)) then
    raise exception 'The colleague is already on call on %.', to_char(p_from_date,'DD/MM/YYYY');
  end if;

  if p_kind = 'swap' then
    select * into t from oncall_schedule where schedule_date = p_to_date and slot_key = p_to_slot;
    if not found or t.resident_id is distinct from p_partner then
      raise exception 'The schedule has changed: the on-call on % is no longer assigned to the colleague.', to_char(p_to_date,'DD/MM/YYYY');
    end if;
    if p_need_published and not t.published then
      raise exception 'The colleague''s block is not published yet.';
    end if;
    if coalesce(t.is_extra,false) then
      raise exception 'An extra (penalty) on-call cannot be swapped or covered.';
    end if;
    if t.academic_year is distinct from f.academic_year then
      raise exception 'Both on-calls must be in the same academic year.';
    end if;
    if exists (select 1 from oncall_schedule
                where schedule_date = p_to_date and resident_id = p_requester
                  and not (schedule_date = p_from_date and slot_key = p_from_slot)) then
      raise exception 'The resident asking is already on call on %.', to_char(p_to_date,'DD/MM/YYYY');
    end if;
  end if;

  -- one open request per shift
  if exists (select 1 from oncall_swaps s
              where s.status in ('pending','accepted')
                and (p_skip_id is null or s.id <> p_skip_id)
                and ( (s.from_date = p_from_date and s.from_slot = p_from_slot)
                   or (s.to_date   = p_from_date and s.to_slot   = p_from_slot)
                   or (p_kind = 'swap' and s.from_date = p_to_date and s.from_slot = p_to_slot)
                   or (p_kind = 'swap' and s.to_date   = p_to_date and s.to_slot   = p_to_slot) )) then
    raise exception 'One of these on-calls already has a request waiting. Cancel or settle that one first.';
  end if;

  return f.academic_year;
end $$;

-- Puts an approved swap or cover onto the schedule. Each update names the
-- resident it expects to find, so a schedule edited in between is refused
-- rather than overwritten.
create or replace function oncall_swap_apply(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
declare s oncall_swaps%rowtype;
begin
  select * into s from oncall_swaps where id = p_id;
  update oncall_schedule set resident_id = s.partner_id
   where schedule_date = s.from_date and slot_key = s.from_slot and resident_id = s.requester_id;
  if not found then
    raise exception 'The schedule has changed since this was requested. Nothing was changed.';
  end if;
  if s.kind = 'swap' then
    update oncall_schedule set resident_id = s.requester_id
     where schedule_date = s.to_date and slot_key = s.to_slot and resident_id = s.partner_id;
    if not found then
      raise exception 'The schedule has changed since this was requested. Nothing was changed.';
    end if;
  end if;
end $$;

-- ── 3. What the portal calls ────────────────────────────────────────────────
-- A resident asks, for one of their own published on-calls from tomorrow on.
create or replace function oncall_swap_request(
  p_kind text, p_from_date date, p_from_slot text,
  p_partner bigint, p_to_date date default null, p_to_slot text default null, p_reason text default null
) returns bigint
language plpgsql security definer set search_path = public as $$
declare me bigint := app_resident_id(); yr int; new_id bigint;
begin
  if me is null then
    raise exception 'Only a resident can ask for a swap. Staff record one from the Swaps tab.';
  end if;
  if p_from_date <= oncall_swap_today() or (p_kind = 'swap' and p_to_date <= oncall_swap_today()) then
    raise exception 'A request is for on-calls from tomorrow on. For today, call the chief resident.';
  end if;
  if p_kind = 'cover' then p_to_date := null; p_to_slot := null; end if;
  yr := oncall_swap_check(p_kind, me, p_from_date, p_from_slot, p_partner, p_to_date, p_to_slot, true, false, null);
  insert into oncall_swaps (academic_year, kind, requester_id, from_date, from_slot, partner_id, to_date, to_slot,
                            reason, status, created_by, created_by_role)
  values (yr, p_kind, me, p_from_date, p_from_slot, p_partner, p_to_date, p_to_slot,
          nullif(btrim(coalesce(p_reason,'')),''), 'pending', auth.uid(), app_role())
  returning id into new_id;
  return new_id;
end $$;

-- The colleague answers.
create or replace function oncall_swap_answer(p_id bigint, p_accept boolean) returns void
language plpgsql security definer set search_path = public as $$
declare s oncall_swaps%rowtype;
begin
  select * into s from oncall_swaps where id = p_id for update;
  if not found then raise exception 'That request no longer exists.'; end if;
  if s.partner_id is distinct from app_resident_id() then
    raise exception 'Only the colleague who was asked can answer this request.';
  end if;
  if s.status <> 'pending' then raise exception 'This request has already been answered or withdrawn.'; end if;
  if s.from_date < oncall_swap_today() or (s.to_date is not null and s.to_date < oncall_swap_today()) then
    raise exception 'This request has expired: the on-call date has passed.';
  end if;
  if p_accept then
    perform oncall_swap_check(s.kind, s.requester_id, s.from_date, s.from_slot, s.partner_id, s.to_date, s.to_slot, true, false, s.id);
  end if;
  update oncall_swaps set status = case when p_accept then 'accepted' else 'declined' end, answered_at = now()
   where id = p_id;
end $$;

-- The requester withdraws, any time before approval. An on-call editor may too.
create or replace function oncall_swap_cancel(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
declare s oncall_swaps%rowtype;
begin
  select * into s from oncall_swaps where id = p_id for update;
  if not found then raise exception 'That request no longer exists.'; end if;
  if s.requester_id is distinct from app_resident_id() and not oncall_can_edit() then
    raise exception 'Only the resident who asked can withdraw this request.';
  end if;
  if s.status not in ('pending','accepted') then raise exception 'This request is already settled.'; end if;
  update oncall_swaps set status = 'cancelled', decided_by = auth.uid(), decided_by_role = app_role(),
         decided_by_resident = app_resident_id(), decided_at = now()
   where id = p_id;
end $$;

-- Approval (or refusal) by whoever may edit the on-call schedule. Approval is
-- the one step that changes oncall_schedule.
create or replace function oncall_swap_decide(p_id bigint, p_approve boolean, p_note text default null) returns void
language plpgsql security definer set search_path = public as $$
declare s oncall_swaps%rowtype;
begin
  if not oncall_can_edit() then
    raise exception 'Approval is for the programme director, deputy, chief resident or the on-call committee.';
  end if;
  select * into s from oncall_swaps where id = p_id for update;
  if not found then raise exception 'That request no longer exists.'; end if;
  if s.status <> 'accepted' then
    raise exception 'Only a request the colleague has accepted can be approved or refused.';
  end if;
  if p_approve then
    if s.from_date < oncall_swap_today() or (s.to_date is not null and s.to_date < oncall_swap_today()) then
      raise exception 'This request has expired: the on-call date has passed. Record it from "Record a swap" if it did happen.';
    end if;
    perform oncall_swap_check(s.kind, s.requester_id, s.from_date, s.from_slot, s.partner_id, s.to_date, s.to_slot, false, false, s.id);
    perform oncall_swap_apply(p_id);
  end if;
  update oncall_swaps set status = case when p_approve then 'approved' else 'rejected' end,
         decided_by = auth.uid(), decided_by_role = app_role(), decided_by_resident = app_resident_id(),
         decided_at = now(), decision_note = nullif(btrim(coalesce(p_note,'')),'')
   where id = p_id;
end $$;

-- Staff record a swap or cover directly: agreed by phone, or already done.
-- Any date, published or not; p_any_level lets a senior cover a junior shift
-- (or the reverse) when the scheduler decides so.
create or replace function oncall_swap_record(
  p_kind text, p_requester bigint, p_from_date date, p_from_slot text,
  p_partner bigint, p_to_date date default null, p_to_slot text default null,
  p_reason text default null, p_any_level boolean default false
) returns bigint
language plpgsql security definer set search_path = public as $$
declare yr int; new_id bigint;
begin
  if not oncall_can_edit() then
    raise exception 'Recording a swap is for the programme director, deputy, chief resident or the on-call committee.';
  end if;
  if p_kind = 'cover' then p_to_date := null; p_to_slot := null; end if;
  yr := oncall_swap_check(p_kind, p_requester, p_from_date, p_from_slot, p_partner, p_to_date, p_to_slot, false, p_any_level, null);
  insert into oncall_swaps (academic_year, kind, requester_id, from_date, from_slot, partner_id, to_date, to_slot,
                            reason, status, direct, created_by, created_by_role, answered_at,
                            decided_by, decided_by_role, decided_by_resident, decided_at)
  values (yr, p_kind, p_requester, p_from_date, p_from_slot, p_partner, p_to_date, p_to_slot,
          nullif(btrim(coalesce(p_reason,'')),''), 'approved', true, auth.uid(), app_role(), now(),
          auth.uid(), app_role(), app_resident_id(), now())
  returning id into new_id;
  perform oncall_swap_apply(new_id);
  return new_id;
end $$;

-- Signed-in accounts only; the two internal steps are not callable from outside.
revoke all on function oncall_swap_check(text,bigint,date,text,bigint,date,text,boolean,boolean,bigint) from public, anon, authenticated;
revoke all on function oncall_swap_apply(bigint) from public, anon, authenticated;
revoke all on function oncall_swap_request(text,date,text,bigint,date,text,text) from public, anon;
revoke all on function oncall_swap_answer(bigint,boolean) from public, anon;
revoke all on function oncall_swap_cancel(bigint) from public, anon;
revoke all on function oncall_swap_decide(bigint,boolean,text) from public, anon;
revoke all on function oncall_swap_record(text,bigint,date,text,bigint,date,text,text,boolean) from public, anon;
grant execute on function oncall_swap_request(text,date,text,bigint,date,text,text) to authenticated;
grant execute on function oncall_swap_answer(bigint,boolean) to authenticated;
grant execute on function oncall_swap_cancel(bigint) to authenticated;
grant execute on function oncall_swap_decide(bigint,boolean,text) to authenticated;
grant execute on function oncall_swap_record(text,bigint,date,text,bigint,date,text,text,boolean) to authenticated;

-- ── Check ───────────────────────────────────────────────────────────────────
-- Expect one policy (oncall_swaps_read, SELECT) and nine functions.
select 'policy' as what, policyname as name, cmd as detail
  from pg_policies where schemaname = 'public' and tablename = 'oncall_swaps'
union all
select 'function', proname, pg_get_function_identity_arguments(oid)
  from pg_proc where pronamespace = 'public'::regnamespace and proname like 'oncall_swap%'
order by 1, 2;
