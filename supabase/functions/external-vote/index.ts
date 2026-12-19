// DSFH Residency Portal — Edge Function: external-vote
//
// Receives ONE Stars (Best Resident) vote from a nurse or a consultant. They have no portal
// account; they vote on a Google Form, and an Apps Script on the form's response sheet posts
// each response here.
//
// WHO IS CALLING is settled by the secret, never by anything in the body: the nurses' sheet
// holds EXTERNAL_VOTE_SECRET_NURSE, the consultants' sheet holds EXTERNAL_VOTE_SECRET_CONSULTANT.
// A leaked nurses' script therefore cannot cast a vote as a consultant. The source column in the
// database comes from which secret matched.
//
// WHICH QUARTER is the one whose voting is open right now (best_resident_winners.voting_open,
// not announced, deadline not passed). When none is open the vote is refused with 409; the sheet
// keeps the row and the script's syncAll() can send it again once the PD opens voting.
//
// WHO THEY VOTED FOR is matched to residents.name, ignoring case, "Dr." and spacing. A name that
// matches nobody, or more than one resident, is refused with 422 and the reason, never guessed.
//
// One vote per person per quarter: the same name again replaces the earlier vote. A vote with no
// usable name is kept as "(anonymous)", one per submission.
//
// Body:    { "name": "Dr. Someone", "senior": "Dr. Omar H", "junior": "Dr. Ibtihal",
//            "submittedAt": "2026-10-03T18:20:00Z", "comment": "…" }   (both optional)
//
// COMMENT: the forms' free-text feedback travels with the vote and is kept in
// best_resident_feedback under the same (source, voter_key, year, quarter) key, so it is never
// counted as a vote and a resend replaces rather than doubles it. An empty comment on a resend
// removes the earlier one. The PD alone can read it (add_best_resident_feedback.sql).
// Header:  x-vote-secret: <secret>
//
// Deploy:  supabase functions deploy external-vote --no-verify-jwt
//          (config.toml pins verify_jwt=false: Apps Script sends no Supabase JWT.)
// Secrets: supabase secrets set EXTERNAL_VOTE_SECRET_NURSE=... EXTERNAL_VOTE_SECRET_CONSULTANT=...
// Never pass --prune: it deletes any function not present locally.

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

function json(obj: unknown, status = 200) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

