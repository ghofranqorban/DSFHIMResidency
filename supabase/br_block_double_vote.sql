-- Best Resident: one vote per person, even for a consultant who has a portal account.
--
-- A consultant (or the PD, deputy, DIO, CEO) with a portal account could vote inside the portal
-- AND on the consultants' Google Form. The form knows only the name that was typed, so the two
-- are tied together by name: "Dr. Fahmi Aldhahri" on the form is the account whose display name,
-- or whose name in the consultants list, is "Fahmi Aldhahri" (case, "Dr." and punctuation ignored).
--
-- This file covers the PORTAL side: a first portal vote is refused when the consultants' form has
-- already delivered a vote under the same name for that quarter. The FORM side (a form vote after
-- a portal vote) is refused by the edge function external-vote, which must be redeployed.
--
-- Not covered, by design: a form name that is spelled differently from the account ("Fahmi",
-- "Fahmi Al Dhahri"). Those are not refused; the Votes cast tab marks them "Possible double vote"
-- for the PD to judge.
--
-- Residents and chiefs are never touched. Changing a vote already cast is never refused.
-- Changes no data. Idempotent. To undo:
--   drop trigger if exists br_votes_block_double on public.best_resident_votes;

-- ── 1. Stop before changing anything if the columns this relies on are not there ─────────────
do $$
begin
  perform p.id, p.role, p.display_name, p.consultant_id from public.profiles p limit 1;
  perform c.id, c.name from public.consultants c limit 1;
  perform e.voter_name, e.source, e.academic_year, e.quarter from public.best_resident_external_votes e limit 1;
  perform v.profile_id, v.academic_year, v.quarter from public.best_resident_votes v limit 1;
end $$;

-- ── 2. A name as it is compared: "Dr.  Fahmi  Al-Dhahri" -> "fahmi al dhahri" ───────────────
create or replace function br_name_key(s text)
returns text
language sql immutable
as $$
  select trim(regexp_replace(regexp_replace(lower(coalesce(s, '')),
           '\mdr\M\.?', ' ', 'g'), '[[:space:][:punct:]]+', ' ', 'g'));
$$;

-- ── 3. The rule ──────────────────────────────────────────────────────────────────────────────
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
     and e.academic_year = new.academic_year and e.quarter = new.quarter
     and br_name_key(e.voter_name) <> ''
     and br_name_key(e.voter_name) in (
           select br_name_key(p.display_name) from profiles p where p.id = new.profile_id
           union all
           -- The consultants-list name counts only where it agrees with the account's own name
           -- (every word of the shorter is in the longer). Some accounts are linked to a list
           -- entry carrying another person's name; that name must not block this account.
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

drop trigger if exists br_votes_block_double on public.best_resident_votes;
create trigger br_votes_block_double
  before insert on public.best_resident_votes
  for each row execute function br_votes_block_double();

-- ── 4. Check what you got ────────────────────────────────────────────────────────────────────
-- Every account the rule applies to, with the name(s) a form vote is compared against.
-- A form vote typed exactly as one of these (any case, with or without "Dr.") is tied to it.
select p.role,
       p.display_name,
       c.name                      as consultants_list_name,
       br_name_key(p.display_name) as compared_as,
       case when br_name_key(c.name) is distinct from br_name_key(p.display_name)
             and (string_to_array(br_name_key(c.name), ' ') @> string_to_array(br_name_key(p.display_name), ' ')
               or string_to_array(br_name_key(p.display_name), ' ') @> string_to_array(br_name_key(c.name), ' '))
            then br_name_key(c.name) end as also_compared_as,
       case when c.name is not null
             and not (string_to_array(br_name_key(c.name), ' ') @> string_to_array(br_name_key(p.display_name), ' ')
                   or string_to_array(br_name_key(p.display_name), ' ') @> string_to_array(br_name_key(c.name), ' '))
            then 'list name is a different person: ignored' end as note
  from public.profiles p
  left join public.consultants c on c.id = p.consultant_id
 where p.role in ('consultant', 'pd', 'deputy_pd', 'dio', 'ceo')
 order by p.role, p.display_name;
