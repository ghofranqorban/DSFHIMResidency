-- DSFH IM Residency Portal: 7. Early release of chosen rotations (PD, 21 Dec 2026).
-- Run in: Supabase > SQL Editor > New query. Safe to run twice. All or nothing.
--
-- The builder publishes a whole block at a time. This adds a separate place where the Program
-- Director can release chosen rotations (leave, electives, clinics, or any other she ticks) for
-- the blocks that are still draft. It is kept APART from the live rota (rotations) on purpose:
-- on-call, the SCFHS statistics and the attendance export read the live rota and must keep
-- seeing only fully published blocks.
begin;

create table if not exists public.rota_early_release (
  id            bigint generated always as identity primary key,
  academic_year int    not null,
  resident_id   bigint not null references public.residents (id) on delete cascade,
  block_number  int    not null check (block_number between 1 and 13),
  segment       int    not null default 1,
  week_start    int    not null default 1,
  weeks         int    not null default 4,
  rotation_name text   not null,
  released_by   uuid,
  released_at   timestamptz not null default now(),
  unique (academic_year, resident_id, block_number, segment)
);
create table if not exists public.rota_early_release_status (
  academic_year int primary key,
  rotations     text[] not null default '{}',
  released_by   uuid,
  released_at   timestamptz not null default now()
);
alter table public.rota_early_release        enable row level security;
alter table public.rota_early_release_status enable row level security;

-- Read: any signed-in account, as for the live rota. Write: nobody directly; only the function below.
revoke all on public.rota_early_release, public.rota_early_release_status from public, anon, authenticated;
grant select on public.rota_early_release, public.rota_early_release_status to authenticated;
grant all    on public.rota_early_release, public.rota_early_release_status to service_role;
drop policy if exists rota_early_read        on public.rota_early_release;
drop policy if exists rota_early_status_read on public.rota_early_release_status;
create policy rota_early_read        on public.rota_early_release        for select to authenticated using (true);
create policy rota_early_status_read on public.rota_early_release_status for select to authenticated using (true);

-- Release (or, with an empty list, withdraw). Copies the chosen rotations from the plan for every
-- block that is NOT published, replacing whatever was released before. Program Director and deputy only.
create or replace function public.rota_release_early(p_ay int, p_rotations text[])
returns int language plpgsql security definer set search_path = public as $$
declare n int; m int;
begin
  if not coalesce(public.can_approve_rota(), false) then
    raise exception 'Only the Program Director or the deputy can release rotations early';
  end if;
  delete from rota_early_release where academic_year = p_ay;
  if coalesce(array_length(p_rotations, 1), 0) = 0 then
    delete from rota_early_release_status where academic_year = p_ay;
    return 0;
  end if;
  insert into rota_early_release (academic_year, resident_id, block_number, segment, week_start, weeks, rotation_name, released_by)
  select p.academic_year, p.resident_id, p.block_number, p.segment,
         coalesce(nullif(p.week_start, 0), 1), coalesce(nullif(p.weeks, 0), 4), p.rotation_name, auth.uid()
    from rota_plan p
   where p.academic_year = p_ay and p.rotation_name = any (p_rotations)
     and not exists (select 1 from rota_plan_block_status s
                      where s.academic_year = p_ay and s.block_number = p.block_number and s.state = 'published');
  get diagnostics n = row_count;
  -- Older rows carry a half-block leave as leave_weeks on another rotation's row.
  if 'Annual Leave' = any (p_rotations) then
    insert into rota_early_release (academic_year, resident_id, block_number, segment, week_start, weeks, rotation_name, released_by)
    select p.academic_year, p.resident_id, p.block_number, p.segment + 50,
           case when p.leave_position = 'end' then greatest(1, 5 - p.leave_weeks) else 1 end, p.leave_weeks, 'Annual Leave', auth.uid()
      from rota_plan p
     where p.academic_year = p_ay and coalesce(p.leave_weeks, 0) > 0
       and not exists (select 1 from rota_plan_block_status s
                        where s.academic_year = p_ay and s.block_number = p.block_number and s.state = 'published');
    get diagnostics m = row_count; n := n + m;
  end if;
  insert into rota_early_release_status (academic_year, rotations, released_by, released_at)
  values (p_ay, p_rotations, auth.uid(), now())
  on conflict (academic_year) do update set rotations = excluded.rotations, released_by = excluded.released_by, released_at = excluded.released_at;
  return n;
end $$;
revoke execute on function public.rota_release_early(int, text[]) from public, anon;
grant  execute on function public.rota_release_early(int, text[]) to authenticated, service_role;

commit;

-- Closing check: expect two rows, both with rls = true and can_read_without_sign_in = false.
select c.relname as table_name, c.relrowsecurity as rls,
       has_table_privilege('anon', c.oid, 'select') as can_read_without_sign_in
  from pg_class c where c.oid in ('public.rota_early_release'::regclass, 'public.rota_early_release_status'::regclass)
 order by 1;