// Constant-time comparison, so response time says nothing about how much of a guess was right.
function same(a: string, b: string) {
  if (!a || !b || a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}

// How the nurses' form spells a resident, where it is not how the portal does. Keys and values are
// already normalised (see norm). Add a line here when a form shows a name the function refuses.
const ALIASES: Record<string, string> = {
  "omar": "omar h",                         // the only R3 Omar; Omar B is an R4
  "shifaa": "shifa",
  "safaa": "safa",
  "abdulraheem": "abdulrahim",
  "abdullah farid": "farid",
  "abdullah bayazeed": "bayazeed",
  "khalaf": "moh khalaf",
};

// "Dr.  Omar  H (R3)" -> "omar h"
function key(s: unknown) {
  return String(s ?? "")
    .toLowerCase()
    .replace(/\(\s*r\s*\d\s*\)/g, " ")   // a level written after the name
    .replace(/\bdr\b\.?/g, " ")
    .replace(/[^\p{L}\p{N}]+/gu, " ")
    .trim();
}
// A resident's name: the same, then the forms' own spellings.
function norm(s: unknown) {
  const k = key(s);
  return ALIASES[k] ?? k;
}

// Two names that can be the same person: every word of the shorter one is in the longer one.
function alike(a: string, b: string) {
  if (!a || !b) return false;
  const x = a.split(" "), y = b.split(" ");
  const [sh, lg] = x.length <= y.length ? [x, y] : [y, x];
  return sh.every((w) => lg.includes(w));
}

// Accounts whose portal vote counts with the consultants (the Votes cast tab and
// best_resident_tally() use the same list).
const CONSULTANT_ROLES = ["consultant", "pd", "deputy_pd", "dio", "ceo"];

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return json({ error: "POST only" }, 405);

  const given = req.headers.get("x-vote-secret") ?? "";
  const nurse = Deno.env.get("EXTERNAL_VOTE_SECRET_NURSE") ?? "";
  const consultant = Deno.env.get("EXTERNAL_VOTE_SECRET_CONSULTANT") ?? "";
  const source = same(given, nurse) ? "nurse" : same(given, consultant) ? "consultant" : null;
  if (!source) return json({ error: "Not allowed" }, 401);

  let body: Record<string, unknown>;
  try { body = await req.json(); } catch { return json({ error: "Body must be JSON" }, 400); }

  let voterName = String(body.name ?? "").trim().slice(0, 120);
  let voterKey = norm(voterName);
  if (!voterKey) {
    // No usable name (blank, ".", "-"): someone who would rather not give one. The vote counts, as
    // "(anonymous)", and is keyed on WHEN it was submitted, so sending the same row again replaces
    // that vote and never doubles it. Without a submission time it cannot be told apart: refused.
    const when = body.submittedAt ? new Date(String(body.submittedAt)) : null;
    if (!when || isNaN(when.getTime())) return json({ error: "The voter's name is missing" }, 422);
    voterName = "(anonymous)";
    voterKey = "anonymous " + when.toISOString();
  }

  const sb = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  );

  // The quarter being voted on.
  const { data: open, error: openErr } = await sb
    .from("best_resident_winners")
    .select("academic_year,quarter,voting_deadline")
    .eq("voting_open", true)
    .eq("announced", false)
    .order("academic_year", { ascending: false })
    .order("quarter", { ascending: false });
  if (openErr) return json({ error: "Could not read the voting status" }, 500);
  const now = Date.now();
  const period = (open ?? []).find((r) => !r.voting_deadline || new Date(r.voting_deadline).getTime() > now);
  if (!period) return json({ error: "Voting is not open" }, 409);

  // Names -> resident ids.
  const { data: res, error: resErr } = await sb.from("residents").select("id,name");
  if (resErr) return json({ error: "Could not read the residents" }, 500);
  const pick = (label: string, typed: unknown) => {
    const k = norm(typed);
    if (!k) return { err: `${label} is missing` };
    const hits = (res ?? []).filter((r) => norm(r.name) === k);
    if (hits.length === 1) return { id: hits[0].id as number };
    return { err: hits.length ? `${label} "${typed}" matches more than one resident` : `${label} "${typed}" matches no resident` };
  };
  const s = pick("Senior", body.senior);
  const j = pick("Junior", body.junior);
  if ("err" in s) return json({ error: s.err }, 422);
  if ("err" in j) return json({ error: j.err }, 422);

  // One vote per person. A consultant with a portal account may already have voted there; the
  // form knows only the typed name, so the two are tied by name: the account's display name, or
  // its name in the consultants list. A match that has a portal vote this quarter is refused, and
  // the sheet's "Portal status" column says why. A different spelling is not caught here; the
  // Votes cast tab marks it for the PD. The portal side of the rule is br_block_double_vote.sql.
  if (source === "consultant" && voterName !== "(anonymous)") {
    const nk = key(voterName);
    const [{ data: accts, error: aErr }, { data: cons, error: cErr }] = await Promise.all([
      sb.from("profiles").select("id,display_name,consultant_id").in("role", CONSULTANT_ROLES),
      sb.from("consultants").select("id,name"),
    ]);
    if (aErr || cErr) return json({ error: "Could not check for an earlier portal vote" }, 500);
    const listName = new Map((cons ?? []).map((c) => [String(c.id), c.name]));
    // The consultants-list name is used only where it agrees with the account's own name. Some
    // accounts are linked to a list entry that carries another person's name ("Dr. Al-Ansari" ->
    // "Dr. ammar aldabbagh"); matching on that would refuse the wrong person's vote.
    const mine = (accts ?? []).filter((a) => {
      const dk = key(a.display_name);
      const lk = a.consultant_id != null ? key(listName.get(String(a.consultant_id))) : "";
      return dk === nk || (lk === nk && alike(dk, lk));
    });
    if (mine.length) {
      const { data: cast, error: vErr } = await sb
        .from("best_resident_votes")
        .select("profile_id")
        .eq("academic_year", period.academic_year)
        .eq("quarter", period.quarter)
        .is("removed_at", null)           // a portal vote the PD removed does not count as a vote
        .in("profile_id", mine.map((a) => a.id));
      if (vErr) return json({ error: "Could not check for an earlier portal vote" }, 500);
      if (cast && cast.length) {
        const who = mine.find((a) => a.id === cast[0].profile_id);
        return json({ error: `Already voted in the portal as ${who?.display_name ?? voterName}. Each person has one vote.` }, 409);
      }
    }
  }

  // A vote the PD removed stays removed (br_remove_vote.sql): sending the row again, by syncAll()
  // or by the person resubmitting the form, must not bring it back. Only the PD's Restore does.
  const { data: prior, error: priorErr } = await sb
    .from("best_resident_external_votes")
    .select("removed_at")
    .match({ source, voter_key: voterKey, academic_year: period.academic_year, quarter: period.quarter })
    .maybeSingle();
  if (priorErr) return json({ error: "Could not check the earlier vote" }, 500);
  if (prior?.removed_at) return json({ error: "A vote under this name was removed by the Program Director" }, 409);

  const at = body.submittedAt ? new Date(String(body.submittedAt)) : new Date();
  const { error: upErr } = await sb.from("best_resident_external_votes").upsert({
    source,
    voter_name: voterName,
    voter_key: voterKey,
    academic_year: period.academic_year,
    quarter: period.quarter,
    voted_senior_id: s.id,
    voted_junior_id: j.id,
    submitted_at: isNaN(at.getTime()) ? new Date().toISOString() : at.toISOString(),
  }, { onConflict: "source,voter_key,academic_year,quarter" });
  if (upErr) return json({ error: "Could not save the vote" }, 500);

  const comment = String(body.comment ?? "").trim().slice(0, 4000);
  const fbKey = { source, voter_key: voterKey, academic_year: period.academic_year, quarter: period.quarter };
  const { error: fbErr } = comment
    ? await sb.from("best_resident_feedback").upsert({
        ...fbKey,
        voter_name: voterName,
        body: comment,
        submitted_at: isNaN(at.getTime()) ? new Date().toISOString() : at.toISOString(),
      }, { onConflict: "source,voter_key,academic_year,quarter" })
    : await sb.from("best_resident_feedback").delete().match(fbKey);
  // The vote is already saved; a feedback problem is reported but does not undo it.
  if (fbErr) return json({ ok: true, source, academic_year: period.academic_year, quarter: period.quarter, warning: "Vote saved; the comment was not: " + fbErr.message });

  return json({ ok: true, source, academic_year: period.academic_year, quarter: period.quarter });
});
