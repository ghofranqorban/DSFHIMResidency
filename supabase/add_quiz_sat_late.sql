-- Quiz marks: "sat late" flag (PD, 11 Dec 2026).
-- A resident who took a quiz after the day keeps the mark in full, but the mark must not make
-- them "present" when exam-day attendance is read from the quiz marks (ATA attendance export).
-- Safe to run again.

alter table public.quiz_scores add column if not exists sat_late boolean not null default false;

comment on column public.quiz_scores.sat_late is
  'True when the resident sat the quiz after the day. The mark counts; exam-day attendance is not read from it.';
