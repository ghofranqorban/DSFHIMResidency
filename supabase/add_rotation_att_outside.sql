-- Rotations whose residents are outside rotation (O) for morning meeting attendance unless
-- someone marks them otherwise (PD, 11 Dec 2026). Ticked per rotation in
-- Control Centre > Lists ("Outside for attendance"). Until this runs the portal uses the same
-- four rotations as a built-in set and the tick cannot be saved.
-- Safe to run again: the starting set is only applied when the column is first created.

do $$
begin
  if not exists (select 1 from information_schema.columns
                 where table_schema = 'public' and table_name = 'rotation_catalogue' and column_name = 'att_outside') then
    alter table public.rotation_catalogue add column att_outside boolean not null default false;
    update public.rotation_catalogue set att_outside = true
    where name in ('Cardiology', 'ICU', 'Emergency Medicine', 'Elective');
  end if;
end $$;

-- Check: the four rotations above should show true.
select name, att_outside from public.rotation_catalogue order by sort_order;
