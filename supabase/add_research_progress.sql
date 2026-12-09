-- Research progress updates, research groups and the Resources shelf (Research module).
--
-- What this adds:
--   1. research_studies.group_name          the research group a project belongs to
--   2. research_study_members.senior        the star: experienced in research (display only)
--   3. research_progress                    one row per progress update: stage in hand and its date,
--                                           obstacles, what the group asks of the committee. Rows are
--                                           never edited; a new update is a new row, so the history stays.
--   4. research_resources + a private file bucket   guides and course material every signed-in account can open
--   5. The step list in Research > Settings becomes the committee's 11 stages
--      (only if no project has used the old "Literature review" step).
--
-- Nothing here changes the Scholar KPI rules: IRB approved / submitted / published still count only
-- after a confirmation, exactly as before.
--
-- Needs supabase/add_research_module.sql to have been run first (it has, 15 Nov 2026).
-- Run once in the Supabase SQL Editor. Safe to run again. The last statement only reports.

-- ─── 1. Group and star ───────────────────────────────────────────────────────
alter table research_studies       add column if not exists group_name text;
alter table research_study_members add column if not exists senior boolean not null default false;

-- ─── 2. Progress updates ─────────────────────────────────────────────────────
create table if not exists research_progress (
  id             bigint generated always as identity primary key,
  study_id       bigint not null references research_studies(id) on delete cascade,
  stage_key      text not null,
  stage_due      date,
  has_obstacle   boolean not null default false,
  obstacle_types text[]  not null default '{}',
  obstacle_note  text,
  needs_help     boolean not null default false,
  need_types     text[]  not null default '{}',
  urgency        text check (urgency in ('low','medium','high')),
  created_by     uuid,
  created_name   text,
  created_at     timestamptz not null default now()
);
create index if not exists research_progress_study_idx on research_progress (study_id, id);

alter table research_progress enable row level security;

-- Read: whoever may see the project (team, supervisor, mentor, committee leads, PD, Deputy, chiefs).
drop policy if exists research_progress_select on research_progress;
create policy research_progress_select on research_progress for select to authenticated
  using (research_can_see(study_id));

-- Write: any member of the project's team, and whoever runs the projects (PD ruling, 9 Dec 2026).
drop policy if exists research_progress_insert on research_progress;
create policy research_progress_insert on research_progress for insert to authenticated
  with check (is_research_manager() or research_is_member(study_id));

-- No update policy: an update is never rewritten. A committee lead can remove one filed by mistake.
drop policy if exists research_progress_delete on research_progress;
create policy research_progress_delete on research_progress for delete to authenticated
  using (is_research_manager());

-- Stamp who wrote it and when; the page cannot choose these.
create or replace function research_progress_stamp() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null then new.created_by := auth.uid(); new.created_at := now(); end if;
  if not new.has_obstacle then new.obstacle_types := '{}'; new.obstacle_note := null; end if;
  if not new.needs_help   then new.need_types := '{}';     new.urgency := null;       end if;
  return new;
end $$;

drop trigger if exists research_progress_stamp_trg on research_progress;
create trigger research_progress_stamp_trg before insert on research_progress
  for each row execute function research_progress_stamp();

-- A new update counts as activity on the project, and a request reaches the committee leads.
-- A failure here must never block the update itself.
create or replace function research_progress_after() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_name text;
begin
  begin
    update research_studies set updated_at = now() where id = new.study_id;
    if new.needs_help then
      select coalesce(nullif(group_name, ''), title) into v_name from research_studies where id = new.study_id;
      insert into notifications (profile_id, type, message, link_mod, read)
      select p.id, 'info',
             'Research: ' || coalesce(v_name, 'a group') || ' asks the committee for ' || array_to_string(new.need_types, ', ')
               || coalesce(' (' || new.urgency || ' urgency)', '') || '.', 'research', false
        from profiles p
       where p.id is distinct from auth.uid()
         and (exists (select 1 from committee_memberships m join committees c on c.id = m.committee_id
                       where c.slug = 'research' and m.academic_year = research_current_ay()
                         and m.role in ('leader','co_leader') and m.resident_id = p.resident_id)
           or exists (select 1 from committee_faculty f join committees c on c.id = f.committee_id
                       where c.slug = 'research' and f.academic_year = research_current_ay()
                         and f.consultant_id = p.consultant_id));
    end if;
  exception when others then null;
  end;
  return null;
