-- ═══════════════════════════════════════════════════════════════════════════
-- On-call swaps: bell notifications
-- Run once in the Supabase SQL editor. Safe to run again.
--
-- What it does: every time a swap or cover request is made, answered,
-- withdrawn, approved, refused or recorded directly, the people concerned get
-- a line under the bell. Nothing else changes: no rule, no schedule, no
-- existing function is touched. To undo it, run the two lines at the bottom.
--
-- Who is told what
--   request made            -> the colleague who is asked
--   colleague accepts       -> the resident who asked, and everyone who can approve
--   colleague declines      -> the resident who asked
--   request withdrawn       -> the colleague (and the requester, if staff withdrew it)
--   approved / not approved -> both residents
--   recorded directly       -> both residents
-- The person who pressed the button is never notified of their own action.
-- ═══════════════════════════════════════════════════════════════════════════

do $$
begin
  if to_regclass('public.oncall_swaps') is null then
    raise exception 'oncall_swaps does not exist (add_oncall_swaps.sql). Nothing has been changed. Send this message back.';
  end if;
  if to_regclass('public.notifications') is null then
    raise exception 'notifications does not exist. Nothing has been changed. Send this message back.';
  end if;
  if (select count(*) from information_schema.columns
       where table_schema = 'public' and table_name = 'notifications'
         and column_name in ('profile_id','type','message','link_mod','link_param','read')) <> 6 then
    raise exception 'notifications does not have the expected columns. Nothing has been changed. Send this message back.';
  end if;
end $$;

create or replace function oncall_swaps_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  me      uuid := auth.uid();
  rq      text;   -- the resident giving up an on-call
  pt      text;   -- the colleague
  d1      text := to_char(new.from_date, 'Dy DD Mon');
  d2      text := to_char(new.to_date,   'Dy DD Mon');
  what    text;   -- the swap or cover, in words, with both names
  note    text := coalesce(' Note: ' || nullif(btrim(coalesce(new.decision_note, '')), ''), '');