end $$;

drop trigger if exists research_progress_after_trg on research_progress;
create trigger research_progress_after_trg after insert on research_progress
  for each row execute function research_progress_after();

-- ─── 3. Resources shelf ──────────────────────────────────────────────────────
create table if not exists research_resources (
  id         bigint generated always as identity primary key,
  title      text not null,
  note       text,
  file_path  text,          -- object name in the research-resources bucket, or
  link_url   text,          -- a link elsewhere
  sort_order int not null default 0,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  check (file_path is not null or link_url is not null)
);

alter table research_resources enable row level security;

drop policy if exists research_resources_select on research_resources;
create policy research_resources_select on research_resources for select to authenticated using (true);

drop policy if exists research_resources_write on research_resources;
create policy research_resources_write on research_resources for all to authenticated
  using (is_research_manager()) with check (is_research_manager());

-- Private bucket, 25 MB per file. Every signed-in account opens a file; the committee leads,
-- the PD and the Deputy add and remove them.
insert into storage.buckets (id, name, public, file_size_limit)
values ('research-resources', 'research-resources', false, 26214400)
on conflict (id) do update set public = false, file_size_limit = 26214400;

drop policy if exists "research_resources_storage_select" on storage.objects;
drop policy if exists "research_resources_storage_insert" on storage.objects;
drop policy if exists "research_resources_storage_delete" on storage.objects;

create policy "research_resources_storage_select" on storage.objects
  for select to authenticated using (bucket_id = 'research-resources');

create policy "research_resources_storage_insert" on storage.objects
  for insert to authenticated with check (bucket_id = 'research-resources' and is_research_manager());

create policy "research_resources_storage_delete" on storage.objects
  for delete to authenticated using (bucket_id = 'research-resources' and is_research_manager());

-- ─── 4. The committee's 11 stages ────────────────────────────────────────────
-- Replaces the step list saved in Research > Settings, keeping the confirmers and the form link.
-- Skipped if any project has already recorded the old "Literature review" step, or if the list
-- already has the new stages; change it by hand in Settings in that case.
update portal_settings
   set value = jsonb_set(value, '{steps}', '[
         {"k":"topic","l":"Topic selection"},{"k":"proposal","l":"Proposal writing"},
         {"k":"prop_ok","l":"Proposal approved by committee"},{"k":"irb_sub","l":"IRB submitted"},
         {"k":"irb","l":"IRB approved"},{"k":"data","l":"Data collection"},{"k":"stats","l":"Data analysis"},
         {"k":"draft","l":"Manuscript writing"},{"k":"sub","l":"Submitted to a journal"},
         {"k":"done","l":"Completed"},{"k":"pub","l":"Published"}]'::jsonb),
       updated_at = now()
 where key = 'research'
   and not (value -> 'steps') @> '[{"k":"topic"}]'::jsonb
   and not exists (select 1 from research_study_steps where step_key = 'lit');

-- ─── 5. Report ───────────────────────────────────────────────────────────────
select (select count(*) from research_studies)                                   as projects,
       (select count(*) from research_progress)                                  as progress_updates,
       (select count(*) from research_resources)                                 as resources,
       (select jsonb_array_length(value -> 'steps') from portal_settings where key = 'research') as steps_in_settings,
       (select string_agg(s ->> 'l', ' > ') from portal_settings, jsonb_array_elements(value -> 'steps') s where key = 'research') as step_names;