begin
  -- A notification must never stop a swap: any failure here is swallowed.
  begin
    select regexp_replace(coalesce(name, 'A resident'), '^Dr\.\s*', '', 'i') into rq from residents where id = new.requester_id;
    select regexp_replace(coalesce(name, 'a colleague'), '^Dr\.\s*', '', 'i') into pt from residents where id = new.partner_id;
    rq := coalesce(rq, 'A resident'); pt := coalesce(pt, 'a colleague');
    what := case when new.kind = 'swap'
                 then 'swap between ' || rq || ' (' || d1 || ') and ' || pt || ' (' || d2 || ')'
                 else 'cover of ' || rq || '''s on-call on ' || d1 || ' by ' || pt end;

    if tg_op = 'INSERT' and new.status = 'pending' then
      -- to the colleague
      insert into notifications (profile_id, type, message, link_mod, link_param, read)
      select p.id, 'info',
             case when new.kind = 'swap'
                  then 'On-call: ' || rq || ' asks to swap their on-call on ' || d1 || ' for yours on ' || d2 || '. Please accept or decline.'
                  else 'On-call: ' || rq || ' asks you to cover their on-call on ' || d1 || '. Please accept or decline.' end,
             'oncall', 'swaps', false
        from profiles p where p.resident_id = new.partner_id and p.id is distinct from me;

    elsif tg_op = 'INSERT' and new.status = 'approved' then
      -- recorded directly by staff: both residents
      insert into notifications (profile_id, type, message, link_mod, link_param, read)
      select p.id, 'info',
             case when new.kind = 'swap' and p.resident_id = new.requester_id
                  then 'On-call change recorded: you are now on call on ' || d2 || ' instead of ' || d1 || ' (swap with ' || pt || ').'
                  when new.kind = 'swap'
                  then 'On-call change recorded: you are now on call on ' || d1 || ' instead of ' || d2 || ' (swap with ' || rq || ').'
                  when p.resident_id = new.requester_id
                  then 'On-call change recorded: ' || pt || ' now covers your on-call on ' || d1 || '.'
                  else 'On-call change recorded: you now cover ' || rq || '''s on-call on ' || d1 || '.' end,
             'oncall', 'swaps', false
        from profiles p where p.resident_id in (new.requester_id, new.partner_id) and p.id is distinct from me;

    elsif tg_op = 'UPDATE' and new.status is distinct from old.status then

      if new.status = 'accepted' then
        insert into notifications (profile_id, type, message, link_mod, link_param, read)
        select p.id, 'info', 'On-call: ' || pt || ' accepted your request (' || what || '). It now waits for approval.',
               'oncall', 'swaps', false
          from profiles p where p.resident_id = new.requester_id and p.id is distinct from me;
        -- everyone who can approve, except the two residents themselves
        insert into notifications (profile_id, type, message, link_mod, link_param, read)
        select p.id, 'info', 'On-call: a ' || what || ' waits for your approval.', 'oncall', 'swaps', false
          from profiles p
         where p.id is distinct from me
           and (p.resident_id is null or p.resident_id not in (new.requester_id, new.partner_id))
           and (p.role in ('pd','deputy_pd','chief')
                or exists (select 1 from account_privileges a where a.profile_id = p.id and a.privilege_key = 'edit_oncall'));

      elsif new.status = 'declined' then
        insert into notifications (profile_id, type, message, link_mod, link_param, read)
        select p.id, 'warning', 'On-call: ' || pt || ' declined your request (' || what || '). The schedule stays as it is.',
               'oncall', 'swaps', false
          from profiles p where p.resident_id = new.requester_id and p.id is distinct from me;

      elsif new.status = 'cancelled' then
        insert into notifications (profile_id, type, message, link_mod, link_param, read)
        select p.id, 'info', 'On-call: the request for a ' || what || ' was withdrawn. The schedule stays as it is.',
               'oncall', 'swaps', false
          from profiles p where p.resident_id in (new.requester_id, new.partner_id) and p.id is distinct from me;

      elsif new.status = 'approved' then
        insert into notifications (profile_id, type, message, link_mod, link_param, read)
        select p.id, 'success',
               case when new.kind = 'swap' and p.resident_id = new.requester_id
                    then 'On-call swap approved: you are now on call on ' || d2 || ' instead of ' || d1 || ' (swap with ' || pt || ').'
                    when new.kind = 'swap'
                    then 'On-call swap approved: you are now on call on ' || d1 || ' instead of ' || d2 || ' (swap with ' || rq || ').'
                    when p.resident_id = new.requester_id
                    then 'On-call cover approved: ' || pt || ' now covers your on-call on ' || d1 || '.'
                    else 'On-call cover approved: you now cover ' || rq || '''s on-call on ' || d1 || '.' end,
               'oncall', 'swaps', false
          from profiles p where p.resident_id in (new.requester_id, new.partner_id) and p.id is distinct from me;

      elsif new.status = 'rejected' then
        insert into notifications (profile_id, type, message, link_mod, link_param, read)
        select p.id, 'warning', 'On-call: the ' || what || ' was not approved. The schedule stays as it is.' || note,
               'oncall', 'swaps', false
          from profiles p where p.resident_id in (new.requester_id, new.partner_id) and p.id is distinct from me;
      end if;
    end if;
  exception when others then
    null;
  end;
  return null;
end $$;

revoke all on function oncall_swaps_notify() from public, anon, authenticated;

drop trigger if exists oncall_swaps_notify_trg on oncall_swaps;
create trigger oncall_swaps_notify_trg
  after insert or update of status on oncall_swaps
  for each row execute function oncall_swaps_notify();

-- Check: one row, trigger_installed = 1.
select (select count(*) from pg_trigger where tgname = 'oncall_swaps_notify_trg' and not tgisinternal) as trigger_installed,
       (select count(*) from oncall_swaps) as swap_requests_so_far;

-- To undo:
--   drop trigger if exists oncall_swaps_notify_trg on oncall_swaps;
--   drop function if exists oncall_swaps_notify();
