-- Angle Team Toolkit — Supabase schema
-- Run this whole file in the Supabase SQL Editor (Project > SQL Editor > New query).
--
-- Safe to re-run in full any time (e.g. to pick up a new feature) -
-- every table uses `create table if not exists` and every column/policy
-- change is additive (`add column if not exists`, `drop/create policy`,
-- `drop/add constraint`), so existing rows are never touched. The only
-- `drop table` statements left are for features that were fully removed
-- from the app (see the block right below) - nothing with live data is
-- ever dropped.

create extension if not exists "pgcrypto";

-- ============================================================
-- Primary users (admin override)
-- These accounts can see and manage every team member's data, and get
-- the "Teams" breakdown view. Keep this list in sync with PRIMARY_EMAILS
-- in lib/constants.ts. Everyone else only ever sees their own rows.
-- ============================================================
create or replace function public.is_app_admin()
returns boolean
language sql
stable
as $$
  select lower(coalesce(auth.jwt() ->> 'email', '')) = any(
    array['adamangle@icloud.com', 'alexangle@me.com', 'laurasangle@gmail.com']
  );
$$;

-- ============================================================
-- Drop sections that are no longer part of the app at all (never
-- recreated below, so there's nothing live left referencing them).
--
-- IMPORTANT: pipeline_periods, candidates, contacts, streak_days, and
-- goals used to be dropped-and-recreated here too, back when this file
-- was only ever run against empty/test data. Once real teams had real
-- data in those tables, every full re-run of this file was silently
-- wiping Pipeline Tracker, Candidate History, Contacts, Core Run Streak,
-- and Goals for every user. They're never dropped here anymore -
-- `create table if not exists` further down is what makes it safe to
-- re-run this whole file for future features without touching existing
-- rows.
-- ============================================================
drop table if exists call_log cascade;
drop table if exists checklist_tasks cascade;
drop table if exists checklist_settings cascade;
drop table if exists quarterly_goals cascade;
drop table if exists recognition_log cascade;

-- ============================================================
-- 0. PROFILES BOOTSTRAP (minimal, early)
-- The full profiles table (all its columns, constraints, triggers) is
-- defined properly down in section 5, in its original historical spot.
-- This bootstrap just creates the bare table (id + email) here, before
-- ANY earlier section, because a handful of `language sql` functions and
-- RLS policies above section 5 (Candidate Roadmap's access-code lookup,
-- candidate_specific_resources' household-sharing policies) reference
-- profiles.id/household_id, and both `create function ... language sql`
-- and `create policy ... using (...)` are validated against the catalog
-- immediately, unlike a plpgsql function body (which only gets checked
-- when it's actually called, long after the whole file has finished
-- running). This was invisible on this database - `create table if not
-- exists` further down has always been a no-op here, since profiles has
-- existed since early on - but it broke a fresh database (the McGrath
-- Team Toolkit fork) running this file for the very first time. Every
-- statement here is a strict subset of section 5's, so section 5 running
-- afterward is a safe no-op for the parts that overlap, then continues on
-- to add every other column/constraint/trigger as before. Same reasoning
-- extends to is_upline_of() just below: several early RLS policies call
-- it directly, so it's duplicated here too (also `create or replace`,
-- also safely redefined identically at its real spot later) rather than
-- moved - member_resources further down already does the equivalent
-- move-instead-of-duplicate for the exact same reason, see the comment
-- there.
-- ============================================================
create table if not exists profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text not null,
  created_at timestamptz not null default now(),
  first_name text,
  last_name text,
  household_id uuid references auth.users(id),
  upline_id uuid references auth.users(id)
);

create or replace function public.is_upline_of(p_viewer uuid, p_target uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  with recursive target_unit as (
    select p_target as id
    union
    select household_id from profiles where id = p_target and household_id is not null
    union
    select id from profiles where household_id = p_target
  ),
  chain as (
    select id, upline_id, 0 as depth from profiles where id in (select id from target_unit)
    union all
    select pr.id, pr.upline_id, c.depth + 1
    from profiles pr
    join chain c on pr.id = c.upline_id
    where c.depth < 20
  ),
  viewer_unit as (
    select p_viewer as id
    union
    select household_id from profiles where id = p_viewer and household_id is not null
    union
    select id from profiles where household_id = p_viewer
  )
  select exists (
    select 1 from chain c join viewer_unit u on u.id = c.upline_id
  );
$$;

-- ============================================================
-- 1. PIPELINE TRACKER (one set of buckets per user)
-- ============================================================
create table if not exists pipeline_periods (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  period_type text not null,
  period_start date not null,
  questions int not null default 0,
  yeses int not null default 0,
  qi1 int not null default 0,
  qi2 int not null default 0,
  is1 int not null default 0,
  fu1 int not null default 0,
  is2 int not null default 0,
  fu2 int not null default 0,
  questionnaire int not null default 0,
  launches int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (user_id, period_type, period_start)
);

-- A device with a wrong clock/timezone can compute an invalid "current
-- week/month" locally (e.g. treat a Sunday as if it were the Monday
-- week-start) and silently write a "weekly"/"monthly" row under that bad
-- date - a real incident: it creates a second, permanently-orphaned row
-- for what should be one continuous period, since every other device
-- (with a correct clock) keeps reading/writing the correctly-dated row
-- and never sees the stray one. One-time repair first (merges any
-- existing bad row's numbers into the period it should have been,
-- summing rather than losing them, then removes the bad row), then a
-- permanent guard so this exact corruption can never be written again by
-- any client, regardless of that client's clock.
do $$
declare
  r record;
  v_correct_start date;
begin
  for r in
    select * from pipeline_periods
    where (period_type = 'weekly' and extract(isodow from period_start) <> 1)
       or (period_type = 'monthly' and extract(day from period_start) <> 1)
  loop
    v_correct_start := case r.period_type
      when 'weekly' then date_trunc('week', r.period_start)::date
      else date_trunc('month', r.period_start)::date
    end;

    insert into pipeline_periods (
      user_id, period_type, period_start, questions, yeses, qi1, qi2, is1,
      fu1, is2, fu2, questionnaire, launches
    )
    values (
      r.user_id, r.period_type, v_correct_start, r.questions, r.yeses,
      r.qi1, r.qi2, r.is1, r.fu1, r.is2, r.fu2, r.questionnaire, r.launches
    )
    on conflict (user_id, period_type, period_start) do update set
      questions = pipeline_periods.questions + excluded.questions,
      yeses = pipeline_periods.yeses + excluded.yeses,
      qi1 = pipeline_periods.qi1 + excluded.qi1,
      qi2 = pipeline_periods.qi2 + excluded.qi2,
      is1 = pipeline_periods.is1 + excluded.is1,
      fu1 = pipeline_periods.fu1 + excluded.fu1,
      is2 = pipeline_periods.is2 + excluded.is2,
      fu2 = pipeline_periods.fu2 + excluded.fu2,
      questionnaire = pipeline_periods.questionnaire + excluded.questionnaire,
      launches = pipeline_periods.launches + excluded.launches,
      updated_at = now();

    delete from pipeline_periods where id = r.id;
  end loop;
end $$;

alter table pipeline_periods drop constraint if exists pipeline_periods_weekly_monday_check;
alter table pipeline_periods add constraint pipeline_periods_weekly_monday_check
  check (period_type <> 'weekly' or extract(isodow from period_start) = 1);

alter table pipeline_periods drop constraint if exists pipeline_periods_monthly_first_check;
alter table pipeline_periods add constraint pipeline_periods_monthly_first_check
  check (period_type <> 'monthly' or extract(day from period_start) = 1);

-- Same pattern as profiles_team_check: re-runnable so "daily" (or any
-- future period) can be added without dropping (and wiping) this table.
alter table pipeline_periods drop constraint if exists pipeline_periods_period_type_check;
alter table pipeline_periods add constraint pipeline_periods_period_type_check check (
  period_type in ('daily', 'weekly', 'monthly')
);

-- Additive: who actually last touched this row, as opposed to user_id
-- (whose numbers they are) - the two differ whenever an upline fills in
-- a downline's numbers. Set by bump_pipeline_stage() below (the daily
-- path) and directly by the client for the weekly/monthly direct-edit
-- path - drives the Good Neighbor badge ("filled in for a downline
-- member N different days").
alter table pipeline_periods add column if not exists last_edited_by uuid references auth.users(id) on delete set null;

-- True only for a Weekly/Monthly row that was set via the direct
-- tap-to-edit path (StageCount's absolute-value entry on app/pipeline -
-- see updateStage's periodType !== "daily" branch), never for a row that
-- only ever received cascaded deltas from Daily via bump_pipeline_stage()
-- below. This exists because a manual catch-up correction on Weekly or
-- Monthly is a legitimate, supported action - not a bug - but from the
-- outside a manually-corrected number looks identical to a genuinely
-- wrong one (it won't match a fresh sum of that period's Daily rows).
-- Surfacing this flag on the Pipeline tally and Team tab lets a real
-- discrepancy self-explain instead of getting reported as broken data
-- each time someone notices Weekly/Monthly doesn't add up to Daily.
-- Sticky by design: bump_pipeline_stage()'s cascade UPDATE never clears
-- it, since a period that was manually corrected once and later received
-- normal Daily cascades on top is still worth flagging as "not a pure
-- Daily sum."
alter table pipeline_periods add column if not exists manually_adjusted boolean not null default false;

-- Conversations and Story Shares: tally-tracked here just like every
-- other pipeline stage (same +/- stepper, same Daily/Weekly/Monthly
-- cascade via bump_pipeline_stage), full PIPELINE_STAGES/PipelineStageKey
-- members in lib/constants.ts - but not everyone tracks these two, so
-- they're left out of the Leaderboard's per-stage funnel and rankings
-- specifically (see the CATEGORIES filter in app/leaderboard/page.tsx).
-- Mirrored into streak_days (see mirror_pipeline_stage_to_streak below)
-- so logging either one on the Tally tab also shows up on that same
-- day's Core Run Daily Update.
alter table pipeline_periods add column if not exists conversations int not null default 0;
alter table pipeline_periods add column if not exists story_shares int not null default 0;

-- ============================================================
-- 2. CANDIDATE ROADMAP
-- current_step is an index (0-9) into the 10 roadmap steps defined in
-- lib/constants.ts (step 0 is "Yes," before a QI1 is booked). A
-- candidate only counts as "active in the pipeline" once current_step
-- >= ACTIVE_PIPELINE_MIN_STEP (1, i.e. QI1 booked or beyond). A candidate
-- can end up Launched or Filtered Out; both are independent flags so
-- either can be reversed later.
-- ============================================================
create table if not exists candidates (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name text not null,
  current_step int not null default 0 check (current_step between 0 and 9),
  notes text not null default '',
  connected_date date not null default current_date,
  launched boolean not null default false,
  filtered_out boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Additive: who actually added this candidate, as opposed to user_id
-- (the shared household owner the row's business data is attributed to -
-- see the household-linking notes elsewhere in this file). For a linked
-- couple these differ: candidates.user_id resolves to whichever partner
-- is the canonical owner, but the "sent by {name}" greeting on /prospect
-- should show whoever actually texted the candidate their code, not
-- necessarily their spouse. Same user_id/creator_id split calendar_events
-- already uses for the same reason. Nullable-then-backfilled rather than
-- NOT NULL DEFAULT auth.uid() outright, since auth.uid() evaluates to
-- null with no JWT context (e.g. running this file by hand in the SQL
-- editor) and would fail NOT NULL on every existing row during the
-- ADD COLUMN itself.
alter table candidates add column if not exists creator_id uuid default auth.uid() references auth.users(id) on delete set null;
update candidates set creator_id = user_id where creator_id is null;
alter table candidates alter column creator_id set not null;

-- Additive: lets a re-run of this section pick up connected_date on a
-- table that already existed before it was added.
alter table candidates add column if not exists connected_date date not null default current_date;

-- Additive: exact timestamp Launched was hit, for "launched within N
-- days of a Yes" badges (Fast Starter) - the launched boolean alone
-- can't tell how quickly it happened. Set by the app whenever "Mark
-- Launched" is clicked, cleared back to null on "Restore" so
-- re-launching later stamps it fresh.
alter table candidates add column if not exists launched_at timestamptz;

-- Additive: a free-text note on why a candidate was filtered out (went
-- cold, not a fit right now, etc.) - filtered_out alone doesn't capture
-- the reason, and that's useful to look back on later. Optional, set
-- alongside filtered_out by the app, cleared back to null on "Restore"
-- the same way launched_at is.
alter table candidates add column if not exists filtered_out_reason text;

-- Additive: the candidate's own US time zone (IANA id, same list as
-- profiles.timezone above) - set by the IBO on the Candidate Roadmap
-- card once they know it. Nullable: falls back to the scheduling IBO's
-- own profiles.timezone (and from there to the device's zone) when
-- unset, same fallback chain the Add Event form already uses for
-- everything else. Lets scheduling a QI2 "for" a candidate in a
-- different zone (see calendar_events.event_timezone) auto-fill the
-- right zone instead of the scheduler having to remember and convert it
-- by hand every time.
alter table candidates add column if not exists timezone text;
alter table candidates drop constraint if exists candidates_timezone_check;
alter table candidates add constraint candidates_timezone_check check (
  timezone is null or timezone in (
    'America/New_York', 'America/Chicago', 'America/Denver', 'America/Phoenix',
    'America/Los_Angeles', 'America/Anchorage', 'Pacific/Honolulu'
  )
);

-- Superseded below by the access-code approach - a candidate never gets
-- a real account pre-launch, so there's nothing to link and nothing to
-- auto-unlock. Drops are safe no-ops if this was never applied.
drop trigger if exists on_candidate_launched on candidates;
drop function if exists public.handle_candidate_launched();
drop function if exists public.get_candidate_invite_info(uuid);
alter table candidates drop column if exists linked_user_id;

-- Prospect access: rather than a full account, a candidate gets a short
-- shareable code (Candidate Roadmap -> reveal/copy on their card) that
-- unlocks a read-only, unauthenticated view of whatever resources are
-- assigned to their current step (see get_candidate_by_access_code()
-- below and CANDIDATE_STEP_RESOURCES in lib/constants.ts) - no email,
-- no password, nothing to sign up for until they're actually Launched,
-- at which point they create a real account the normal way (plain
-- signup, no auto-linking - see app/prospect/page.tsx).
alter table candidates add column if not exists access_code text;

-- Excludes visually-ambiguous characters (0/O, 1/I/L) since this gets
-- read off a phone screen and typed back in by hand.
create or replace function public.generate_candidate_access_code()
returns text
language plpgsql
as $$
declare
  chars text := '23456789ABCDEFGHJKMNPQRSTUVWXYZ';
  code text;
begin
  loop
    code := '';
    for i in 1..6 loop
      code := code || substr(chars, floor(random() * length(chars))::int + 1, 1);
    end loop;
    exit when not exists (select 1 from candidates where access_code = code);
  end loop;
  return code;
end;
$$;

create or replace function public.set_candidate_access_code()
returns trigger
language plpgsql
as $$
begin
  if new.access_code is null then
    new.access_code := public.generate_candidate_access_code();
  end if;
  return new;
end;
$$;

drop trigger if exists on_candidate_insert_access_code on candidates;
create trigger on_candidate_insert_access_code
  before insert on candidates
  for each row execute function public.set_candidate_access_code();

-- One-time backfill for candidates added before this existed.
update candidates set access_code = public.generate_candidate_access_code() where access_code is null;

alter table candidates drop constraint if exists candidates_access_code_key;
alter table candidates add constraint candidates_access_code_key unique (access_code);

-- Powers /prospect - callable by the anon role since nobody's
-- authenticated at that point. Returns just enough to render their
-- resources view (name, step, launched) plus the inviter's name for a
-- "sent by {name}" greeting - nothing private. Dropped first: this same
-- function gets redefined further down with a wider return shape (adds
-- IS1/IS2 columns), and `create or replace` can't change a function's
-- return type - without this drop, re-running the whole file a second
-- time fails with "cannot change return type of existing function"
-- (42P13) as soon as it hits this first, narrower definition.
drop function if exists public.get_candidate_by_access_code(text);
create or replace function public.get_candidate_by_access_code(p_code text)
returns table (
  candidate_id uuid,
  candidate_name text,
  current_step int,
  launched boolean,
  inviter_first_name text,
  inviter_last_name text
)
language sql
stable
security definer
set search_path = public
as $$
  select c.id, c.name, c.current_step, c.launched, p.first_name, p.last_name
  from candidates c
  join profiles p on p.id = c.creator_id
  where upper(c.access_code) = upper(p_code);
$$;

grant execute on function public.get_candidate_by_access_code(text) to anon, authenticated;

-- Per-IBO customization of the prospect-resources defaults
-- (CANDIDATE_STEP_RESOURCES in lib/constants.ts) - the default set is a
-- team-wide baseline, but a specific IBO may want to swap in something
-- different for their own candidates at a given step. Same
-- household-shareable pattern as candidates/contacts (see the RLS loop
-- further down) - user_id is the household owner, not necessarily
-- whoever clicked the button. action='remove' hides a default resource
-- for this owner (label must match that default's exact label);
-- action='add' is a resource this owner is adding on top of the
-- defaults, using label/detail/url as-is.
create table if not exists candidate_resource_overrides (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  step int not null check (step between 0 and 8),
  action text not null check (action in ('add', 'remove')),
  label text not null,
  detail text not null default '',
  url text,
  created_at timestamptz not null default now()
);

-- Additive: carries a resource's estimated read/listen time through when
-- an "add" override was created by picking from the shared Optional
-- Resources library (see optional_resources further down) - null for a
-- freehand-typed add, same as a default CANDIDATE_STEP_RESOURCES entry
-- with no estimate.
alter table candidate_resource_overrides add column if not exists estimate text;

-- Powers /prospect's resource list - callable by anon for the same
-- reason get_candidate_by_access_code is. Returns every override for
-- the candidate's owner so the client can merge adds/removes into
-- CANDIDATE_STEP_RESOURCES per step. Dropped first since the return
-- shape changed (added estimate).
drop function if exists public.get_candidate_resource_overrides(text);
create or replace function public.get_candidate_resource_overrides(p_code text)
returns table (
  step int,
  action text,
  label text,
  detail text,
  url text,
  estimate text
)
language sql
stable
security definer
set search_path = public
as $$
  select o.step, o.action, o.label, o.detail, o.url, o.estimate
  from candidate_resource_overrides o
  join candidates c on c.user_id = o.user_id
  where upper(c.access_code) = upper(p_code) and c.filtered_out = false
  order by o.step;
$$;

grant execute on function public.get_candidate_resource_overrides(text) to anon, authenticated;

-- A one-off resource sent to one specific candidate, as opposed to
-- candidate_resource_overrides above (which applies to every candidate an
-- IBO has at a given step). Always shows in that candidate's /prospect
-- view regardless of their current_step, since sending it is a
-- deliberate, right-now action, not something to gate behind reaching a
-- step. Keyed off candidate_id rather than a household owner's user_id -
-- RLS below checks permission via a join back to the candidate's own
-- row, which is what lets an upline (any level, not just the person who
-- actually invited the candidate) send a resource to a downline's
-- prospect, the same "upline can act on a downline's behalf" principle
-- pipeline_periods already uses for filling in numbers.
create table if not exists candidate_specific_resources (
  id uuid primary key default gen_random_uuid(),
  candidate_id uuid not null references candidates(id) on delete cascade,
  label text not null,
  detail text not null default '',
  url text,
  sent_by uuid not null default auth.uid() references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);

-- Additive: carries a resource's estimated read/listen time through when
-- this one-off send was picked from the shared Optional Resources
-- library (see optional_resources further down) rather than typed in by
-- hand - null for a freehand send.
alter table candidate_specific_resources add column if not exists estimate text;

alter table candidate_specific_resources enable row level security;

drop policy if exists "select_own_or_upline_or_admin" on candidate_specific_resources;
create policy "select_own_or_upline_or_admin" on candidate_specific_resources for select using (
  exists (
    select 1 from candidates c
    where c.id = candidate_specific_resources.candidate_id
      and (
        c.user_id = auth.uid()
        or c.user_id = (select household_id from profiles where id = auth.uid())
        or public.is_upline_of(auth.uid(), c.user_id)
        or public.is_app_admin()
      )
  )
);

drop policy if exists "insert_own_or_upline_or_admin" on candidate_specific_resources;
create policy "insert_own_or_upline_or_admin" on candidate_specific_resources for insert with check (
  exists (
    select 1 from candidates c
    where c.id = candidate_specific_resources.candidate_id
      and (
        c.user_id = auth.uid()
        or c.user_id = (select household_id from profiles where id = auth.uid())
        or public.is_upline_of(auth.uid(), c.user_id)
        or public.is_app_admin()
      )
  )
);

drop policy if exists "delete_own_or_upline_or_admin" on candidate_specific_resources;
create policy "delete_own_or_upline_or_admin" on candidate_specific_resources for delete using (
  exists (
    select 1 from candidates c
    where c.id = candidate_specific_resources.candidate_id
      and (
        c.user_id = auth.uid()
        or c.user_id = (select household_id from profiles where id = auth.uid())
        or public.is_upline_of(auth.uid(), c.user_id)
        or public.is_app_admin()
      )
  )
);

-- Powers /prospect's "Just For You" section - callable by anon for the
-- same reason get_candidate_by_access_code is. Dropped first since the
-- return shape changed (added estimate).
drop function if exists public.get_candidate_specific_resources(text);
create or replace function public.get_candidate_specific_resources(p_code text)
returns table (
  id uuid,
  label text,
  detail text,
  url text,
  estimate text
)
language sql
stable
security definer
set search_path = public
as $$
  select r.id, r.label, r.detail, r.url, r.estimate
  from candidate_specific_resources r
  join candidates c on c.id = r.candidate_id
  where upper(c.access_code) = upper(p_code) and c.filtered_out = false
  order by r.created_at;
$$;

grant execute on function public.get_candidate_specific_resources(text) to anon, authenticated;

-- Per-IBO customization of the onboarding-resources defaults
-- (ONBOARDING_SESSIONS in lib/constants.ts) - same "team-wide baseline,
-- freely edited per-IBO" pattern as candidate_resource_overrides above:
-- action='remove' hides a default resource for this owner (matched by
-- its exact label), action='add' is a resource this owner tacked on
-- beyond the defaults for that session - either typed by hand or picked
-- from the shared Optional Resources library (estimate carries through
-- either way). Same household-shareable pattern as
-- candidate_resource_overrides (see the RLS loop further down). No anon
-- RPC needed here (unlike the candidate-resources tables above) - the
-- Onboarding page is authenticated, so it reads this table directly
-- under normal RLS.
create table if not exists onboarding_resource_overrides (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  session int not null check (session between 1 and 5),
  action text not null check (action in ('add', 'remove')),
  label text not null,
  detail text not null default '',
  url text,
  estimate text,
  created_at timestamptz not null default now()
);

-- Lets a member check off each onboarding resource (audio, worksheet,
-- video) as they finish it, same idea as candidate_resource_completions
-- further up but for their own onboarding sessions - gives the
-- Onboarding page a real per-session progress bar instead of "unlocked"
-- being the only signal. Keyed by session + the resource's label rather
-- than a foreign key, same label-as-identifier convention
-- onboarding_resource_overrides above already uses (resources are plain
-- data in ONBOARDING_SESSIONS, not table rows). A real authenticated
-- user here (unlike the anon-accessible candidate flow), so the client
-- reads/writes this table directly under RLS - no RPC needed.
create table if not exists onboarding_resource_completions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  session int not null check (session between 1 and 5),
  resource_label text not null,
  completed_at timestamptz not null default now(),
  unique (user_id, session, resource_label)
);

alter table onboarding_resource_completions enable row level security;

-- Widened from self-only to also let an upline (at any level) or admin
-- read it - the Team page's member detail view shows a downline's
-- Classroom resource-completion progress, same as it already shows
-- their goals/streak/etc.
drop policy if exists "onboarding_resource_completions_select_own" on onboarding_resource_completions;
drop policy if exists "onboarding_resource_completions_select_own_or_upline_or_admin" on onboarding_resource_completions;
create policy "onboarding_resource_completions_select_own_or_upline_or_admin" on onboarding_resource_completions for select using (
  user_id = auth.uid()
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

drop policy if exists "onboarding_resource_completions_insert_own" on onboarding_resource_completions;
create policy "onboarding_resource_completions_insert_own" on onboarding_resource_completions for insert with check (
  user_id = auth.uid()
);

drop policy if exists "onboarding_resource_completions_delete_own" on onboarding_resource_completions;
create policy "onboarding_resource_completions_delete_own" on onboarding_resource_completions for delete using (
  user_id = auth.uid()
);

-- member_resources (a one-off resource sent directly to an already-
-- onboarded team member) is defined further down, right after
-- is_upline_of() - its RLS policies call that function directly (not
-- inside a dynamic execute format() block like the loop below), so it
-- has to come after is_upline_of actually exists.

-- ============================================================
-- 3. A/B CONTACT LIST
-- ============================================================
create table if not exists contacts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name text not null,
  category text not null,
  status text not null default 'Not yet asked',
  notes text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Same pattern as profiles_team_check: re-runnable so 'Customer' (the
-- separate customer list, alongside the A/B networking list) can be
-- added without dropping (and wiping) this table.
alter table contacts drop constraint if exists contacts_category_check;
alter table contacts add constraint contacts_category_check check (
  category in ('A', 'B', 'Customer')
);

-- Additive: optional "how do you know them" memory-jogger tags (Family,
-- Friend, Coworkers, Gym, Church, Neighbor, College, High School, Social
-- Media), picked when adding a contact - purely descriptive, no bearing
-- on category/status.
alter table contacts add column if not exists connection_tags text[] not null default '{}'::text[];

-- Additive: optional "best way to reconnect" (Text, Instagram, Facebook,
-- Snapchat, Other) - purely descriptive, same as connection_tags above.
alter table contacts add column if not exists reconnect_method text not null default '';

-- Set the moment a networking contact's status flips to "Yes" (see the
-- client-side auto-create in app/contacts/page.tsx) - a real candidates
-- row gets created automatically so someone doesn't have to re-type the
-- same name on the Candidate Roadmap. The contact itself is deliberately
-- NOT removed or hidden once converted (still useful for someone to keep
-- building their A/B list) - this column just remembers which candidate
-- it became, both so the UI can link to it and so flipping status away
-- from and back to "Yes" later doesn't spawn a second duplicate
-- candidate. on delete set null: if that candidate row is later deleted,
-- the contact simply reverts to "not yet converted" rather than erroring.
alter table contacts add column if not exists converted_candidate_id uuid references candidates(id) on delete set null;

-- ============================================================
-- 4. CORE RUN STREAK
-- One row per calendar day per user. Read / Listen / Daily Update /
-- Story Share — all 4 done counts as a streak day.
-- ============================================================
create table if not exists streak_days (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  day date not null,
  read boolean not null default false,
  listen boolean not null default false,
  daily_update boolean not null default false,
  story_share boolean not null default false,
  read_what text not null default '',
  read_amount text not null default '',
  read_items text[] not null default '{}'::text[],
  listen_what text not null default '',
  listen_count int not null default 0,
  listen_items text[] not null default '{}'::text[],
  story_shares int not null default 0,
  questions int not null default 0,
  yeses int not null default 0,
  meetings int not null default 0,
  meeting_items text[] not null default '{}'::text[],
  read_minutes int not null default 0,
  depth_texts int not null default 0,
  unique (user_id, day)
);

-- Additive: richer detail behind the same 4 qualifying flags above. The
-- app sets read/listen/story_share from these (non-empty amount, count
-- > 0) instead of a manual toggle — the booleans stay the actual streak
-- source of truth, so this doesn't touch qualifying logic or historical
-- streak continuity. questions/yeses/meetings are pure daily activity
-- counts with no bearing on the streak itself.
alter table streak_days add column if not exists read_what text not null default '';
alter table streak_days add column if not exists read_amount text not null default '';
-- Individual "what I'm reading" entries, added/removed one at a time -
-- same one-at-a-time pattern as listen_items below. read_what/read_amount
-- are kept in sync (joined titles / joined amounts) purely so existing
-- readers (get_public_profile, the daily update summary) keep working
-- unchanged.
alter table streak_days add column if not exists read_items text[] not null default '{}'::text[];
alter table streak_days add column if not exists listen_what text not null default '';
alter table streak_days add column if not exists listen_count int not null default 0;
-- Individual audios logged for the day, added/removed one at a time in
-- the UI instead of one messy free-text field. listen_what/listen_count
-- are kept in sync (joined text / array length) purely so existing
-- readers (get_public_profile, the daily update summary) keep working
-- unchanged.
alter table streak_days add column if not exists listen_items text[] not null default '{}'::text[];
alter table streak_days add column if not exists story_shares int not null default 0;
alter table streak_days add column if not exists questions int not null default 0;
alter table streak_days add column if not exists yeses int not null default 0;

-- Some people log a conversation under Questions instead of Story
-- Shares even though it was really the same "shared your story" moment
-- - app/streak/page.tsx now derives story_share from either count being
-- positive, not just story_shares. One-time backfill so already-saved
-- days retroactively qualify too (streak continuity shouldn't depend on
-- which counter someone happened to tap) - safe to re-run, it's a no-op
-- once every affected row is already true.
update streak_days set story_share = true where story_share = false and questions > 0;
alter table streak_days add column if not exists meetings int not null default 0;
-- Same one-at-a-time pattern as listen_items: each entry is a free-text
-- detail of a meeting held that day (who/what), so the Daily Update
-- summary can show more than a bare count. meetings stays in sync as
-- the array length.
alter table streak_days add column if not exists meeting_items text[] not null default '{}'::text[];
-- Numeric minutes-read counter alongside the existing free-text
-- read_what/read_amount, so a reading goal can be a real trackable
-- number instead of unparseable free text. Superseded read_pages
-- (never widely used) with read_minutes to match how the Goals feature
-- actually phrases the reading goal ("Reading 20 minutes+").
do $$
begin
  if exists (
    select 1 from information_schema.columns
    where table_name = 'streak_days' and column_name = 'read_pages'
  ) and not exists (
    select 1 from information_schema.columns
    where table_name = 'streak_days' and column_name = 'read_minutes'
  ) then
    alter table streak_days rename column read_pages to read_minutes;
  elsif not exists (
    select 1 from information_schema.columns
    where table_name = 'streak_days' and column_name = 'read_minutes'
  ) then
    alter table streak_days add column read_minutes int not null default 0;
  end if;
end $$;
-- Free-standing counter with no other existing analog in the app.
alter table streak_days add column if not exists depth_texts int not null default 0;

-- A deliberate "streak freeze" (vacation, sick day, etc.) - a day marked
-- off_day counts as a qualifying Core Run day everywhere a day's 4
-- booleans are checked (get_current_streak, get_longest_streak,
-- get_streak_leaderboard, every streak-run badge metric) without the
-- app claiming read/listen/daily_update/story_share actually happened,
-- so it doesn't fabricate real-looking activity in anyone's history -
-- see the "or off_day"/"or sd.off_day" added to every one of those
-- checks. The rolling 3-per-30-days cap lives client-side (app/streak/
-- page.tsx already has every day's row in state for the last 120 days,
-- so it's a plain count over what's already loaded - no RPC needed).
alter table streak_days add column if not exists off_day boolean not null default false;

-- Pure daily activity count, same as questions/yeses - no bearing on
-- the 4 qualifying streak flags. Editable from either this page or the
-- Tally tab's own Conversations counter, kept in sync the same way
-- questions/yeses already are (see mirror_pipeline_stage_to_streak and
-- bump_pipeline_stage below).
alter table streak_days add column if not exists conversations int not null default 0;

-- Free-text "what's on your mind" field - what an upline actually reads
-- the daily update for (thoughts, wins, frustrations), as opposed to the
-- pure activity counts above. The app requires this be non-empty before
-- Copy Daily Update is enabled, but that's a client-side gate only - no
-- not-null/check constraint here, since historical rows predate the field.
alter table streak_days add column if not exists takeaways text not null default '';

-- ============================================================
-- 4b. PERSONAL CIRCLE PV
-- One row per calendar month per user, self-reported. Core 300 means
-- 300+ PV for that month.
-- ============================================================
create table if not exists monthly_pv (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  period_start date not null,
  pv int not null default 0,
  updated_at timestamptz not null default now(),
  unique (user_id, period_start)
);

-- Additive: how much of that month's PV came through a Ditto order on
-- day 1 of the month. 100+ gets recognized on the Leaderboard.
alter table monthly_pv add column if not exists day1_ditto_pv int not null default 0;

-- ============================================================
-- 4c. CUSTOMER SALES LOG
-- A running log of customer sales per month, shown on the Volume tab.
-- `description` is the customer's name; category + amount back the
-- "total customers / orders / largest order" stats shown above the log.
-- ============================================================
create table if not exists customer_sales (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  period_start date not null,
  description text not null,
  notes text not null default '',
  created_at timestamptz not null default now()
);

-- Additive: quick-pick product line(s) and PV amount per sale, so
-- "logging a sale" is a couple of taps + a number instead of only free
-- text, and the monthly stats (customers/orders/largest order) plus the
-- daily Today's Sales leaderboard below have something real to
-- aggregate. `amount` is PV, not dollars - numeric(10,2) is just the
-- column type (from before that was decided), the app always
-- writes/reads it as a whole number.
alter table customer_sales add column if not exists category text not null default 'Other';
alter table customer_sales add column if not exists amount numeric(10,2) not null default 0;

-- `categories` (plural, an array) replaced the original single-select
-- `category` column so more than one product line can be picked per
-- sale - `category` is left in place, unused, rather than dropped, so
-- no historical data is ever destroyed; existing rows get backfilled
-- into `categories` below (guarded so re-running this doesn't clobber
-- categories someone has already picked).
alter table customer_sales add column if not exists categories text[] not null default '{}'::text[];
update customer_sales set categories = array[category] where categories = '{}'::text[];
alter table customer_sales drop constraint if exists customer_sales_categories_check;
alter table customer_sales add constraint customer_sales_categories_check check (
  categories <@ array['XS', 'Nutrilite', 'Artistry', 'Amway Home', 'Satinique', 'G&H', 'Glister', 'iCook', 'Other']::text[]
);

-- ============================================================
-- 5. PROFILES
-- A directory of every signed-up account (just id + email), so the
-- admin can see who's on the team. Populated automatically by a
-- trigger whenever someone signs up, plus a backfill below for
-- accounts created before this table existed.
-- ============================================================
create table if not exists profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text not null,
  created_at timestamptz not null default now()
);

-- Additive: name + team fields. Existing accounts get prompted to fill
-- these in the next time they log in (see ProfileGate in the app).
alter table profiles add column if not exists first_name text;
alter table profiles add column if not exists last_name text;
alter table profiles add column if not exists team text;

-- Tracks whether this account has picked/confirmed its team since the
-- Aug 2026 team-list trim (9 teams down to 6, dropping TX/Rodgers/
-- Koebel) - deliberately a separate column from `team` itself. An
-- earlier version of this migration re-prompted everyone by clearing
-- `team` back to null outright - but team is real data with its own
-- readers elsewhere in the app (the Team tab groups and tallies people
-- by it), and that reset broke every one of those reads for anyone who
-- hadn't re-picked yet, not just the ProfileGate screen it was meant
-- to reopen. nameTeamComplete in components/AuthGate.tsx now also
-- requires team_confirmed_at, so ProfileGate still reappears for every
-- account that hasn't confirmed since the trim, but this way an
-- account's existing team - and everything reading it - is left
-- completely alone until they actually submit the form again.
alter table profiles drop column if exists team_reselect_done;
alter table profiles add column if not exists team_confirmed_at timestamptz;

-- Anyone still on one of the three dropped teams (TX/Rodgers/Koebel)
-- necessarily has to land on null before the tightened constraint below
-- - unlike the grandfather-in backfill just after this, there's no
-- equivalent team to preserve them on. Must run before that backfill too,
-- or someone about to be nulled here would get wrongly stamped as
-- already-confirmed in the same breath. Naturally a no-op once already
-- applied, since no one is left holding a now-invalid value to catch on
-- a later re-run.
update profiles set team = null where team in ('TX Team', 'Rodgers Team', 'Koebel Team');

-- Grandfather in every account that already has a valid team on file -
-- covers both the handful of accounts the earlier, now-corrected version
-- of this migration already force-reset-and-re-confirmed, and any
-- environment where this ships before anyone was ever nulled. Naturally
-- idempotent (only touches rows not yet stamped), so it's safe to leave
-- in and re-run forever: a genuine reselect through ProfileGate always
-- writes its own team_confirmed_at in the same update, so this backfill
-- never overwrites a real confirmation with an earlier timestamp.
update profiles set team_confirmed_at = now()
where team_confirmed_at is null and team is not null;

-- Keep this list in sync with TEAMS in lib/constants.ts.
alter table profiles drop constraint if exists profiles_team_check;
alter table profiles add constraint profiles_team_check check (
  team is null or team in (
    'Angle Team', 'AA2 Team', 'Tucker Team', 'Scheerer Team', 'Abbott Team', 'Jones Team'
  )
);

-- Additive: the public-facing profile shown when someone's name is
-- tapped on the Leaderboard. Optional and skippable — profile_prompted
-- just tracks whether the one-time "fill this in" screen has been shown
-- (either filled in or skipped) so it doesn't nag on every login.
alter table profiles add column if not exists photo_url text;
alter table profiles add column if not exists hometown text;
alter table profiles add column if not exists background text;
alter table profiles add column if not exists favorite_audio_1 text;
alter table profiles add column if not exists favorite_audio_2 text;
alter table profiles add column if not exists favorite_audio_3 text;
alter table profiles add column if not exists favorite_book_1 text;
alter table profiles add column if not exists favorite_book_2 text;
alter table profiles add column if not exists favorite_book_3 text;
alter table profiles add column if not exists team_impact text;
alter table profiles add column if not exists profile_prompted boolean not null default false;

-- Additive: household linking for a spouse/co-owner on the same business.
-- When set, this person's shared business tables (pipeline, candidates,
-- contacts, PV, customer sales — everything except Core Run Streak and
-- the profile itself) read/write against the linked partner's rows
-- instead of their own, so the two logins share one set of numbers.
-- Self-service via link_spouse() below; only one side ever sets this
-- (the side that "defers" to the other), so there's no cycle to resolve.
-- Additive: onboarding session gating. Session 1 is available to everyone
-- from signup; unlocking further sessions requires an explicit grant from
-- an upline (any level) or admin via grant_next_onboarding_session()
-- below — it's a manual approval step, not automatic on completion.
alter table profiles add column if not exists onboarding_unlocked_through int not null default 1;

-- Additive: when onboarding_unlocked_through actually reached 5 (all
-- sessions), for the Fast Learner badge ("within 60 days of signup") -
-- stamped once by grant_next_onboarding_session/grant_all_onboarding_sessions
-- below and never overwritten after that.
alter table profiles add column if not exists onboarding_completed_at timestamptz;

-- Additive: self-reported reading checkbox required (alongside the 50+
-- A/B contact requirement) before Session 4 unlocks. Self-service — the
-- existing "update_own" policy below already covers this, no new RLS
-- needed.
alter table profiles add column if not exists thinking_big_chapters_confirmed boolean not null default false;

-- Additive: free-form "big picture" dreams (5 year / 10 year / lifetime) -
-- deliberately unstructured text, not a metric with a target, so someone
-- can write whatever actually matters to them rather than fill in a form.
-- Self-service via the existing "update_own" policy below (no new RLS
-- needed); visible to upline via the existing select policy, same as
-- every other profile field, so an upline can see the goals/dreams of
-- everyone in their downline without a separate visibility mechanism.
alter table profiles add column if not exists dream_5_year text not null default '';
alter table profiles add column if not exists dream_10_year text not null default '';
alter table profiles add column if not exists dream_lifetime text not null default '';

alter table profiles add column if not exists household_id uuid references auth.users(id);
alter table profiles drop constraint if exists profiles_household_not_self;
alter table profiles add constraint profiles_household_not_self check (household_id is null or household_id <> id);

-- Additive: upline visibility. Every profile gets a short account_number
-- to hand out to recruits; a downline enters their upline's number
-- (link_upline() below) to set their own upline_id, which — unlike
-- household linking — is read-only visibility, not shared data. An
-- upline sees every level of their downline (recursive via is_upline_of),
-- same as a primary user sees everyone, including Assistant chat history.
alter table profiles add column if not exists account_number text;
alter table profiles add column if not exists upline_id uuid references auth.users(id);
alter table profiles drop constraint if exists profiles_upline_not_self;
alter table profiles add constraint profiles_upline_not_self check (upline_id is null or upline_id <> id);

-- Additive: latch for the "downline hit 5+ active pipeline candidates"
-- push notification (see try_claim_pipeline_threshold_notification below).
-- Persisted rather than tracked client-side so it survives page reloads
-- and isn't fooled by every device recomputing the count independently -
-- flips back to false once the count drops below 5, so crossing up again
-- later notifies again.
alter table profiles add column if not exists notified_5plus_pipeline boolean not null default false;

-- Additive: stamped by the Notifications page on load - for the Caught
-- Up badge ("read every notification you've ever received"). No actual
-- per-notification read state, just a "you've viewed the list since X"
-- watermark compared against your most recent notification's timestamp.
alter table profiles add column if not exists notifications_last_viewed_at timestamptz;

-- Additive: per-kind push mute list, set from the Notification
-- Preferences card on My Profile. Checked by notifyUsers() (lib/notifyEvent.ts)
-- and each cron push route (send-reminders, send-calendar-reminders,
-- send-stat-leaders) before sending - a muted kind is skipped entirely
-- for that user, not just silenced client-side, so it also never shows
-- up in their own Notifications history.
alter table profiles add column if not exists muted_notification_kinds text[] not null default '{}'::text[];

-- Which unit someone tracks reading in - "minutes" or "pages" - shared
-- by the Core Run reading input (app/streak/page.tsx) and the Reading
-- goal (app/goals/page.tsx), so both stay in sync no matter which page
-- it's changed from. Purely a display/entry preference: read_amount
-- itself stays free text either way, this just decides what the app
-- labels it as and assumes when averaging.
alter table profiles add column if not exists reading_unit text not null default 'minutes'
  check (reading_unit in ('minutes', 'pages'));

-- Which US time zone this person is in - an IANA zone id (e.g.
-- 'America/Chicago'), not a fixed UTC offset, so daylight saving is
-- handled automatically by the same Intl-based conversion the Calendar
-- uses (see lib/timezones.ts) instead of needing separate summer/winter
-- entries. Nullable: an unset profile just falls back to whatever the
-- device adding an event is in, same as before this column existed.
-- Used as the default zone on the Add Event form, and to auto-fill a
-- linked candidate's own zone when one hasn't been set for them
-- explicitly (see candidates.timezone below).
alter table profiles add column if not exists timezone text;
alter table profiles drop constraint if exists profiles_timezone_check;
alter table profiles add constraint profiles_timezone_check check (
  timezone is null or timezone in (
    'America/New_York', 'America/Chicago', 'America/Denver', 'America/Phoenix',
    'America/Los_Angeles', 'America/Anchorage', 'Pacific/Honolulu'
  )
);

-- Which accent colorway to repaint the whole app in - picked on My
-- Profile, applied by setting data-theme on <html> to this same value
-- (see the ":root[data-theme=...]" overrides in app/globals.css).
-- Self-service via the existing "update_own" policy below, no new RLS
-- needed. Keep this list in sync with THEME_COLORS in lib/constants.ts.
alter table profiles add column if not exists theme_color text not null default 'amber';
alter table profiles drop constraint if exists profiles_theme_color_check;
alter table profiles add constraint profiles_theme_color_check check (
  theme_color in (
    'amber', 'blue', 'green', 'purple', 'rose', 'teal',
    'usa', 'christmas', 'easter', 'gold', 'silver', 'metallic', 'sunset',
    'valentines', 'stpatricks', 'harvest', 'hanukkah', 'newyears', 'fireworks',
    'ocean', 'forest', 'desert', 'lava', 'aurora', 'galaxy', 'coral', 'starrynight',
    'ruby', 'sapphire', 'amethyst', 'rosegold', 'platinum', 'copper', 'obsidian', 'opal', 'pearl',
    'cyberpunk', 'vaporwave', 'pastel', 'monochrome', 'fire', 'ice',
    'diamond', 'foundersdiamond', 'custom'
  )
);

-- Only meaningful when theme_color = 'custom' (see lib/applyTheme.ts) -
-- the one hex someone picked instead of a preset. Null for every other
-- theme_color value. Regex mirrors lib/color.ts's isValidHex so a
-- malformed value can never reach the client and break the color math
-- that derives light/dark tints from it.
alter table profiles add column if not exists custom_theme_hex text;
alter table profiles drop constraint if exists profiles_custom_theme_hex_check;
alter table profiles add constraint profiles_custom_theme_hex_check check (
  custom_theme_hex is null or custom_theme_hex ~ '^#[0-9a-fA-F]{6}$'
);

create or replace function public.generate_account_number()
returns text
language plpgsql
as $$
declare
  candidate text;
begin
  loop
    candidate := lpad(floor(random() * 1000000)::text, 6, '0');
    exit when not exists (select 1 from profiles where account_number = candidate);
  end loop;
  return candidate;
end;
$$;

update profiles set account_number = public.generate_account_number() where account_number is null;

alter table profiles drop constraint if exists profiles_account_number_unique;
alter table profiles add constraint profiles_account_number_unique unique (account_number);

-- True if p_viewer is anywhere in p_target's upline chain (any level).
-- Security definer so it can walk the full profiles table regardless of
-- who's calling — the depth cap is just a safety net against a bad
-- upline_id cycle from manual data edits.
--
-- A linked household (spouse, via link_spouse) is treated as the same
-- unit here, same as it already is for shared business data - a couple
-- running one business together only has ONE actual sponsor line, but a
-- recruit may have entered either partner's account number as their
-- upline depending on who they actually talked to. Without this, only
-- whichever partner the recruit happened to pick would ever see them as
-- downline - the other partner would see nothing despite genuinely
-- running the same business.
--
-- This function is called with both argument orders across the app
-- (profiles' select policy alone does `is_upline_of(auth.uid(), id) or
-- is_upline_of(id, auth.uid())`, and the same is true wherever else it's
-- used), so both p_viewer and p_target are expanded to their household
-- unit - not just p_viewer - otherwise only whichever argument position
-- happened to carry the household would actually widen anything, and
-- the "am I upline of my spouse's downline" direction would silently
-- keep failing. household_id is only ever stored on the "deferring"
-- side, so each *_unit CTE checks both directions of that pointer.
create or replace function public.is_upline_of(p_viewer uuid, p_target uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  with recursive target_unit as (
    select p_target as id
    union
    select household_id from profiles where id = p_target and household_id is not null
    union
    select id from profiles where household_id = p_target
  ),
  chain as (
    select id, upline_id, 0 as depth from profiles where id in (select id from target_unit)
    union all
    select pr.id, pr.upline_id, c.depth + 1
    from profiles pr
    join chain c on pr.id = c.upline_id
    where c.depth < 20
  ),
  viewer_unit as (
    select p_viewer as id
    union
    select household_id from profiles where id = p_viewer and household_id is not null
    union
    select id from profiles where household_id = p_viewer
  )
  select exists (
    select 1 from chain c join viewer_unit u on u.id = c.upline_id
  );
$$;

-- A one-off resource sent directly to a team member who's already
-- onboarded and active - not tied to a candidate or an onboarding
-- session, just "here's something I want you to see," any time. Keyed
-- to the recipient's own auth id rather than a household id -
-- onboarding progress (like account_number, first_name) is tracked
-- per-person even inside a linked household, so a send is to one
-- specific person, not their whole household. Only an upline (any
-- level) or admin can send one; the recipient, any upline of the
-- recipient, or an admin can see and remove it. Defined here (rather
-- than alongside the other resource tables further up) because its
-- policies call is_upline_of() directly and need it to already exist.
create table if not exists member_resources (
  id uuid primary key default gen_random_uuid(),
  recipient_id uuid not null references auth.users(id) on delete cascade,
  label text not null,
  detail text not null default '',
  url text,
  estimate text,
  sent_by uuid not null default auth.uid() references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);

alter table member_resources enable row level security;

drop policy if exists "select_recipient_or_upline_or_admin" on member_resources;
create policy "select_recipient_or_upline_or_admin" on member_resources for select using (
  recipient_id = auth.uid()
  or public.is_upline_of(auth.uid(), recipient_id)
  or public.is_app_admin()
);

drop policy if exists "insert_upline_or_admin" on member_resources;
create policy "insert_upline_or_admin" on member_resources for insert with check (
  public.is_upline_of(auth.uid(), recipient_id)
  or public.is_app_admin()
);

drop policy if exists "delete_recipient_or_upline_or_admin" on member_resources;
create policy "delete_recipient_or_upline_or_admin" on member_resources for delete using (
  recipient_id = auth.uid()
  or public.is_upline_of(auth.uid(), recipient_id)
  or public.is_app_admin()
);

alter table profiles enable row level security;

-- Visibility is intentionally symmetric along your own sponsorship line
-- only, never sideways: is_upline_of(auth.uid(), id) covers your downline
-- (any level), is_upline_of(id, auth.uid()) covers your upline (any
-- level, in sponsoring order once queried client-side) - a cousin
-- branch (someone else's downline who isn't yours, or your upline's
-- other downline who isn't you) matches neither clause and stays
-- invisible, same as before. This only affects the `profiles` row
-- itself (name, team, join date, account number) - it does not grant
-- visibility into anyone's business data (pipeline, candidates,
-- contacts, etc.), which stays governed by each table's own policy.
drop policy if exists "select_own_or_admin" on profiles;
create policy "select_own_or_admin" on profiles for select
using (
  id = auth.uid()
  or public.is_upline_of(auth.uid(), id)
  or public.is_upline_of(id, auth.uid())
  or public.is_app_admin()
);

drop policy if exists "update_own" on profiles;
create policy "update_own" on profiles for update
using (id = auth.uid())
with check (id = auth.uid());

-- Self-service spouse linking (My Profile > Linked Spouse). Looks up the
-- partner by email (profiles.email isn't otherwise readable across users)
-- and, if valid, sets the caller's own household_id — the caller's
-- shared business tables then read/write against the partner's rows.
-- Unlinking is just a normal `update profiles set household_id = null`,
-- already covered by the update_own policy above.
create or replace function public.link_spouse(p_partner_email text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  target_id uuid;
  target_household uuid;
  my_household uuid;
begin
  select id, household_id into target_id, target_household
  from profiles
  where lower(email) = lower(p_partner_email);

  if target_id is null then
    raise exception 'No account found with that email.';
  end if;

  if target_id = auth.uid() then
    raise exception 'You can''t link to your own account.';
  end if;

  if target_household is not null then
    raise exception 'That account is already linked to someone else.';
  end if;

  select household_id into my_household from profiles where id = auth.uid();
  if my_household is not null then
    raise exception 'You''re already linked to someone. Unlink first.';
  end if;

  update profiles set household_id = target_id where id = auth.uid();
end;
$$;

grant execute on function public.link_spouse(text) to authenticated;

-- household_id is only ever stored on the "deferring" side of a spouse
-- link, so there's no plain column read that answers "who's my spouse"
-- from the *other* side. This checks both directions and hands back
-- whichever id isn't the caller's own - used client-side (Team tab) to
-- fold a linked partner's own upline/downline tree into "My Tree"/"My
-- Upline", which - unlike the Members list - are built by literally
-- walking upline_id starting from one specific account, so they'd
-- otherwise still miss a partner's line even after is_upline_of's
-- household-aware widening above.
create or replace function public.get_household_partner_id()
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
    (select household_id from profiles where id = auth.uid()),
    (select id from profiles where household_id = auth.uid())
  );
$$;

grant execute on function public.get_household_partner_id() to authenticated;

-- Self-service upline linking (My Profile > My Upline). Looks up the
-- upline by their account_number and sets the caller's own upline_id —
-- read-only visibility for the upline going forward, not shared data.
-- Changing/removing your upline later is just a normal
-- `update profiles set upline_id = ...`, already covered by update_own.
create or replace function public.link_upline(p_account_number text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  target_id uuid;
begin
  select id into target_id from profiles where account_number = p_account_number;

  if target_id is null then
    raise exception 'No account found with that number.';
  end if;

  if target_id = auth.uid() then
    raise exception 'You can''t set yourself as your own upline.';
  end if;

  if public.is_upline_of(auth.uid(), target_id) then
    raise exception 'That would create a loop — they''re already in your downline.';
  end if;

  update profiles set upline_id = target_id where id = auth.uid();
end;
$$;

grant execute on function public.link_upline(text) to authenticated;

-- Admin-only equivalent of link_upline above, for reassigning someone
-- ELSE's upline (link_upline only ever changes the caller's own) - the
-- Whole Team tree's Move control (components/SponsorshipTree.tsx) is
-- how a mass-onboarded team that didn't get the sponsorship chain
-- exactly right on day one gets straightened out afterward, without
-- needing a one-off SQL script run by hand each time. p_new_upline_id
-- null moves someone to the top level (no upline). Same loop guard as
-- link_upline, just checked against p_user_id instead of auth.uid().
create or replace function public.admin_set_upline(p_user_id uuid, p_new_upline_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_app_admin() then
    raise exception 'Only an admin can move someone in the line of sponsorship.';
  end if;

  if p_new_upline_id = p_user_id then
    raise exception 'Someone can''t be their own upline.';
  end if;

  if p_new_upline_id is not null and public.is_upline_of(p_user_id, p_new_upline_id) then
    raise exception 'That would create a loop — they''re already in this person''s downline.';
  end if;

  update profiles set upline_id = p_new_upline_id where id = p_user_id;
end;
$$;

grant execute on function public.admin_set_upline(uuid, uuid) to authenticated;

-- Admin or upline (any level) can permanently delete a downline's entire
-- account — for when someone quits the business. Deletes from
-- auth.users, which cascades to profiles and every table that
-- references it (pipeline, candidates, contacts, streak, PV, sales,
-- assistant messages) via "on delete cascade". Irreversible.
create or replace function public.delete_downline_account(p_user_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_user_id = auth.uid() then
    raise exception 'Use account settings to delete your own account.';
  end if;

  if not (public.is_app_admin() or public.is_upline_of(auth.uid(), p_user_id)) then
    raise exception 'Not authorized to delete this account.';
  end if;

  delete from auth.users where id = p_user_id;
end;
$$;

grant execute on function public.delete_downline_account(uuid) to authenticated;

-- One row per time an upline/admin grants a downline member an
-- onboarding session unlock - for the Patient Teacher badge ("grant an
-- unlock to 5 different downline members"). Insert-only audit log
-- (written only by the two grant functions below, both security
-- definer, never directly by client code) - no update/delete.
create table if not exists onboarding_grants (
  id uuid primary key default gen_random_uuid(),
  granter_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  target_id uuid not null references auth.users(id) on delete cascade,
  granted_at timestamptz not null default now()
);

alter table onboarding_grants enable row level security;

drop policy if exists "onboarding_grants_select_own_or_admin" on onboarding_grants;
create policy "onboarding_grants_select_own_or_admin" on onboarding_grants for select using (
  granter_id = auth.uid()
  or public.is_app_admin()
);

-- ============================================================
-- ONBOARDING: OUT-OF-ORDER SESSION UNLOCKING
-- ============================================================
-- Supersedes the old "onboarding_unlocked_through" strictly-sequential
-- model (grant_next_onboarding_session / lock_previous_onboarding_session
-- below, now dropped) - an upline can now unlock ANY specific session,
-- not just the next one in line, for whatever circumstance calls for
-- going out of order. Session 1 is never in here - it's always
-- available from signup, same as before, just implicitly rather than
-- via a row.
--
-- profiles.onboarding_unlocked_through is KEPT and still maintained by
-- the RPCs below (as a plain count of how many of the 5 real curriculum
-- sessions are unlocked, regardless of which specific ones) - every
-- existing consumer (FEATURE_MIN_SESSION gating in lib/onboarding-gate.ts,
-- AuthGate's debug preview, the Fast Learner badge, ProfileGate's
-- "existing member, skip onboarding" path) keeps working completely
-- unchanged. This table is purely additive: which specific sessions,
-- and in what order they were unlocked, for the Classroom page's
-- display and the Team page's per-session toggle controls.
--
-- Session 6 is "Success Stories" (see success_story_videos above) -
-- its own unlockable session now, same table/RPCs, just excluded from
-- the 1-5 count that feeds onboarding_unlocked_through/FEATURE_MIN_SESSION,
-- since it isn't real curriculum.
-- Retired in favor of grant_onboarding_session/lock_onboarding_session
-- below - the old strictly-sequential "next"/"previous" actions no
-- longer make sense once any session can be unlocked out of order.
drop function if exists public.grant_next_onboarding_session(uuid);
drop function if exists public.lock_previous_onboarding_session(uuid);

create table if not exists onboarding_session_unlocks (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references profiles(id) on delete cascade,
  session_number int not null check (session_number between 2 and 6),
  unlocked_at timestamptz not null default now(),
  unique (user_id, session_number)
);

alter table onboarding_session_unlocks enable row level security;

drop policy if exists "onboarding_session_unlocks_select_own_or_upline_or_admin" on onboarding_session_unlocks;
create policy "onboarding_session_unlocks_select_own_or_upline_or_admin" on onboarding_session_unlocks for select using (
  user_id = auth.uid()
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);
-- Deliberately no insert/update/delete policy - every write goes through
-- the security-definer RPCs below, same as onboarding_grants above.

-- Unlocks one specific session (2-6) for a downline member - out of
-- order is fine, that's the whole point. Re-unlocking an already-
-- unlocked session just refreshes its unlocked_at (bumps it back to the
-- top of the Classroom list), rather than erroring. Self-callable too
-- (auth.uid() = p_user_id) for ProfileGate's "existing member, skip
-- onboarding" path, which unlocks 2-5 for the signing-up user themselves.
create or replace function public.grant_onboarding_session(p_user_id uuid, p_session_number int)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_session_number not between 2 and 6 then
    raise exception 'Session 1 is always unlocked; nothing to grant.';
  end if;

  if not (
    public.is_app_admin()
    or public.is_upline_of(auth.uid(), p_user_id)
    or auth.uid() = p_user_id
  ) then
    raise exception 'Not authorized to grant onboarding access for this account.';
  end if;

  insert into onboarding_session_unlocks (user_id, session_number)
  values (p_user_id, p_session_number)
  on conflict (user_id, session_number) do update set unlocked_at = now();

  -- Only sessions 2-5 are real curriculum - Success Stories (6) doesn't
  -- count toward the completed-onboarding count/badge/feature-gating.
  if p_session_number between 2 and 5 then
    insert into onboarding_grants (granter_id, target_id) values (auth.uid(), p_user_id);

    update profiles
    set onboarding_unlocked_through = 1 + (
          select count(*) from onboarding_session_unlocks
          where user_id = p_user_id and session_number between 2 and 5
        ),
        onboarding_completed_at = case
          when (
            select count(*) from onboarding_session_unlocks
            where user_id = p_user_id and session_number between 2 and 5
          ) >= 4 and onboarding_completed_at is null then now()
          else onboarding_completed_at
        end
    where id = p_user_id;
  end if;
end;
$$;

grant execute on function public.grant_onboarding_session(uuid, int) to authenticated;

-- Reverses grant_onboarding_session - changed your mind about having
-- unlocked something. Session 1 can't be locked (always available).
create or replace function public.lock_onboarding_session(p_user_id uuid, p_session_number int)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_session_number not between 2 and 6 then
    raise exception 'Session 1 is always unlocked; nothing to lock.';
  end if;

  if not (public.is_app_admin() or public.is_upline_of(auth.uid(), p_user_id)) then
    raise exception 'Not authorized to change onboarding access for this account.';
  end if;

  delete from onboarding_session_unlocks
  where user_id = p_user_id and session_number = p_session_number;

  if p_session_number between 2 and 5 then
    update profiles
    set onboarding_unlocked_through = 1 + (
      select count(*) from onboarding_session_unlocks
      where user_id = p_user_id and session_number between 2 and 5
    )
    where id = p_user_id;
  end if;
end;
$$;

grant execute on function public.lock_onboarding_session(uuid, int) to authenticated;

-- Jumps straight to all 5 real curriculum sessions unlocked - for
-- someone who isn't actually new, instead of unlocking one at a time.
-- Self-callable too (see grant_onboarding_session above) - ProfileGate's
-- "existing member" signup path calls this on itself. Deliberately
-- leaves Success Stories (session 6) untouched; that's still its own
-- separate unlock.
create or replace function public.grant_all_onboarding_sessions(p_user_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not (
    public.is_app_admin()
    or public.is_upline_of(auth.uid(), p_user_id)
    or auth.uid() = p_user_id
  ) then
    raise exception 'Not authorized to grant onboarding access for this account.';
  end if;

  insert into onboarding_grants (granter_id, target_id) values (auth.uid(), p_user_id);

  insert into onboarding_session_unlocks (user_id, session_number)
  select p_user_id, s
  from generate_series(2, 5) as s
  on conflict (user_id, session_number) do nothing;

  update profiles
  set onboarding_unlocked_through = 5,
      onboarding_completed_at = coalesce(onboarding_completed_at, now())
  where id = p_user_id;
end;
$$;

grant execute on function public.grant_all_onboarding_sessions(uuid) to authenticated;

-- One-time backfill: onboarding_session_unlocks didn't exist before this
-- feature - anyone who was already unlocked past Session 1 under the old
-- onboarding_unlocked_through-only model has no rows here yet, and the
-- Classroom/[session] pages now read this table as the sole source of
-- truth for which sessions are unlocked. Without this, every previously-
-- unlocked member would suddenly see every session as locked. Spaces the
-- backfilled unlocked_at timestamps by session number (5 most recent,
-- down to 2 least recent) so the Classroom page's "most recently
-- unlocked first" ordering still lines up with the old sequential order
-- these were actually unlocked in.
insert into onboarding_session_unlocks (user_id, session_number, unlocked_at)
select id, s, now() - (5 - s) * interval '1 second'
from profiles
cross join generate_series(2, least(onboarding_unlocked_through, 5)) as s
where onboarding_unlocked_through >= 2
on conflict (user_id, session_number) do nothing;

-- Second half of the same backfill: Success Stories (session 6) used to
-- auto-unlock once someone finished all 5 real sessions (the old tab-
-- toggle version of this feature), but it's now its own explicit grant
-- like every other session - see grant_onboarding_session above, which
-- deliberately leaves session 6 untouched even when granting all 5 real
-- sessions at once. Without this, everyone who had already "graduated"
-- under the old auto-unlock rule would lose access to Success Stories
-- until an upline manually re-granted it to each of them one at a time.
insert into onboarding_session_unlocks (user_id, session_number, unlocked_at)
select id, 6, now()
from profiles
where onboarding_unlocked_through >= 5
on conflict (user_id, session_number) do nothing;

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (id, email, account_number)
  values (new.id, new.email, public.generate_account_number())
  on conflict (id) do nothing;

  -- Standing company-wide events (see section 15, COMPANY EVENTS) are a
  -- recurring rule, not a one-time backfill - anyone who signs up after
  -- an event was added still gets it on their calendar automatically, as
  -- long as it hasn't already passed.
  insert into public.calendar_events (user_id, creator_id, title, notes, event_at, scope)
  select new.id, coalesce(ce.created_by, new.id), ce.title, ce.notes, ce.event_at, 'downline'
  from public.company_events ce
  where ce.event_at >= now();

  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

insert into public.profiles (id, email)
select id, email from auth.users
on conflict (id) do nothing;

-- Self-heal for an auth account with no matching profiles row (the
-- trigger above failing partway, or any other edge case that skips the
-- insert) - AuthGate calls this if its profile select comes back with
-- zero rows, so a broken account isn't a permanent dead end. Same insert
-- handle_new_user() does, just callable directly by the affected user
-- instead of only running at signup time.
create or replace function public.ensure_profile()
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (id, email, account_number)
  select u.id, u.email, public.generate_account_number()
  from auth.users u
  where u.id = auth.uid()
  on conflict (id) do nothing;
end;
$$;

grant execute on function public.ensure_profile() to authenticated;

-- ============================================================
-- 5b. PROFILE PHOTOS (STORAGE)
-- A public bucket for profile photos — public so teammates can view
-- each other's photo on the Leaderboard/profile page without a signed
-- URL, but uploads are restricted to a user's own folder
-- (avatars/<user_id>/...).
-- ============================================================
insert into storage.buckets (id, name, public)
values ('avatars', 'avatars', true)
on conflict (id) do nothing;

-- Cover photo: a wide banner shown above the avatar on My Profile/public
-- profile, separate from the round avatar photo. Reuses the avatars
-- bucket/policies above rather than a second bucket - it's still just
-- one more file in the same per-user folder (avatars/<user_id>/cover.*),
-- so the existing public-read/insert-own/update-own/delete-own policies
-- already cover it with no changes.
alter table profiles add column if not exists cover_photo_url text;

drop policy if exists "avatars_public_read" on storage.objects;
create policy "avatars_public_read" on storage.objects for select
using (bucket_id = 'avatars');

drop policy if exists "avatars_insert_own" on storage.objects;
create policy "avatars_insert_own" on storage.objects for insert
with check (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists "avatars_update_own" on storage.objects;
create policy "avatars_update_own" on storage.objects for update
using (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists "avatars_delete_own" on storage.objects;
create policy "avatars_delete_own" on storage.objects for delete
using (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text);

-- Current Core Run Streak length (consecutive qualifying days, counting
-- back from today or yesterday if today isn't done yet) — same logic as
-- the client-side streak calculation, just server-side so it can be
-- surfaced on a public profile. Security definer since streak_days is
-- otherwise only visible to the owner, their upline, or an admin.
-- Dropped first since the old (uuid) signature and the new (uuid, date)
-- one aren't the same function to `create or replace` - Postgres would
-- otherwise leave the old 1-arg version around as a separate overload,
-- and every existing 1-arg call site below would keep silently hitting
-- the unfixed one instead of resolving to this one's default argument.
drop function if exists public.get_current_streak(uuid);

-- p_as_of_day defaults to current_date (Postgres session timezone, UTC
-- on Supabase) so every existing 1-arg call site elsewhere in this file
-- (badges, leaderboard, get_public_profile, etc.) keeps working
-- unchanged. But the app's own "today" is always the browser's LOCAL
-- calendar day (lib/dates.ts's getToday(), the same day streak_days
-- rows themselves get logged against and computeStreakAsOf on the Core
-- Run Streak page uses) - for anyone west of UTC, the two disagree for
-- several hours every evening (Postgres has already rolled to
-- "tomorrow" while the user's calendar day hasn't), during which this
-- function would look at the wrong two days and could report the
-- streak as broken/0 when the Streak page correctly still shows it
-- intact. Every client call site now passes p_as_of_day explicitly as
-- getToday() to avoid that window entirely.
create or replace function public.get_current_streak(p_user_id uuid, p_as_of_day date default current_date)
returns int
language sql
stable
security definer
set search_path = public
as $$
  with recursive start_day as (
    select case when exists (
      select 1 from streak_days sd
      where sd.user_id = p_user_id and sd.day = p_as_of_day
        and (sd.read and sd.listen and sd.daily_update and sd.story_share or sd.off_day)
    ) then p_as_of_day else p_as_of_day - 1 end as day
  ),
  w(day, ok, n) as (
    select
      s.day,
      exists (
        select 1 from streak_days sd
        where sd.user_id = p_user_id and sd.day = s.day
          and (sd.read and sd.listen and sd.daily_update and sd.story_share or sd.off_day)
      ),
      0
    from start_day s
    union all
    select
      w.day - 1,
      exists (
        select 1 from streak_days sd
        where sd.user_id = p_user_id and sd.day = w.day - 1
          and (sd.read and sd.listen and sd.daily_update and sd.story_share or sd.off_day)
      ),
      w.n + 1
    from w
    where w.ok and w.n < 3650
  )
  select coalesce(count(*) filter (where ok), 0)::int from w;
$$;

grant execute on function public.get_current_streak(uuid, date) to authenticated;

-- Longest Core Run Streak ever hit (gaps-and-islands over qualifying
-- days) — this is what milestone badges (1 week, 30/90 days, etc.) are
-- based on, so a badge earned once stays earned even after a streak
-- later resets.
create or replace function public.get_longest_streak(p_user_id uuid)
returns int
language sql
stable
security definer
set search_path = public
as $$
  with qualifying as (
    select day from streak_days
    where user_id = p_user_id
      and (read and listen and daily_update and story_share or off_day)
  ),
  islands as (
    select day - (row_number() over (order by day))::int * interval '1 day' as grp
    from qualifying
  )
  select coalesce(max(cnt), 0)::int
  from (select count(*) as cnt from islands group by grp) t;
$$;

grant execute on function public.get_longest_streak(uuid) to authenticated;

-- One-word status for the sticky Core Run nav chip (BottomNav, every tab)
-- - the same "today qualifies / off day / grace-period at-risk" logic
-- app/streak/page.tsx already computes client-side for its own "Current
-- Streak" card and at-risk banner, condensed into a single RPC so the
-- nav doesn't need to fetch/replay someone's whole streak_days history
-- just to show one dot. Always the caller's own status - Core Run Streak
-- is personal, never household-shared (see profiles.household_id notes).
-- 'at_risk' specifically means: neither today nor yesterday is logged
-- yet, but a real streak was still intact as of the day before yesterday
-- - exactly the narrow, easy-to-miss gap streakAtRisk's banner flags,
-- not just "haven't done today yet" (that's 'pending', no urgency, still
-- all day left).
--
-- Dropped first since the old 0-arg signature and the new 1-arg one
-- aren't the same function to `create or replace` (same reasoning as
-- get_current_streak just above) - without this, AuthGate's call would
-- keep silently hitting the old, unfixed 0-arg overload.
drop function if exists public.get_core_run_status();

-- p_as_of_day defaults to current_date (Postgres session timezone, UTC
-- on Supabase) for the same reason get_current_streak's does above -
-- AuthGate.tsx passes the browser's local getToday() explicitly so this
-- doesn't disagree with the Core Run Streak page's own local-date-based
-- computeStreakAsOf for several hours every evening for anyone west of
-- UTC (this is what was showing "0-day streak - At risk" on Home while
-- the Streak page correctly showed the real, unbroken streak).
create or replace function public.get_core_run_status(p_as_of_day date default current_date)
returns text
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_today_off boolean;
  v_today_ok boolean;
  v_yesterday_ok boolean;
  v_prior_streak int;
begin
  select off_day, coalesce(read and listen and daily_update and story_share, false)
    into v_today_off, v_today_ok
  from streak_days where user_id = auth.uid() and day = p_as_of_day;

  if coalesce(v_today_off, false) then
    return 'off_day';
  end if;
  if coalesce(v_today_ok, false) then
    return 'done';
  end if;

  select coalesce(read and listen and daily_update and story_share or off_day, false)
    into v_yesterday_ok
  from streak_days where user_id = auth.uid() and day = p_as_of_day - 1;

  if coalesce(v_yesterday_ok, false) then
    return 'pending';
  end if;

  with recursive w(day, ok, n) as (
    select (p_as_of_day - 2) as day,
      exists (
        select 1 from streak_days sd
        where sd.user_id = auth.uid() and sd.day = p_as_of_day - 2
          and (sd.read and sd.listen and sd.daily_update and sd.story_share or sd.off_day)
      ),
      0
    union all
    select w.day - 1,
      exists (
        select 1 from streak_days sd
        where sd.user_id = auth.uid() and sd.day = w.day - 1
          and (sd.read and sd.listen and sd.daily_update and sd.story_share or sd.off_day)
      ),
      w.n + 1
    from w
    where w.ok and w.n < 3650
  )
  select coalesce(count(*) filter (where ok), 0) into v_prior_streak from w;

  if v_prior_streak > 0 then
    return 'at_risk';
  end if;

  return 'pending';
end;
$$;

grant execute on function public.get_core_run_status(date) to authenticated;

-- Public-safe profile view for the "tap a name on the Leaderboard" page.
-- Security definer so it can read any profile row, but only ever returns
-- the fields meant to be shared — never email or anything private.
-- Also surfaces what they're currently reading/listening to and their
-- Core Run Streak, pulled live from streak_days (still never exposes
-- their full day-by-day history, just the latest entry + two counts).
drop function if exists public.get_public_profile(uuid);

create or replace function public.get_public_profile(p_user_id uuid)
returns table (
  first_name text,
  last_name text,
  team text,
  photo_url text,
  cover_photo_url text,
  hometown text,
  background text,
  favorite_audio_1 text,
  favorite_audio_2 text,
  favorite_audio_3 text,
  favorite_book_1 text,
  favorite_book_2 text,
  favorite_book_3 text,
  team_impact text,
  current_streak int,
  longest_streak int,
  last_read_what text,
  last_read_amount text,
  last_listen_what text,
  last_listen_count int
)
language sql
stable
security definer
set search_path = public
as $$
  select
    pr.first_name, pr.last_name, pr.team, pr.photo_url, pr.cover_photo_url, pr.hometown, pr.background,
    pr.favorite_audio_1, pr.favorite_audio_2, pr.favorite_audio_3,
    pr.favorite_book_1, pr.favorite_book_2, pr.favorite_book_3, pr.team_impact,
    public.get_current_streak(p_user_id),
    public.get_longest_streak(p_user_id),
    (select sd.read_what from streak_days sd
      where sd.user_id = p_user_id and sd.read_amount <> ''
      order by sd.day desc limit 1),
    (select sd.read_amount from streak_days sd
      where sd.user_id = p_user_id and sd.read_amount <> ''
      order by sd.day desc limit 1),
    (select sd.listen_what from streak_days sd
      where sd.user_id = p_user_id and sd.listen_count > 0
      order by sd.day desc limit 1),
    (select sd.listen_count from streak_days sd
      where sd.user_id = p_user_id and sd.listen_count > 0
      order by sd.day desc limit 1)
  from profiles pr
  where pr.id = p_user_id;
$$;

grant execute on function public.get_public_profile(uuid) to authenticated;

-- Company-wide name search for the Search tab's "People" results -
-- previously Search only ever queried candidates/contacts scoped to the
-- caller's own downline, so there was no way to find a teammate outside
-- your own up/downline chain at all, even though get_public_profile
-- already lets anyone view anyone's public profile once you have their
-- id. Security definer for the same reason: bypasses profiles' narrower
-- select policy on purpose, but only ever returns name/team/photo - never
-- email, account_number, or anything a downline-only viewer couldn't
-- already see on the Leaderboard. No internal authorization check, same
-- as get_public_profile/get_public_badges.
create or replace function public.search_profiles_by_name(p_query text)
returns table (
  user_id uuid,
  first_name text,
  last_name text,
  team text,
  photo_url text
)
language sql
stable
security definer
set search_path = public
as $$
  select id, first_name, last_name, team, photo_url
  from profiles
  where length(trim(p_query)) >= 2
    and (first_name || ' ' || last_name) ilike '%' || trim(p_query) || '%'
  order by first_name, last_name
  limit 8;
$$;

grant execute on function public.search_profiles_by_name(text) to authenticated;

-- Members who signed up today, for a "new to the team" spotlight on the
-- Leaderboard's Daily tab only - visible to everyone (not just
-- admin/upline), same as everything else there. Only surfaces name +
-- team, and only once they've completed the name/team profile gate.
-- Was a rolling 14-day window; narrowed to just their signup day so the
-- spotlight naturally disappears the next day instead of lingering.
drop function if exists public.get_new_members(int);

create or replace function public.get_new_members()
returns table (
  user_id uuid,
  first_name text,
  last_name text,
  team text,
  created_at timestamptz
)
language sql
stable
security definer
set search_path = public
as $$
  select id, first_name, last_name, team, created_at
  from profiles
  where created_at::date = current_date
    and first_name is not null
    and team is not null
  order by created_at desc;
$$;

grant execute on function public.get_new_members() to authenticated;

-- Recent Core Run Streak milestone hits (1 week, 30/90 days, 6 months, 1
-- year — must match STREAK_MILESTONES in lib/constants.ts), for a
-- "just hit it!" spotlight on the Leaderboard. A user matches while
-- their current streak is within 2 days of crossing a threshold, so it
-- naturally shows for a few days around the moment they hit it without
-- needing to store a separate "reached_at" date anywhere.
create or replace function public.get_recent_milestones()
returns table (
  user_id uuid,
  first_name text,
  last_name text,
  team text,
  milestone_days int,
  current_streak int
)
language sql
stable
security definer
set search_path = public
as $$
  with streaks as (
    select p.id, p.first_name, p.last_name, p.team, public.get_current_streak(p.id) as streak
    from profiles p
    where p.team is not null
  )
  select s.id, s.first_name, s.last_name, s.team, t.d, s.streak
  from streaks s
  cross join unnest(array[7, 30, 90, 182, 365]) as t(d)
  where s.streak >= t.d and s.streak <= t.d + 2
  order by s.streak desc;
$$;

grant execute on function public.get_recent_milestones() to authenticated;

-- ============================================================
-- 6. ASSISTANT CHAT HISTORY
-- One row per chat message with the Angle Team AI Assistant, per user.
-- ============================================================
create table if not exists assistant_messages (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  role text not null check (role in ('user', 'assistant')),
  content text not null,
  image_data text,
  created_at timestamptz not null default now()
);

-- Additive: lets a re-run of this section pick up image_data on a table
-- that already existed before screenshot support was added.
alter table assistant_messages add column if not exists image_data text;

-- ============================================================
-- 6b. CALL RATINGS
-- A rep pastes a QI1/QI2/FU1/FU2/Questionnaire call transcript and the
-- Assistant rates it against that stage's vetting rubric. Readable by the
-- rep's upline (any level) or admin, same as assistant_messages above, so
-- an upline gets a "folder" of their downline's ratings on the Team page.
-- ============================================================
create table if not exists call_ratings (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  call_type text not null default 'QI1' check (call_type in ('QI1', 'QI2', 'FU1', 'FU2', 'Questionnaire')),
  candidate_id uuid references candidates(id) on delete set null,
  candidate_name text not null default '',
  transcript text not null,
  analysis text not null,
  overall_score numeric,
  created_at timestamptz not null default now()
);

-- Additive: lets a re-run of this section pick up candidate_id on a
-- call_ratings table that already existed before candidate linking (and
-- therefore cross-meeting memory) was added.
alter table call_ratings add column if not exists candidate_id uuid references candidates(id) on delete set null;

-- Additive: widens the call_type check for a call_ratings table that
-- already existed when only QI1/QI2 were supported.
alter table call_ratings drop constraint if exists call_ratings_call_type_check;
alter table call_ratings add constraint call_ratings_call_type_check
  check (call_type in ('QI1', 'QI2', 'FU1', 'FU2', 'Questionnaire'));

-- ============================================================
-- 6c. ASSISTANT RATE LIMITING
-- One row per /api/assistant call, written by the route itself via the
-- service-role client (lib/supabaseAdmin.ts) before it ever calls the
-- Anthropic API - so the count can't be dodged by hitting the endpoint
-- directly instead of going through the chat UI (which separately, and
-- only afterward, writes the actual message into assistant_messages).
-- Deliberately no RLS policies: nobody but the server should be able to
-- see or reset their own call count.
-- ============================================================
create table if not exists assistant_api_calls (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);

create index if not exists assistant_api_calls_user_created_idx
  on assistant_api_calls(user_id, created_at desc);

alter table assistant_api_calls enable row level security;

-- ============================================================
-- 6B. TEAM ROOTS (sponsorship-line team grouping)
-- profiles.team is self-picked at signup, which turned out unreliable -
-- people pick the wrong name (e.g. picking "Angle Team" when they're
-- actually sponsored under a specific leader's own sub-team), so the
-- Team tab's rosters/tallies didn't match reality. This is the fix: each
-- team can have a designated root account, and effective_team() below
-- walks a person's actual upline_id chain to find the closest one they
-- trace back to - the real sponsorship line becomes the source of truth
-- for team grouping instead of a dropdown someone filled in once.
-- profiles.team itself is untouched and still stays the fallback for any
-- team with no root configured yet (or anyone who doesn't trace back to
-- any configured root), so this only ever narrows/corrects grouping, it
-- never regresses a team that hasn't been set up here yet.
-- ============================================================
create table if not exists team_roots (
  team text primary key,
  root_user_id uuid not null references profiles(id) on delete cascade,
  updated_at timestamptz not null default now()
);
alter table team_roots drop constraint if exists team_roots_team_check;
alter table team_roots add constraint team_roots_team_check check (
  team in ('Angle Team', 'AA2 Team', 'Tucker Team', 'Scheerer Team', 'Abbott Team', 'Jones Team')
);

alter table team_roots enable row level security;
drop policy if exists "team_roots_select_all" on team_roots;
create policy "team_roots_select_all" on team_roots for select using (true);
drop policy if exists "team_roots_write_admin" on team_roots;
create policy "team_roots_write_admin" on team_roots for all using (public.is_app_admin()) with check (public.is_app_admin());

-- Closest configured root wins (smallest depth), so a narrower sub-team
-- correctly carves itself out of a broader parent team's roster instead
-- of both matching and the row order picking an arbitrary winner - e.g.
-- if Angle Team's root is upline of AA2 Team's root, someone under AA2
-- still resolves to AA2, not Angle Team. Returns null (falls back to
-- profiles.team at the call site) if this person doesn't trace back to
-- any team with a root configured yet.
create or replace function public.effective_team(p_user_id uuid)
returns text
language sql
stable
security definer
set search_path = public
as $$
  with recursive chain as (
    select id, upline_id, 0 as depth from profiles where id = p_user_id
    union all
    select pr.id, pr.upline_id, c.depth + 1
    from profiles pr
    join chain c on pr.id = c.upline_id
    where c.depth < 20
  )
  select tr.team
  from chain c
  join team_roots tr on tr.root_user_id = c.id
  order by c.depth asc
  limit 1
$$;

grant execute on function public.effective_team(uuid) to authenticated;

-- Seeds the one root confirmed so far: Adam Angle's own downline (his
-- full My Tree, not just direct recruits) is AA2 Team. The other 5 teams
-- stay on the profiles.team fallback until their roots are known.
insert into team_roots (team, root_user_id)
select 'AA2 Team', id from profiles where email = 'adamangle@icloud.com'
on conflict (team) do update set root_user_id = excluded.root_user_id, updated_at = now();

-- ============================================================
-- 7. TEAM PIPELINE TOTALS & LEADERBOARD
-- Every member's individual pipeline_periods row stays private via RLS
-- (below). These two functions are the only way to see across members:
-- both are SECURITY DEFINER so they can read every row, but each only
-- ever returns an aggregate or a name + QI1 count — never a member's
-- full private stage breakdown. Both are callable by any signed-in
-- user, since the Leaderboard is visible to the whole team.
-- ============================================================
-- Return columns changed (added conversations/story_shares) - create or
-- replace can't change those, so the old signature has to go first.
drop function if exists public.get_team_pipeline_totals(text, date);

create function public.get_team_pipeline_totals(
  p_period_type text,
  p_period_start date
)
returns table (
  team text,
  member_count int,
  conversations int,
  story_shares int,
  questions int,
  yeses int,
  qi1 int,
  qi2 int,
  is1 int,
  fu1 int,
  is2 int,
  fu2 int,
  questionnaire int,
  launches int
)
language sql
stable
security definer
set search_path = public
as $$
  -- pipeline_periods is household-shared - a linked pair has exactly one
  -- real row, stored under whichever partner is NOT the "deferring" side
  -- (household_id null; see the ownerId = household_id ?? id convention
  -- used everywhere else in the app). Joining pipeline_periods straight
  -- on pr.id (the old version of this function) silently dropped an
  -- entire household's numbers whenever the deferring partner happened
  -- to be the one this query was looking at - the owner's real row never
  -- got matched to that row at all. Fixed below by resolving to exactly
  -- one row per household (owner_id), so a shared row is never missed
  -- *or* double-counted by both partners independently matching it.
  with resolved as (
    select
      pr.id,
      coalesce(pr.household_id, pr.id) as owner_id,
      coalesce(public.effective_team(pr.id), pr.team) as team
    from profiles pr
  ),
  members_by_owner as (
    -- One row per household. Prefers a partner whose own resolution is
    -- non-null (covers a deferring partner - like an admin whose real
    -- pipeline data is filed under their spouse's account - who still
    -- independently traces to a team via their own upline_id even
    -- though the owner they defer to doesn't); ties (both non-null, e.g.
    -- an ordinary couple who both trace to the same team) break toward
    -- the actual data owner, though the value is identical either way.
    select distinct on (owner_id)
      owner_id,
      team
    from resolved
    order by owner_id, (team is not null) desc, (id = owner_id) desc
  )
  select
    m.team,
    count(distinct m.owner_id)::int as member_count,
    coalesce(sum(pp.conversations), 0)::int as conversations,
    coalesce(sum(pp.story_shares), 0)::int as story_shares,
    coalesce(sum(pp.questions), 0)::int as questions,
    coalesce(sum(pp.yeses), 0)::int as yeses,
    coalesce(sum(pp.qi1), 0)::int as qi1,
    coalesce(sum(pp.qi2), 0)::int as qi2,
    coalesce(sum(pp.is1), 0)::int as is1,
    coalesce(sum(pp.fu1), 0)::int as fu1,
    coalesce(sum(pp.is2), 0)::int as is2,
    coalesce(sum(pp.fu2), 0)::int as fu2,
    coalesce(sum(pp.questionnaire), 0)::int as questionnaire,
    coalesce(sum(pp.launches), 0)::int as launches
  from members_by_owner m
  left join pipeline_periods pp
    on pp.user_id = m.owner_id
   and pp.period_type = p_period_type
   and pp.period_start = p_period_start
  where m.team is not null
  group by m.team;
$$;

grant execute on function public.get_team_pipeline_totals(text, date) to authenticated;

-- Superseded by get_individual_leaders below (recognizes every category,
-- not just QI1).
drop function if exists public.get_qi1_leaderboard(text, date, int);

-- Individual leader(s) per category (every pipeline stage except
-- questions), for the given period. Ties are all returned rather than
-- picking an arbitrary winner.
create or replace function public.get_individual_leaders(
  p_period_type text,
  p_period_start date
)
returns table (
  category text,
  first_name text,
  last_name text,
  team text,
  value int,
  user_id uuid,
  partner_user_id uuid,
  partner_first_name text,
  partner_last_name text
)
language sql
stable
security definer
set search_path = public
as $$
  with periods as (
    select pp.*, pr.first_name, pr.last_name, coalesce(public.effective_team(pr.id), pr.team) as team,
           partner.id as partner_user_id,
           partner.first_name as partner_first_name,
           partner.last_name as partner_last_name
    from pipeline_periods pp
    join profiles pr on pr.id = pp.user_id
    left join profiles partner on partner.household_id = pr.id
    where pp.period_type = p_period_type
      and pp.period_start = p_period_start
  ),
  maxes as (
    select
      max(yeses) as yeses,
      max(qi1) as qi1,
      max(qi2) as qi2,
      max(is1) as is1,
      max(fu1) as fu1,
      max(is2) as is2,
      max(fu2) as fu2,
      max(questionnaire) as questionnaire,
      max(launches) as launches
    from periods
  )
  select 'yeses', p.first_name, p.last_name, p.team, p.yeses, p.user_id, p.partner_user_id, p.partner_first_name, p.partner_last_name
  from periods p, maxes m where p.yeses = m.yeses and m.yeses > 0
  union all
  select 'qi1', p.first_name, p.last_name, p.team, p.qi1, p.user_id, p.partner_user_id, p.partner_first_name, p.partner_last_name
  from periods p, maxes m where p.qi1 = m.qi1 and m.qi1 > 0
  union all
  select 'qi2', p.first_name, p.last_name, p.team, p.qi2, p.user_id, p.partner_user_id, p.partner_first_name, p.partner_last_name
  from periods p, maxes m where p.qi2 = m.qi2 and m.qi2 > 0
  union all
  select 'is1', p.first_name, p.last_name, p.team, p.is1, p.user_id, p.partner_user_id, p.partner_first_name, p.partner_last_name
  from periods p, maxes m where p.is1 = m.is1 and m.is1 > 0
  union all
  select 'fu1', p.first_name, p.last_name, p.team, p.fu1, p.user_id, p.partner_user_id, p.partner_first_name, p.partner_last_name
  from periods p, maxes m where p.fu1 = m.fu1 and m.fu1 > 0
  union all
  select 'is2', p.first_name, p.last_name, p.team, p.is2, p.user_id, p.partner_user_id, p.partner_first_name, p.partner_last_name
  from periods p, maxes m where p.is2 = m.is2 and m.is2 > 0
  union all
  select 'fu2', p.first_name, p.last_name, p.team, p.fu2, p.user_id, p.partner_user_id, p.partner_first_name, p.partner_last_name
  from periods p, maxes m where p.fu2 = m.fu2 and m.fu2 > 0
  union all
  select 'questionnaire', p.first_name, p.last_name, p.team, p.questionnaire, p.user_id, p.partner_user_id, p.partner_first_name, p.partner_last_name
  from periods p, maxes m where p.questionnaire = m.questionnaire and m.questionnaire > 0
  union all
  select 'launches', p.first_name, p.last_name, p.team, p.launches, p.user_id, p.partner_user_id, p.partner_first_name, p.partner_last_name
  from periods p, maxes m where p.launches = m.launches and m.launches > 0;
$$;

grant execute on function public.get_individual_leaders(text, date) to authenticated;

-- Everyone currently on a Core Run Streak (all 4 activities, every day,
-- ending today or yesterday) and how many consecutive days it's been.
--
-- p_as_of_day defaults to current_date (Postgres/UTC) for any old call
-- site, but the client now always passes getToday() explicitly - same
-- fix, same reasoning, as get_current_streak's own p_as_of_day above.
-- Without it, "today or yesterday" was measured in the SERVER's UTC day,
-- not the browser's local one: anyone west of UTC who simply hadn't
-- logged their (still-in-progress) local today yet would silently
-- vanish from this leaderboard every evening, because Postgres's UTC
-- "yesterday" had already rolled onto their local today - leaving their
-- actual, still-completed local yesterday unchecked entirely, not just
-- unrewarded.
drop function if exists public.get_streak_leaderboard();
create or replace function public.get_streak_leaderboard(p_as_of_day date default current_date)
returns table (
  first_name text,
  last_name text,
  team text,
  streak_days int,
  user_id uuid
)
language sql
stable
security definer
set search_path = public
as $$
  with recursive qualifying as (
    select user_id, day
    from streak_days
    where (read and listen and daily_update and story_share or off_day)
  ),
  walk(user_id, day, streak_days) as (
    select q.user_id, q.day, 1
    from qualifying q
    where q.day = p_as_of_day or q.day = p_as_of_day - 1
    union all
    select w.user_id, q.day, w.streak_days + 1
    from walk w
    join qualifying q on q.user_id = w.user_id and q.day = w.day - 1
  ),
  best_per_user as (
    select user_id, max(streak_days) as streak_days
    from walk
    group by user_id
  )
  select pr.first_name, pr.last_name, pr.team, b.streak_days::int, pr.id
  from best_per_user b
  join profiles pr on pr.id = b.user_id
  order by b.streak_days desc;
$$;

grant execute on function public.get_streak_leaderboard(date) to authenticated;

-- Everyone at Core 300 (300+ personal circle PV) for the given month,
-- ranked by PV.
create or replace function public.get_core300_leaderboard(
  p_period_start date
)
returns table (
  first_name text,
  last_name text,
  team text,
  pv int,
  user_id uuid,
  partner_user_id uuid,
  partner_first_name text,
  partner_last_name text
)
language sql
stable
security definer
set search_path = public
as $$
  select pr.first_name, pr.last_name, pr.team, mp.pv, pr.id,
         partner.id, partner.first_name, partner.last_name
  from monthly_pv mp
  join profiles pr on pr.id = mp.user_id
  left join profiles partner on partner.household_id = pr.id
  where mp.period_start = p_period_start
    and mp.pv >= 300
  order by mp.pv desc;
$$;

grant execute on function public.get_core300_leaderboard(date) to authenticated;

-- Everyone at 150+ personal circle PV but not yet at Core 300, for the
-- given month, ranked by PV - the "getting there" tier shown between
-- Core 300 and Day 1 Ditto on the Leaderboard's Volume tab.
create or replace function public.get_pv150_leaderboard(
  p_period_start date
)
returns table (
  first_name text,
  last_name text,
  team text,
  pv int,
  user_id uuid,
  partner_user_id uuid,
  partner_first_name text,
  partner_last_name text
)
language sql
stable
security definer
set search_path = public
as $$
  select pr.first_name, pr.last_name, pr.team, mp.pv, pr.id,
         partner.id, partner.first_name, partner.last_name
  from monthly_pv mp
  join profiles pr on pr.id = mp.user_id
  left join profiles partner on partner.household_id = pr.id
  where mp.period_start = p_period_start
    and mp.pv >= 150
    and mp.pv < 300
  order by mp.pv desc;
$$;

grant execute on function public.get_pv150_leaderboard(date) to authenticated;

-- Everyone currently running 5+ active candidates through the roadmap
-- (not launched, not filtered out, and a QI1 has actually been booked —
-- current_step >= 1), ranked by how many.
create or replace function public.get_active_candidates_leaderboard()
returns table (
  first_name text,
  last_name text,
  team text,
  active_count int,
  user_id uuid,
  partner_user_id uuid,
  partner_first_name text,
  partner_last_name text
)
language sql
stable
security definer
set search_path = public
as $$
  select pr.first_name, pr.last_name, pr.team, cc.active_count, pr.id,
         partner.id, partner.first_name, partner.last_name
  from (
    select user_id, count(*)::int as active_count
    from candidates
    where launched = false and filtered_out = false and current_step >= 1
    group by user_id
    having count(*) >= 5
  ) cc
  join profiles pr on pr.id = cc.user_id
  left join profiles partner on partner.household_id = pr.id
  order by cc.active_count desc;
$$;

grant execute on function public.get_active_candidates_leaderboard() to authenticated;

-- Powers the Today dashboard's "My Active Pipeline" / "Downline Active"
-- pills - same "active" definition as the leaderboard above (not
-- launched, not filtered out, a QI1 has actually been booked). My own
-- count resolves through the household owner (candidates are
-- household-shared); the downline count sums every downline member's own
-- candidates via is_upline_of, same "your personal sponsorship chain"
-- meaning as the Team tab's My Tree (not "whole company", even for an
-- admin).
create or replace function public.get_my_active_pipeline_summary()
returns table (
  my_active_count int,
  downline_active_count int
)
language sql
stable
security definer
set search_path = public
as $$
  select
    (
      select count(*)::int
      from candidates c
      where c.user_id = coalesce((select household_id from profiles where id = auth.uid()), auth.uid())
        and c.launched = false and c.filtered_out = false and c.current_step >= 1
    ) as my_active_count,
    (
      select count(*)::int
      from candidates c
      join profiles pr on pr.id = c.user_id
      where public.is_upline_of(auth.uid(), pr.id)
        and c.launched = false and c.filtered_out = false and c.current_step >= 1
    ) as downline_active_count;
$$;

grant execute on function public.get_my_active_pipeline_summary() to authenticated;

-- Atomically flips the notified_5plus_pipeline latch and reports whether
-- *this* call is the one that just crossed the threshold - the caller
-- (app/pipeline/page.tsx, after any mutation that could change the active
-- count) only sends the "downline hit 5+ pipeline" push when this
-- returns true, so the notification fires once per crossing rather than
-- once per page load. Resolves through the household owner, same as
-- get_my_active_pipeline_summary, so either spouse's login can trip it.
create or replace function public.try_claim_pipeline_threshold_notification()
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_owner uuid := coalesce((select household_id from profiles where id = auth.uid()), auth.uid());
  v_count int;
  v_already boolean;
begin
  select count(*)::int into v_count
  from candidates
  where user_id = v_owner and launched = false and filtered_out = false and current_step >= 1;

  select notified_5plus_pipeline into v_already from profiles where id = v_owner;

  if v_count >= 5 and not coalesce(v_already, false) then
    update profiles set notified_5plus_pipeline = true where id = v_owner;
    return true;
  elsif v_count < 5 and coalesce(v_already, false) then
    update profiles set notified_5plus_pipeline = false where id = v_owner;
    return false;
  else
    return false;
  end if;
end;
$$;

grant execute on function public.try_claim_pipeline_threshold_notification() to authenticated;

-- Detail lists behind the two pills above - tapping one shows exactly
-- the candidates that make up that count. Kept as their own functions
-- (rather than reusing plain RLS-scoped table selects) so the list
-- always matches the summary count exactly, including for an admin,
-- where a plain "select * from candidates" would return literally
-- everyone (is_app_admin() bypass) instead of just the admin's own
-- sponsorship chain.
create or replace function public.get_my_active_candidates()
returns table (
  id uuid,
  name text,
  current_step int,
  connected_date date
)
language sql
stable
security definer
set search_path = public
as $$
  select c.id, c.name, c.current_step, c.connected_date
  from candidates c
  where c.user_id = coalesce((select household_id from profiles where id = auth.uid()), auth.uid())
    and c.launched = false and c.filtered_out = false and c.current_step >= 1
  order by c.current_step desc, c.connected_date asc;
$$;

grant execute on function public.get_my_active_candidates() to authenticated;

create or replace function public.get_downline_active_candidates()
returns table (
  id uuid,
  name text,
  current_step int,
  connected_date date,
  rep_first_name text,
  rep_last_name text,
  rep_team text
)
language sql
stable
security definer
set search_path = public
as $$
  select c.id, c.name, c.current_step, c.connected_date,
         pr.first_name, pr.last_name, pr.team
  from candidates c
  join profiles pr on pr.id = c.user_id
  where public.is_upline_of(auth.uid(), pr.id)
    and c.launched = false and c.filtered_out = false and c.current_step >= 1
  order by pr.first_name, pr.last_name, c.current_step desc;
$$;

grant execute on function public.get_downline_active_candidates() to authenticated;

-- Powers the Today dashboard's "Downline Today" numbers on the same
-- card as your own stats - your personal sponsorship chain's pipeline
-- stage counts for the given period, summed into one row (not broken
-- out per person). Same is_upline_of scoping as everything else here:
-- "your downline", not "everyone" even for an admin.
create or replace function public.get_downline_pipeline_totals(
  p_period_type text,
  p_period_start date
)
returns table (
  questions int,
  yeses int,
  qi1 int,
  qi2 int,
  is1 int,
  fu1 int,
  is2 int,
  fu2 int,
  questionnaire int,
  launches int
)
language sql
stable
security definer
set search_path = public
as $$
  select
    coalesce(sum(pp.questions), 0)::int,
    coalesce(sum(pp.yeses), 0)::int,
    coalesce(sum(pp.qi1), 0)::int,
    coalesce(sum(pp.qi2), 0)::int,
    coalesce(sum(pp.is1), 0)::int,
    coalesce(sum(pp.fu1), 0)::int,
    coalesce(sum(pp.is2), 0)::int,
    coalesce(sum(pp.fu2), 0)::int,
    coalesce(sum(pp.questionnaire), 0)::int,
    coalesce(sum(pp.launches), 0)::int
  from pipeline_periods pp
  join profiles pr on pr.id = pp.user_id
  where public.is_upline_of(auth.uid(), pr.id)
    and pp.period_type = p_period_type
    and pp.period_start = p_period_start;
$$;

grant execute on function public.get_downline_pipeline_totals(text, date) to authenticated;

-- Everyone at or above a QI1 threshold for the period (2+/week, 8+/month
-- are the rhythms we recognize), ranked highest to lowest.
create or replace function public.get_qi1_rhythm_leaderboard(
  p_period_type text,
  p_period_start date,
  p_min_qi1 int
)
returns table (
  first_name text,
  last_name text,
  team text,
  qi1 int,
  user_id uuid,
  partner_user_id uuid,
  partner_first_name text,
  partner_last_name text
)
language sql
stable
security definer
set search_path = public
as $$
  select pr.first_name, pr.last_name, pr.team, pp.qi1, pr.id,
         partner.id, partner.first_name, partner.last_name
  from pipeline_periods pp
  join profiles pr on pr.id = pp.user_id
  left join profiles partner on partner.household_id = pr.id
  where pp.period_type = p_period_type
    and pp.period_start = p_period_start
    and pp.qi1 >= p_min_qi1
  order by pp.qi1 desc;
$$;

grant execute on function public.get_qi1_rhythm_leaderboard(text, date, int) to authenticated;

-- Everyone with 100+ PV from a day-1 Ditto order for the given month,
-- ranked by that amount.
create or replace function public.get_ditto_leaderboard(
  p_period_start date
)
returns table (
  first_name text,
  last_name text,
  team text,
  day1_ditto_pv int,
  user_id uuid,
  partner_user_id uuid,
  partner_first_name text,
  partner_last_name text
)
language sql
stable
security definer
set search_path = public
as $$
  select pr.first_name, pr.last_name, pr.team, mp.day1_ditto_pv, pr.id,
         partner.id, partner.first_name, partner.last_name
  from monthly_pv mp
  join profiles pr on pr.id = mp.user_id
  left join profiles partner on partner.household_id = pr.id
  where mp.period_start = p_period_start
    and mp.day1_ditto_pv > 100
  order by mp.day1_ditto_pv desc;
$$;

grant execute on function public.get_ditto_leaderboard(date) to authenticated;

-- Superseded by get_daily_sales_feed below (per-sale feed with category,
-- instead of one aggregated total per person).
drop function if exists public.get_daily_sales_leaderboard();

-- Every individual customer sale logged since p_period_start, newest
-- first - each sale is its own "posted" row (name, categories, PV), not
-- aggregated per person, so the categories are actually meaningful per
-- row. Originally hardcoded to "today" (get_daily_sales_feed, no
-- parameter) since the Leaderboard's Volume tab only ever showed it
-- under the Daily period - now takes p_period_start so the same feed
-- also backs "This Week's Sales" (weekStart) and "This Month's Sales"
-- (monthStart), letting Volume show something relevant on every period
-- tab instead of disappearing outside Monthly/Daily.
--
-- Dropped first because its return shape changed historically (category
-- text -> categories text[]; then again to add notes/partner_* below,
-- and now again for the new parameter) - Postgres won't let create or
-- replace change an existing function's signature or return type.
drop function if exists public.get_daily_sales_feed();
drop function if exists public.get_sales_feed(date);

-- notes: the sale-detail free text already captured on the Volume page's
-- own log (customer_sales.notes) but never surfaced anywhere team-wide -
-- exposed here so the whole team can read the story behind a sale, not
-- just its PV/category tags. security definer already bypasses
-- customer_sales's per-user RLS to show every sale team-wide, so this
-- isn't a new privacy surface, just a wider column list.
-- partner_user_id/partner_first_name/partner_last_name: same
-- household-linked-spouse join used by get_qi1_rhythm_leaderboard and
-- get_ditto_leaderboard above, so a sale logged by one half of a linked
-- household renders as "both spouses" (via CoupleLink) the same way
-- those leaderboards already do, instead of looking like a solo sale.
create or replace function public.get_sales_feed(p_period_start date)
returns table (
  sale_id uuid,
  user_id uuid,
  first_name text,
  last_name text,
  team text,
  categories text[],
  amount int,
  created_at timestamptz,
  notes text,
  partner_user_id uuid,
  partner_first_name text,
  partner_last_name text
)
language sql
stable
security definer
set search_path = public
as $$
  select cs.id, pr.id, pr.first_name, pr.last_name, pr.team, cs.categories, cs.amount::int, cs.created_at,
         cs.notes, partner.id, partner.first_name, partner.last_name
  from customer_sales cs
  join profiles pr on pr.id = cs.user_id
  left join profiles partner on partner.household_id = pr.id
  where cs.created_at::date >= p_period_start
  order by cs.created_at desc;
$$;

grant execute on function public.get_sales_feed(date) to authenticated;

-- ============================================================
-- Row Level Security
--
-- Personal tables (streak_days, assistant_messages): never shared with a
-- linked spouse — Core Run Streak and assistant chat history stay
-- individual even for a linked household. They ARE visible read-only to
-- an upline (any level) or admin, same as the business tables below —
-- that's the whole point of upline linking, seeing a downline's numbers
-- AND their Assistant conversations. (calendar_events, added later in
-- this file, follows the exact same shape but gets its own explicit
-- policies there instead of joining this loop, since it's defined after
-- this point runs.)
-- ============================================================
do $$
declare
  t text;
begin
  for t in
    select unnest(array['streak_days', 'assistant_messages', 'call_ratings'])
  loop
    execute format('alter table %I enable row level security;', t);

    execute format('drop policy if exists "select_own_or_admin" on %I;', t);
    execute format(
      'create policy "select_own_or_admin" on %I for select using (user_id = auth.uid() or public.is_upline_of(auth.uid(), user_id) or public.is_app_admin());',
      t
    );

    execute format('drop policy if exists "insert_own" on %I;', t);
    execute format(
      'create policy "insert_own" on %I for insert with check (user_id = auth.uid());',
      t
    );

    execute format('drop policy if exists "update_own_or_admin" on %I;', t);
    execute format(
      'create policy "update_own_or_admin" on %I for update using (user_id = auth.uid() or public.is_app_admin()) with check (user_id = auth.uid() or public.is_app_admin());',
      t
    );

    execute format('drop policy if exists "delete_own_or_admin" on %I;', t);
    execute format(
      'create policy "delete_own_or_admin" on %I for delete using (user_id = auth.uid() or public.is_app_admin());',
      t
    );
  end loop;
end $$;

-- ============================================================
-- Household-shareable tables: contacts, PV, customer sales, and
-- candidate resource overrides are the "same business" data — a
-- user_id here can be either the caller's own id OR the id they've
-- linked to via link_spouse()
-- (household_id), so a linked pair reads/writes one shared set of rows
-- instead of two separate ones. Also readable (read-only) by an upline
-- at any level, or admin. (pipeline_periods and candidates used to be in
-- this loop too - they now get their own explicit blocks below, since an
-- upline can WRITE them, not just read them - see "Pipeline Tracker:
-- upline fill-in" and "Candidate Roadmap: upline fill-in".)
-- ============================================================
do $$
declare
  t text;
begin
  for t in
    select unnest(array[
      'contacts', 'monthly_pv', 'customer_sales',
      'candidate_resource_overrides', 'onboarding_resource_overrides'
    ])
  loop
    execute format('alter table %I enable row level security;', t);

    execute format('drop policy if exists "select_own_or_admin" on %I;', t);
    execute format(
      'create policy "select_own_or_admin" on %I for select using (user_id = auth.uid() or user_id = (select household_id from profiles where id = auth.uid()) or public.is_upline_of(auth.uid(), user_id) or public.is_app_admin());',
      t
    );

    execute format('drop policy if exists "insert_own" on %I;', t);
    execute format(
      'create policy "insert_own" on %I for insert with check (user_id = auth.uid() or user_id = (select household_id from profiles where id = auth.uid()));',
      t
    );

    execute format('drop policy if exists "update_own_or_admin" on %I;', t);
    execute format(
      'create policy "update_own_or_admin" on %I for update using (user_id = auth.uid() or user_id = (select household_id from profiles where id = auth.uid()) or public.is_app_admin()) with check (user_id = auth.uid() or user_id = (select household_id from profiles where id = auth.uid()) or public.is_app_admin());',
      t
    );

    execute format('drop policy if exists "delete_own_or_admin" on %I;', t);
    execute format(
      'create policy "delete_own_or_admin" on %I for delete using (user_id = auth.uid() or user_id = (select household_id from profiles where id = auth.uid()) or public.is_app_admin());',
      t
    );
  end loop;
end $$;

-- ============================================================
-- Pipeline Tracker: upline fill-in
-- pipeline_periods is household-shareable like the tables above, but an
-- upline (any level) can also INSERT/UPDATE a downline member's rows
-- directly, not just read them - "an upline should be able to fill in
-- for their downline" (e.g. the downline forgot to log their numbers).
-- Delete stays owner/household/admin only - filling in isn't deleting.
-- ============================================================
alter table pipeline_periods enable row level security;

drop policy if exists "select_own_or_admin" on pipeline_periods;
create policy "select_own_or_admin" on pipeline_periods for select using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

drop policy if exists "insert_own" on pipeline_periods;
drop policy if exists "insert_own_or_upline" on pipeline_periods;
create policy "insert_own_or_upline" on pipeline_periods for insert with check (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

drop policy if exists "update_own_or_admin" on pipeline_periods;
drop policy if exists "update_own_or_upline_or_admin" on pipeline_periods;
create policy "update_own_or_upline_or_admin" on pipeline_periods for update using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
) with check (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

drop policy if exists "delete_own_or_admin" on pipeline_periods;
create policy "delete_own_or_admin" on pipeline_periods for delete using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or public.is_app_admin()
);

-- ============================================================
-- Candidate Roadmap: upline fill-in
-- Same idea as "Pipeline Tracker: upline fill-in" above - candidates
-- used to be select-only for an upline (they could see a downline's
-- roster but not touch it), which meant "filling in for a downline" on
-- the Candidate Roadmap (Tally tab -> pick a downline member) could only
-- ever send resources, never actually advance/reverse someone's step,
-- mark them Launched/Filtered Out, or edit their Connected date/Time
-- zone/Notes - everything an upline CAN already do for their own
-- candidates. Pulled out of the household-shareable loop above (which
-- only ever gave upline read access) into its own block so UPDATE
-- carries the upline exception.
--
-- INSERT also carries the upline exception now - an upline filling in
-- for a downline needs to be able to add a brand new candidate for them
-- too, not just edit ones that already exist (DownlineCandidateResources
-- in app/pipeline/page.tsx inserts under actingFor.ownerId, not the
-- caller's own id). DELETE stays self/household/admin only -
-- permanently removing a downline's candidate on their behalf is a
-- bigger, less reversible action than adding or editing one, and wasn't
-- part of what was actually asked for here.
-- ============================================================
alter table candidates enable row level security;

drop policy if exists "select_own_or_admin" on candidates;
drop policy if exists "select_own_or_upline_or_admin" on candidates;
create policy "select_own_or_upline_or_admin" on candidates for select using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

drop policy if exists "insert_own" on candidates;
drop policy if exists "insert_own_or_upline_or_admin" on candidates;
create policy "insert_own_or_upline_or_admin" on candidates for insert with check (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

drop policy if exists "update_own_or_admin" on candidates;
drop policy if exists "update_own_or_upline_or_admin" on candidates;
create policy "update_own_or_upline_or_admin" on candidates for update using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
) with check (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

drop policy if exists "delete_own_or_admin" on candidates;
create policy "delete_own_or_admin" on candidates for delete using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or public.is_app_admin()
);

-- Applies a delta to a single Daily Tally stage AND rolls the same delta
-- up into that day's week and month totals, so logging something once
-- on Daily is enough - Weekly and Monthly no longer need re-entering by
-- hand. date_trunc('week', ...) is Monday-start in Postgres, matching
-- lib/dates.ts's getWeekStart() convention exactly, so the week bucket
-- this lands in is always the same one the app's own UI would compute.
-- Same authorization as the update/insert policies above (own household,
-- upline filling in for a downline, or admin) since this bypasses RLS as
-- security definer. p_stage is checked against a fixed allowlist before
-- ever reaching dynamic SQL, so there's no injection surface despite the
-- column name being interpolated.
create or replace function public.bump_pipeline_stage(
  p_owner_id uuid,
  p_period_start date,
  p_stage text,
  p_delta int
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_week_start date := date_trunc('week', p_period_start)::date;
  v_month_start date := date_trunc('month', p_period_start)::date;
begin
  if p_stage not in (
    'questions', 'yeses', 'qi1', 'qi2', 'is1', 'fu1', 'is2', 'fu2', 'questionnaire', 'launches',
    'conversations', 'story_shares'
  ) then
    raise exception 'Invalid pipeline stage: %', p_stage;
  end if;

  if not (
    p_owner_id = auth.uid()
    or p_owner_id = (select household_id from profiles where id = auth.uid())
    or p_owner_id = (select id from profiles where household_id = auth.uid())
    or public.is_upline_of(auth.uid(), p_owner_id)
    or public.is_app_admin()
  ) then
    raise exception 'Not authorized to log pipeline stats for this account.';
  end if;

  execute format(
    'insert into pipeline_periods (user_id, period_type, period_start, %1$I, last_edited_by)
     values ($1, $2, $3, greatest(0, $4), $5)
     on conflict (user_id, period_type, period_start)
     do update set %1$I = greatest(0, pipeline_periods.%1$I + $4), updated_at = now(), last_edited_by = $5',
    p_stage
  ) using p_owner_id, 'daily', p_period_start, p_delta, auth.uid();

  execute format(
    'insert into pipeline_periods (user_id, period_type, period_start, %1$I, last_edited_by)
     values ($1, $2, $3, greatest(0, $4), $5)
     on conflict (user_id, period_type, period_start)
     do update set %1$I = greatest(0, pipeline_periods.%1$I + $4), updated_at = now(), last_edited_by = $5',
    p_stage
  ) using p_owner_id, 'weekly', v_week_start, p_delta, auth.uid();

  execute format(
    'insert into pipeline_periods (user_id, period_type, period_start, %1$I, last_edited_by)
     values ($1, $2, $3, greatest(0, $4), $5)
     on conflict (user_id, period_type, period_start)
     do update set %1$I = greatest(0, pipeline_periods.%1$I + $4), updated_at = now(), last_edited_by = $5',
    p_stage
  ) using p_owner_id, 'monthly', v_month_start, p_delta, auth.uid();
end;
$$;

grant execute on function public.bump_pipeline_stage(uuid, date, text, int) to authenticated;

-- The other half of the Pipeline <-> Core Run Streak sync: logging a
-- Question, Yes, Story Share, or Conversation on the Daily Tally also
-- mirrors that same number into streak_days, one-for-one, so the Daily
-- Update Summary always shows exactly what's in the Pipeline Tracker.
--
-- Used to also bump Story Shares an extra time whenever Questions/Yeses
-- changed (on the theory that asking a question is itself a
-- story-sharing moment) - that made streak_days.story_shares silently
-- drift above the real Pipeline Tracker number, which read as a bug
-- ("why don't my numbers match") rather than a feature. Removed: every
-- stage now only ever touches its own column here.
--
-- Always targets the caller's own streak_days regardless of whose
-- pipeline row was touched, since these are inherently personal - the
-- caller only invokes this for their own Daily Tally edits, never while
-- filling in for a downline.
create or replace function public.mirror_pipeline_stage_to_streak(
  p_period_start date,
  p_stage text,
  p_delta int
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_stage not in ('questions', 'yeses', 'story_shares', 'conversations') then
    raise exception 'Invalid streak-mirror stage: %', p_stage;
  end if;

  execute format(
    'insert into streak_days (user_id, day, %1$I)
     values ($1, $2, greatest(0, $3))
     on conflict (user_id, day)
     do update set %1$I = greatest(0, streak_days.%1$I + $3)',
    p_stage
  ) using auth.uid(), p_period_start, p_delta;

  update streak_days
  set story_share = (story_shares > 0 or questions > 0)
  where user_id = auth.uid() and day = p_period_start;
end;
$$;

grant execute on function public.mirror_pipeline_stage_to_streak(date, text, int) to authenticated;

-- Company-wide top 3 (ties included, same "don't pick an arbitrary
-- winner" rule get_individual_leaders above already follows) for each of
-- the 3 "Your Averages" metrics on the Pipeline Tracker, computed with
-- the exact same fairness rules as averagesForPeriods() in
-- lib/periodAverages.ts: a day/week/month with no row still counts as a
-- 0, but the window is clamped per-member to start no earlier than their
-- own first-ever logged period, and the current (still in-progress)
-- period is never counted. p_period_type picks which of the three
-- windows (30 days / 12 weeks / 6 months) to rank on - called three
-- times, once per period type, same as the client already fetches
-- dailyAvgPeriods/weeklyAvgPeriods/monthlyAvgPeriods separately.
-- Household-merged the same way get_individual_leaders is: pipeline_periods
-- already lives under the shared owner's user_id (see profiles.household_id
-- notes above), so partner_* here is purely a display nicety ("John & Jane"
-- instead of just whoever happens to be the stored owner).
-- language sql, not plpgsql: a plpgsql function's `returns table(...)`
-- column names become variables in scope through the whole function
-- body, so an unqualified column of the same name anywhere in the body's
-- SQL (first_name, value, user_id, ...) is ambiguous between "the
-- variable" and "the column" - exactly the "column reference ... is
-- ambiguous" error this function threw in production the first time it
-- ran, since almost every returned column shares its name with a real
-- column here. Plain SQL functions have no such variable scope, so the
-- window-size/date-boundary branching that would've needed plpgsql's
-- if/elsif is done with a `case` expression instead - same fix already
-- unnecessary on get_volume_average_leaders/get_streak_average_leaders
-- below, since neither of those ever needed branching logic to begin
-- with.
create or replace function public.get_pipeline_average_leaders(p_period_type text)
returns table (
  metric text,
  first_name text,
  last_name text,
  team text,
  value numeric,
  user_id uuid,
  partner_user_id uuid,
  partner_first_name text,
  partner_last_name text
)
language sql
stable
security definer
set search_path = public
as $$
  with window_size as (
    select case p_period_type
      when 'daily' then 30
      when 'weekly' then 12
      when 'monthly' then 6
      else 30
    end as w
  ),
  theoretical as (
    select case p_period_type
      when 'daily' then current_date - gs
      when 'weekly' then date_trunc('week', current_date)::date - (gs * 7)
      else (date_trunc('month', current_date) - (gs || ' months')::interval)::date
    end as period_start
    from window_size, generate_series(1, window_size.w) as gs
  ),
  member_first as (
    select pp.user_id, min(pp.period_start) as first_start
    from pipeline_periods pp
    where pp.period_type = p_period_type
    group by pp.user_id
  ),
  applicable as (
    select mf.user_id, t.period_start
    from member_first mf
    join theoretical t on t.period_start >= mf.first_start
  ),
  totals as (
    select a.user_id,
      count(*) as n,
      sum(coalesce(pp.questions, 0)) as questions,
      sum(coalesce(pp.yeses, 0)) as yeses,
      sum(coalesce(pp.qi1, 0)) as qi1
    from applicable a
    left join pipeline_periods pp
      on pp.user_id = a.user_id and pp.period_type = p_period_type and pp.period_start = a.period_start
    group by a.user_id
  ),
  averages as (
    select t.user_id, pr.first_name, pr.last_name, pr.team,
      partner.id as partner_user_id,
      partner.first_name as partner_first_name,
      partner.last_name as partner_last_name,
      (t.questions::numeric / nullif(t.n, 0)) as questions_avg,
      (t.yeses::numeric / nullif(t.n, 0)) as yeses_avg,
      (t.qi1::numeric / nullif(t.n, 0)) as qi1_avg
    from totals t
    join profiles pr on pr.id = t.user_id
    left join profiles partner on partner.household_id = pr.id
  ),
  ranked as (
    select 'questions' as metric, first_name, last_name, team, questions_avg as value,
      user_id, partner_user_id, partner_first_name, partner_last_name,
      rank() over (order by questions_avg desc nulls last) as rn
    from averages
    union all
    select 'yeses', first_name, last_name, team, yeses_avg,
      user_id, partner_user_id, partner_first_name, partner_last_name,
      rank() over (order by yeses_avg desc nulls last)
    from averages
    union all
    select 'qi1', first_name, last_name, team, qi1_avg,
      user_id, partner_user_id, partner_first_name, partner_last_name,
      rank() over (order by qi1_avg desc nulls last)
    from averages
  )
  select metric, first_name, last_name, team, value, user_id,
    partner_user_id, partner_first_name, partner_last_name
  from ranked
  where rn <= 3 and value > 0
  order by metric, rn;
$$;

grant execute on function public.get_pipeline_average_leaders(text) to authenticated;

-- Same idea as get_pipeline_average_leaders above, but for the Volume
-- page's PV/Ditto monthly averages - single fixed 6-month window (no
-- period_type parameter needed), same per-member first-month clamp and
-- current-month exclusion as monthlyAverages in app/volume/page.tsx.
create or replace function public.get_volume_average_leaders()
returns table (
  metric text,
  first_name text,
  last_name text,
  team text,
  value numeric,
  user_id uuid,
  partner_user_id uuid,
  partner_first_name text,
  partner_last_name text
)
language sql
stable
security definer
set search_path = public
as $$
  with theoretical as (
    select (date_trunc('month', current_date) - (gs || ' months')::interval)::date as period_start
    from generate_series(1, 6) as gs
  ),
  member_first as (
    select mp.user_id, min(mp.period_start) as first_start
    from monthly_pv mp
    group by mp.user_id
  ),
  applicable as (
    select mf.user_id, t.period_start
    from member_first mf
    join theoretical t on t.period_start >= mf.first_start
  ),
  totals as (
    select a.user_id,
      count(*) as n,
      sum(coalesce(mp.pv, 0)) as pv,
      sum(coalesce(mp.day1_ditto_pv, 0)) as ditto
    from applicable a
    left join monthly_pv mp on mp.user_id = a.user_id and mp.period_start = a.period_start
    group by a.user_id
  ),
  averages as (
    select t.user_id, pr.first_name, pr.last_name, pr.team,
      partner.id as partner_user_id,
      partner.first_name as partner_first_name,
      partner.last_name as partner_last_name,
      (t.pv::numeric / nullif(t.n, 0)) as pv_avg,
      (t.ditto::numeric / nullif(t.n, 0)) as ditto_avg
    from totals t
    join profiles pr on pr.id = t.user_id
    left join profiles partner on partner.household_id = pr.id
  ),
  ranked as (
    select 'pv' as metric, first_name, last_name, team, pv_avg as value,
      user_id, partner_user_id, partner_first_name, partner_last_name,
      rank() over (order by pv_avg desc nulls last) as rn
    from averages
    union all
    select 'ditto', first_name, last_name, team, ditto_avg,
      user_id, partner_user_id, partner_first_name, partner_last_name,
      rank() over (order by ditto_avg desc nulls last)
    from averages
  )
  select metric, first_name, last_name, team, value, user_id,
    partner_user_id, partner_first_name, partner_last_name
  from ranked
  where rn <= 3 and value > 0
  order by metric, rn;
$$;

grant execute on function public.get_volume_average_leaders() to authenticated;

-- Same idea again, for Core Run's audios/reading-amount daily averages
-- (last30Averages in app/streak/page.tsx) - no household merge here,
-- unlike the two above, since streak_days is explicitly personal, never
-- shared between linked spouses (see profiles.household_id notes above:
-- "everything except Core Run Streak and the profile itself"). The
-- leading-number extraction on read_amount mirrors leadingNumber() in
-- app/streak/page.tsx exactly - free text like "20 pages" or "15" reads
-- as 20/15, anything with no leading number reads as 0.
create or replace function public.get_streak_average_leaders()
returns table (
  metric text,
  first_name text,
  last_name text,
  team text,
  value numeric,
  user_id uuid
)
language sql
stable
security definer
set search_path = public
as $$
  with theoretical as (
    select (current_date - gs) as day
    from generate_series(1, 30) as gs
  ),
  member_first as (
    select sd.user_id, min(sd.day) as first_day
    from streak_days sd
    group by sd.user_id
  ),
  applicable as (
    select mf.user_id, t.day
    from member_first mf
    join theoretical t on t.day >= mf.first_day
  ),
  totals as (
    select a.user_id,
      count(*) as n,
      sum(coalesce(sd.listen_count, 0)) as audios,
      sum(coalesce((substring(trim(sd.read_amount) from '^(\d+(\.\d+)?)'))::numeric, 0)) as read_amount
    from applicable a
    left join streak_days sd on sd.user_id = a.user_id and sd.day = a.day
    group by a.user_id
  ),
  averages as (
    select t.user_id, pr.first_name, pr.last_name, pr.team,
      (t.audios::numeric / nullif(t.n, 0)) as audios_avg,
      (t.read_amount::numeric / nullif(t.n, 0)) as read_amount_avg
    from totals t
    join profiles pr on pr.id = t.user_id
  ),
  ranked as (
    select 'audios' as metric, first_name, last_name, team, audios_avg as value, user_id,
      rank() over (order by audios_avg desc nulls last) as rn
    from averages
    union all
    select 'read_amount', first_name, last_name, team, read_amount_avg, user_id,
      rank() over (order by read_amount_avg desc nulls last)
    from averages
  )
  select metric, first_name, last_name, team, value, user_id
  from ranked
  where rn <= 3 and value > 0
  order by metric, rn;
$$;

grant execute on function public.get_streak_average_leaders() to authenticated;

-- Percentile companions to the three get_*_average_leaders() functions
-- above - same distribution, but instead of "who's in the top 3" this
-- answers "where does one specific person's own average fall against
-- everyone else's," for the "you're in the Xth percentile" note next to
-- every Your Averages number (Insights, Pipeline Tracker, Volume, Core
-- Run Streak). p_target_id is whoever the Viewing picker/page has
-- selected, not always auth.uid() - the same three-way check every other
-- "peek at someone else's numbers" RPC in this file already uses (self,
-- same household, or a real downline member) guards against leaking a
-- stranger's standing. percent_rank() over an ascending order gives 0 to
-- the team's lowest average and 1 to its highest (ties share a rank), so
-- round(...*100) reads naturally as "you're better than N% of the team."
create or replace function public.can_view_person_stats(p_target_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select
    p_target_id = auth.uid()
    or public.is_upline_of(auth.uid(), p_target_id)
    or exists (
      select 1 from profiles v
      where v.id = auth.uid()
        and coalesce(v.household_id, v.id) = coalesce(
          (select household_id from profiles where id = p_target_id), p_target_id
        )
    );
$$;

grant execute on function public.can_view_person_stats(uuid) to authenticated;

create or replace function public.get_pipeline_average_percentile(p_target_id uuid, p_period_type text)
returns table (
  metric text,
  value numeric,
  percentile int,
  team_size int
)
language sql
stable
security definer
set search_path = public
as $$
  with window_size as (
    select case p_period_type
      when 'daily' then 30
      when 'weekly' then 12
      when 'monthly' then 6
      else 30
    end as w
  ),
  theoretical as (
    select case p_period_type
      when 'daily' then current_date - gs
      when 'weekly' then date_trunc('week', current_date)::date - (gs * 7)
      else (date_trunc('month', current_date) - (gs || ' months')::interval)::date
    end as period_start
    from window_size, generate_series(1, window_size.w) as gs
  ),
  member_first as (
    select pp.user_id, min(pp.period_start) as first_start
    from pipeline_periods pp
    where pp.period_type = p_period_type
    group by pp.user_id
  ),
  applicable as (
    select mf.user_id, t.period_start
    from member_first mf
    join theoretical t on t.period_start >= mf.first_start
  ),
  totals as (
    select a.user_id,
      count(*) as n,
      sum(coalesce(pp.questions, 0)) as questions,
      sum(coalesce(pp.yeses, 0)) as yeses,
      sum(coalesce(pp.qi1, 0)) as qi1
    from applicable a
    left join pipeline_periods pp
      on pp.user_id = a.user_id and pp.period_type = p_period_type and pp.period_start = a.period_start
    group by a.user_id
  ),
  averages as (
    select t.user_id,
      (t.questions::numeric / nullif(t.n, 0)) as questions_avg,
      (t.yeses::numeric / nullif(t.n, 0)) as yeses_avg,
      (t.qi1::numeric / nullif(t.n, 0)) as qi1_avg
    from totals t
  ),
  ranked as (
    select 'questions' as metric, questions_avg as value, user_id,
      percent_rank() over (order by coalesce(questions_avg, 0)) as pr
    from averages
    union all
    select 'yeses', yeses_avg, user_id,
      percent_rank() over (order by coalesce(yeses_avg, 0))
    from averages
    union all
    select 'qi1', qi1_avg, user_id,
      percent_rank() over (order by coalesce(qi1_avg, 0))
    from averages
  ),
  team as (select count(*) as n from averages)
  select r.metric, r.value, round(r.pr * 100)::int, team.n
  from ranked r, team
  where r.user_id = p_target_id and public.can_view_person_stats(p_target_id)
  order by r.metric;
$$;

grant execute on function public.get_pipeline_average_percentile(uuid, text) to authenticated;

create or replace function public.get_volume_average_percentile(p_target_id uuid)
returns table (
  metric text,
  value numeric,
  percentile int,
  team_size int
)
language sql
stable
security definer
set search_path = public
as $$
  with theoretical as (
    select (date_trunc('month', current_date) - (gs || ' months')::interval)::date as period_start
    from generate_series(1, 6) as gs
  ),
  member_first as (
    select mp.user_id, min(mp.period_start) as first_start
    from monthly_pv mp
    group by mp.user_id
  ),
  applicable as (
    select mf.user_id, t.period_start
    from member_first mf
    join theoretical t on t.period_start >= mf.first_start
  ),
  totals as (
    select a.user_id,
      count(*) as n,
      sum(coalesce(mp.pv, 0)) as pv,
      sum(coalesce(mp.day1_ditto_pv, 0)) as ditto
    from applicable a
    left join monthly_pv mp on mp.user_id = a.user_id and mp.period_start = a.period_start
    group by a.user_id
  ),
  averages as (
    select t.user_id,
      (t.pv::numeric / nullif(t.n, 0)) as pv_avg,
      (t.ditto::numeric / nullif(t.n, 0)) as ditto_avg
    from totals t
  ),
  ranked as (
    select 'pv' as metric, pv_avg as value, user_id,
      percent_rank() over (order by coalesce(pv_avg, 0)) as pr
    from averages
    union all
    select 'ditto', ditto_avg, user_id,
      percent_rank() over (order by coalesce(ditto_avg, 0))
    from averages
  ),
  team as (select count(*) as n from averages)
  select r.metric, r.value, round(r.pr * 100)::int, team.n
  from ranked r, team
  where r.user_id = p_target_id and public.can_view_person_stats(p_target_id)
  order by r.metric;
$$;

grant execute on function public.get_volume_average_percentile(uuid) to authenticated;

create or replace function public.get_streak_average_percentile(p_target_id uuid)
returns table (
  metric text,
  value numeric,
  percentile int,
  team_size int
)
language sql
stable
security definer
set search_path = public
as $$
  with theoretical as (
    select (current_date - gs) as day
    from generate_series(1, 30) as gs
  ),
  member_first as (
    select sd.user_id, min(sd.day) as first_day
    from streak_days sd
    group by sd.user_id
  ),
  applicable as (
    select mf.user_id, t.day
    from member_first mf
    join theoretical t on t.day >= mf.first_day
  ),
  totals as (
    select a.user_id,
      count(*) as n,
      sum(coalesce(sd.listen_count, 0)) as audios,
      sum(coalesce((substring(trim(sd.read_amount) from '^(\d+(\.\d+)?)'))::numeric, 0)) as read_amount
    from applicable a
    left join streak_days sd on sd.user_id = a.user_id and sd.day = a.day
    group by a.user_id
  ),
  averages as (
    select t.user_id,
      (t.audios::numeric / nullif(t.n, 0)) as audios_avg,
      (t.read_amount::numeric / nullif(t.n, 0)) as read_amount_avg
    from totals t
  ),
  ranked as (
    select 'audios' as metric, audios_avg as value, user_id,
      percent_rank() over (order by coalesce(audios_avg, 0)) as pr
    from averages
    union all
    select 'read_amount', read_amount_avg, user_id,
      percent_rank() over (order by coalesce(read_amount_avg, 0))
    from averages
  ),
  team as (select count(*) as n from averages)
  select r.metric, r.value, round(r.pr * 100)::int, team.n
  from ranked r, team
  where r.user_id = p_target_id and public.can_view_person_stats(p_target_id)
  order by r.metric;
$$;

grant execute on function public.get_streak_average_percentile(uuid) to authenticated;

-- ============================================================
-- 8. LEADERBOARD LIKES
-- Anyone can "like" a specific leaderboard ranking so the team can cheer
-- each other on — likes are visible to everyone, same as the Leaderboard
-- itself. entry_key is a client-built string identifying one specific
-- ranking row (e.g. "streak:<user_id>" or
-- "individual:weekly:2026-07-20:yeses"), not a foreign key to anything,
-- since leaderboard rows are computed on the fly rather than stored.
-- ============================================================
create table if not exists leaderboard_likes (
  id uuid primary key default gen_random_uuid(),
  entry_key text not null,
  liker_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  unique (entry_key, liker_id)
);

alter table leaderboard_likes enable row level security;

drop policy if exists "leaderboard_likes_select_all" on leaderboard_likes;
create policy "leaderboard_likes_select_all" on leaderboard_likes
for select using (true);

drop policy if exists "leaderboard_likes_insert_own" on leaderboard_likes;
create policy "leaderboard_likes_insert_own" on leaderboard_likes
for insert with check (liker_id = auth.uid());

drop policy if exists "leaderboard_likes_delete_own" on leaderboard_likes;
create policy "leaderboard_likes_delete_own" on leaderboard_likes
for delete using (liker_id = auth.uid());

-- Resolves liker_id -> display name for the "who liked this" list, since
-- ordinary profile RLS wouldn't let a random teammate read someone else's
-- name directly.
-- ============================================================
-- 9. PUSH SUBSCRIPTIONS
-- One row per device/browser a user has enabled Daily Reminders on. The
-- cron-triggered /api/push/send-reminders route reads across everyone's
-- rows using the service role key (bypasses RLS); ordinary app usage
-- only ever touches your own row via these policies.
-- ============================================================
create table if not exists push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  endpoint text not null unique,
  p256dh text not null,
  auth text not null,
  created_at timestamptz not null default now()
);

alter table push_subscriptions enable row level security;

drop policy if exists "push_subscriptions_select_own" on push_subscriptions;
create policy "push_subscriptions_select_own" on push_subscriptions
for select using (user_id = auth.uid());

drop policy if exists "push_subscriptions_insert_own" on push_subscriptions;
create policy "push_subscriptions_insert_own" on push_subscriptions
for insert with check (user_id = auth.uid());

drop policy if exists "push_subscriptions_update_own" on push_subscriptions;
create policy "push_subscriptions_update_own" on push_subscriptions
for update using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists "push_subscriptions_delete_own" on push_subscriptions;
create policy "push_subscriptions_delete_own" on push_subscriptions
for delete using (user_id = auth.uid());

-- ============================================================
-- 9b. SENT NOTIFICATIONS
-- A log of every push notification actually sent, so the app can show a
-- history page. Broadcast notifications (the daily/weekly/monthly stat
-- leaders digest) have user_id null and are visible to everyone; personal
-- ones (the Core Run reminder) have user_id set and are only visible to
-- that recipient. Only ever written by the cron routes via the service
-- role key - there is deliberately no insert policy for authenticated
-- users.
-- ============================================================
create table if not exists sent_notifications (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  kind text not null check (
    kind in ('daily_stat_leaders', 'weekly_stat_leaders', 'monthly_stat_leaders', 'core_run_reminder')
  ),
  title text not null,
  body text not null,
  period_type text,
  period_start date,
  user_id uuid references profiles(id) on delete cascade,
  recipient_count int not null default 0
);

-- The kind check constraint's one and only definition lives further down
-- (search "sent_notifications_kind_check") where every kind added since
-- this table was created is listed in one place. It used to also be
-- redefined here with an earlier, narrower list - harmless the first time
-- this ran, but every later "paste the whole file and run it" replay hit
-- this narrower version BEFORE reaching the wider one below, so once the
-- table actually had a 'badge_earned' row it started failing with
-- "check constraint ... is violated by some row" on every full re-run,
-- since this narrower list doesn't include it. Never redefine this
-- constraint more than once in this file - update the single definition
-- below in place instead.

create index if not exists sent_notifications_user_id_idx on sent_notifications(user_id);
create index if not exists sent_notifications_created_at_idx on sent_notifications(created_at desc);

alter table sent_notifications enable row level security;

drop policy if exists "sent_notifications_select_own_or_broadcast" on sent_notifications;
create policy "sent_notifications_select_own_or_broadcast" on sent_notifications
for select using (user_id is null or user_id = auth.uid());

-- Unread count for the bottom nav's badge on More (where Notifications
-- lives) - same "visible" set (own + broadcast) and the same
-- notifications_last_viewed_at watermark the has_caught_up_notifications
-- badge metric already uses, just counted instead of reduced to a
-- boolean. No new table needed - the watermark column already existed
-- for that badge.
create or replace function public.get_unread_notification_count()
returns int
language sql
stable
security definer
set search_path = public
as $$
  select count(*)::int
  from sent_notifications
  where (user_id = auth.uid() or user_id is null)
    and created_at > coalesce(
      (select notifications_last_viewed_at from profiles where id = auth.uid()),
      '-infinity'::timestamptz
    );
$$;

grant execute on function public.get_unread_notification_count() to authenticated;

-- Admin-only visibility into every sent_notifications row regardless of
-- who it targeted - the ordinary select policy only shows a row to its
-- own recipient (or everyone, if it's a broadcast), which makes personal
-- kinds like core_run_reminder invisible to an admin trying to confirm
-- delivery ever happened at all.
--
-- No is_app_admin() check in here (unlike most admin RPCs) - this is only
-- ever called from /api/admin/diagnostics using the service-role key,
-- *after* that route has already verified the caller's own bearer token
-- against isPrimaryUser(). is_app_admin() reads auth.jwt() ->> 'email',
-- which is empty/absent for the service-role client (it isn't "logged in"
-- as anyone), so a check here would just always fail - which is exactly
-- what happened: this used to raise 'not authorized' on every single
-- call from Diagnostics, silently swallowed by the caller into an empty
-- result, making "Recent sends" look permanently empty even seconds
-- after a real send had just succeeded.
create or replace function public.get_recent_sent_notifications_admin(p_limit int default 50)
returns setof sent_notifications
language sql
stable
security definer
set search_path = public
as $$
  select * from sent_notifications order by created_at desc limit p_limit;
$$;

grant execute on function public.get_recent_sent_notifications_admin(int) to authenticated;

-- Lets the Diagnostics tab on Team show whether the Supabase-side pg_cron
-- job for calendar reminders (see README's "Calendar event reminders"
-- section - it's a manual one-time SQL step, not something schema.sql can
-- set up itself since it needs your literal Vercel domain + CRON_SECRET
-- baked in) actually exists, instead of that being invisible without
-- opening the SQL editor and querying cron.job by hand. Returns an empty
-- set rather than erroring when the pg_cron extension isn't installed at
-- all, so the Diagnostics tab can just show "no jobs found" either way.
--
-- Same reasoning as get_recent_sent_notifications_admin() above for why
-- there's no is_app_admin() check here - the caller (the diagnostics
-- route) already verified admin-ness before ever reaching for the
-- service-role client this runs under.
create or replace function public.get_pg_cron_jobs()
returns table(jobname text, schedule text, active boolean)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not exists (select 1 from pg_extension where extname = 'pg_cron') then
    return;
  end if;
  return query execute 'select jobname, schedule, active from cron.job order by jobname';
end;
$$;

grant execute on function public.get_pg_cron_jobs() to authenticated;

-- "Recent sends" only shows the last 25 rows across every kind, which at
-- real traffic volume is dominated by the highest-frequency kinds
-- (engagement_filler, core_run_reminder, stat leaders) - a genuinely rare
-- kind (admin_weekly_report, monthly_stat_leaders, downline_signup_linked)
-- could have never fired even once and that would be invisible in a
-- 25-row feed. This groups every row that DOES exist by kind so the
-- Diagnostics tab can cross-reference against the full NOTIFICATION_KINDS
-- list client-side and show "never fired" for whichever kinds don't come
-- back here at all - same no-admin-check reasoning as the two RPCs above.
create or replace function public.get_notification_kind_summary()
returns table(kind text, total_count bigint, last_sent_at timestamptz)
language sql
stable
security definer
set search_path = public
as $$
  select kind, count(*), max(created_at)
  from sent_notifications
  group by kind
  order by kind;
$$;

grant execute on function public.get_notification_kind_summary() to authenticated;

-- ============================================================
-- 10. DIAMOND RUN (mini-game)
-- One row per user tracking their best score. The game itself is
-- entirely client-side (canvas), so this is purely for the fun
-- high-score leaderboard — no anti-cheat, same trust level as any other
-- self-reported number in this app.
-- ============================================================
create table if not exists game_high_scores (
  user_id uuid primary key references auth.users(id) on delete cascade,
  best_score int not null default 0,
  updated_at timestamptz not null default now()
);

alter table game_high_scores enable row level security;

drop policy if exists "game_high_scores_select_all" on game_high_scores;
create policy "game_high_scores_select_all" on game_high_scores
for select using (true);

drop policy if exists "game_high_scores_insert_own" on game_high_scores;
create policy "game_high_scores_insert_own" on game_high_scores
for insert with check (user_id = auth.uid());

drop policy if exists "game_high_scores_update_own" on game_high_scores;
create policy "game_high_scores_update_own" on game_high_scores
for update using (user_id = auth.uid()) with check (user_id = auth.uid());

-- Additive: how many times a player has beaten their own previous best
-- (the very first score doesn't count - there's no previous best yet to
-- actually beat) - drives the High Scorer badge.
alter table game_high_scores add column if not exists times_improved int not null default 0;

create or replace function public.get_game_leaderboard()
returns table (
  user_id uuid,
  first_name text,
  last_name text,
  best_score int
)
language sql
stable
security definer
set search_path = public
as $$
  select g.user_id, p.first_name, p.last_name, g.best_score
  from game_high_scores g
  join profiles p on p.id = g.user_id
  order by g.best_score desc
  limit 20;
$$;

grant execute on function public.get_game_leaderboard() to authenticated;

-- ============================================================
-- 11. DIAMOND CHASE (mini-game)
-- Same shape/pattern as game_high_scores above (Diamond Run) - a
-- second, independent mini-game's best-score table. Also client-side
-- only, same no-anti-cheat trust level.
-- ============================================================
create table if not exists snake_high_scores (
  user_id uuid primary key references auth.users(id) on delete cascade,
  best_score int not null default 0,
  updated_at timestamptz not null default now()
);

alter table snake_high_scores enable row level security;

drop policy if exists "snake_high_scores_select_all" on snake_high_scores;
create policy "snake_high_scores_select_all" on snake_high_scores
for select using (true);

drop policy if exists "snake_high_scores_insert_own" on snake_high_scores;
create policy "snake_high_scores_insert_own" on snake_high_scores
for insert with check (user_id = auth.uid());

drop policy if exists "snake_high_scores_update_own" on snake_high_scores;
create policy "snake_high_scores_update_own" on snake_high_scores
for update using (user_id = auth.uid()) with check (user_id = auth.uid());

-- Additive: same reasoning as game_high_scores.times_improved (Diamond
-- Run) - how many times a player has beaten their own previous best,
-- not counting the very first score set - drives Diamond Chase Pro.
alter table snake_high_scores add column if not exists times_improved int not null default 0;

create or replace function public.get_snake_leaderboard()
returns table (
  user_id uuid,
  first_name text,
  last_name text,
  best_score int
)
language sql
stable
security definer
set search_path = public
as $$
  select s.user_id, p.first_name, p.last_name, s.best_score
  from snake_high_scores s
  join profiles p on p.id = s.user_id
  order by s.best_score desc
  limit 20;
$$;

grant execute on function public.get_snake_leaderboard() to authenticated;

-- ============================================================
-- 12. MISC MINI-GAMES (shared high-score table)
-- Diamond Run and Diamond Chase each got their own dedicated table above
-- before this point - not worth a data migration to consolidate those
-- now that they're already live. Every game added after them shares this
-- one table instead, keyed by (user_id, game_key), so scaling up the
-- Games tab doesn't mean a near-identical table + leaderboard RPC per
-- game. Same trust level as the two above: client-side only, no
-- anti-cheat, self-reported like any other number in this app.
-- ============================================================
create table if not exists game_scores (
  user_id uuid not null references auth.users(id) on delete cascade,
  game_key text not null,
  best_score int not null default 0,
  times_improved int not null default 0,
  updated_at timestamptz not null default now(),
  primary key (user_id, game_key)
);

alter table game_scores enable row level security;

drop policy if exists "game_scores_select_all" on game_scores;
create policy "game_scores_select_all" on game_scores
for select using (true);

drop policy if exists "game_scores_insert_own" on game_scores;
create policy "game_scores_insert_own" on game_scores
for insert with check (user_id = auth.uid());

drop policy if exists "game_scores_update_own" on game_scores;
create policy "game_scores_update_own" on game_scores
for update using (user_id = auth.uid()) with check (user_id = auth.uid());

create or replace function public.get_misc_game_leaderboard(p_game_key text)
returns table (
  user_id uuid,
  first_name text,
  last_name text,
  best_score int
)
language sql
stable
security definer
set search_path = public
as $$
  select g.user_id, p.first_name, p.last_name, g.best_score
  from game_scores g
  join profiles p on p.id = g.user_id
  where g.game_key = p_game_key
  order by g.best_score desc
  limit 20;
$$;

grant execute on function public.get_misc_game_leaderboard(text) to authenticated;

-- ============================================================
-- 12. TRIVIA (mini-game)
-- Redesigned as a daily challenge rather than unlimited-play survival
-- mode: everyone gets the same 5 questions on a given calendar day
-- (picked deterministically from TRIVIA_QUESTIONS by lib/trivia-data.ts
-- using the date as a seed, so no server-side "today's questions"
-- state is needed). Gated behind completing that day's Core Run (same
-- streak_days check as Diamond Run). One attempt per day - getting a
-- question wrong or finishing all 5 both end the attempt; the
-- (user_id, day) primary key below is what actually enforces "no
-- do-overs" even if a client tried to bypass the UI. The streak is
-- consecutive calendar days with a perfect 5/5, computed the same way
-- as Core Run Streak (get_current_streak) rather than stored, so it
-- can never drift out of sync with the underlying rows.
-- ============================================================
drop table if exists trivia_high_scores cascade;

create table if not exists trivia_daily_results (
  user_id uuid not null references auth.users(id) on delete cascade,
  day date not null,
  correct_count int not null default 0,
  total_count int not null default 5,
  created_at timestamptz not null default now(),
  primary key (user_id, day)
);

alter table trivia_daily_results enable row level security;

drop policy if exists "trivia_daily_results_select_own_or_admin" on trivia_daily_results;
create policy "trivia_daily_results_select_own_or_admin" on trivia_daily_results
for select using (
  user_id = auth.uid()
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

drop policy if exists "trivia_daily_results_insert_own" on trivia_daily_results;
create policy "trivia_daily_results_insert_own" on trivia_daily_results
for insert with check (user_id = auth.uid());

-- Consecutive perfect (correct_count = total_count) days, counting back
-- from today (or yesterday if today isn't a perfect result yet) - same
-- recursive-CTE shape as get_current_streak for Core Run Streak.
create or replace function public.get_trivia_streak(p_user_id uuid)
returns int
language sql
stable
security definer
set search_path = public
as $$
  with recursive start_day as (
    select case when exists (
      select 1 from trivia_daily_results t
      where t.user_id = p_user_id and t.day = current_date
        and t.total_count > 0 and t.correct_count = t.total_count
    ) then current_date else current_date - 1 end as day
  ),
  w(day, ok, n) as (
    select
      s.day,
      exists (
        select 1 from trivia_daily_results t
        where t.user_id = p_user_id and t.day = s.day
          and t.total_count > 0 and t.correct_count = t.total_count
      ),
      0
    from start_day s
    union all
    select
      w.day - 1,
      exists (
        select 1 from trivia_daily_results t
        where t.user_id = p_user_id and t.day = w.day - 1
          and t.total_count > 0 and t.correct_count = t.total_count
      ),
      w.n + 1
    from w
    where w.ok and w.n < 3650
  )
  select coalesce(count(*) filter (where ok), 0)::int from w;
$$;

grant execute on function public.get_trivia_streak(uuid) to authenticated;

-- Longest-ever perfect-day Trivia streak (gaps-and-islands over
-- trivia_daily_results), mirroring get_longest_streak's relationship to
-- get_current_streak: get_trivia_streak above stays "current" for the
-- live streak display, this is "longest ever" so a badge earned once
-- stays earned even after the streak later resets.
create or replace function public.get_longest_trivia_streak(p_user_id uuid)
returns int
language sql
stable
security definer
set search_path = public
as $$
  with qualifying as (
    select day from trivia_daily_results
    where user_id = p_user_id and total_count > 0 and correct_count = total_count
  ),
  islands as (
    select day - (row_number() over (order by day))::int * interval '1 day' as grp
    from qualifying
  )
  select coalesce(max(cnt), 0)::int
  from (select count(*) as cnt from islands group by grp) t;
$$;

grant execute on function public.get_longest_trivia_streak(uuid) to authenticated;

-- Current (active) Trivia streak, same walk-back-from-today shape as
-- get_current_streak - for Streak Gamer, which cares whether the streak
-- is still alive right now, not just its lifetime best.
create or replace function public.get_current_trivia_streak(p_user_id uuid)
returns int
language sql
stable
security definer
set search_path = public
as $$
  with recursive start_day as (
    select case when exists (
      select 1 from trivia_daily_results t
      where t.user_id = p_user_id and t.day = current_date
        and t.total_count > 0 and t.correct_count = t.total_count
    ) then current_date else current_date - 1 end as day
  ),
  w(day, ok, n) as (
    select
      s.day,
      exists (
        select 1 from trivia_daily_results t
        where t.user_id = p_user_id and t.day = s.day
          and t.total_count > 0 and t.correct_count = t.total_count
      ),
      0
    from start_day s
    union all
    select
      w.day - 1,
      exists (
        select 1 from trivia_daily_results t
        where t.user_id = p_user_id and t.day = w.day - 1
          and t.total_count > 0 and t.correct_count = t.total_count
      ),
      w.n + 1
    from w
    where w.ok and w.n < 3650
  )
  select coalesce(count(*) filter (where ok), 0)::int from w;
$$;

grant execute on function public.get_current_trivia_streak(uuid) to authenticated;

create or replace function public.get_trivia_streak_leaderboard()
returns table (
  user_id uuid,
  first_name text,
  last_name text,
  best_score int
)
language sql
stable
security definer
set search_path = public
as $$
  select p.id, p.first_name, p.last_name, public.get_trivia_streak(p.id) as streak
  from profiles p
  where p.team is not null
    and public.get_trivia_streak(p.id) > 0
  order by streak desc
  limit 20;
$$;

grant execute on function public.get_trivia_streak_leaderboard() to authenticated;

create or replace function public.get_likers(p_entry_keys text[])
returns table (
  entry_key text,
  user_id uuid,
  first_name text,
  last_name text
)
language sql
stable
security definer
set search_path = public
as $$
  select l.entry_key, l.liker_id, p.first_name, p.last_name
  from leaderboard_likes l
  join profiles p on p.id = l.liker_id
  where l.entry_key = any(p_entry_keys);
$$;

grant execute on function public.get_likers(text[]) to authenticated;

-- ============================================================
-- 13. GOALS ("Your goal today/this week/this month is...")
-- Individual, same as Core Run Streak (not household-shared) - one
-- target number per metric per period (daily/weekly/monthly), each
-- staying the same until manually changed. No live actual-vs-target
-- display (that caused repeated confusion and was dropped) - this is
-- purely a goal-setting list: Reading minutes, Audios, Conversations,
-- Story Shares, Questions, Yeses (Depth Texts dropped from Goals - it's
-- still tracked as its own counter on Core Run Streak, just not
-- goal-settable).
-- ============================================================
create table if not exists goals (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  metric text not null,
  period text not null,
  target int not null default 0,
  updated_at timestamptz not null default now(),
  unique (user_id, metric, period)
);

-- Same pattern as profiles_team_check: a re-runnable constraint instead
-- of baked into the create table, so a future metric can be added
-- without dropping (and wiping) this table.
alter table goals drop constraint if exists goals_metric_check;
alter table goals add constraint goals_metric_check check (
  metric in ('read_minutes', 'audios', 'conversations', 'story_shares', 'questions', 'yeses', 'qi1s')
);
alter table goals drop constraint if exists goals_period_check;
alter table goals add constraint goals_period_check check (period in ('daily', 'weekly', 'monthly'));

alter table goals enable row level security;

drop policy if exists "goals_select_own_or_upline_or_admin" on goals;
create policy "goals_select_own_or_upline_or_admin" on goals
for select using (
  user_id = auth.uid()
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

drop policy if exists "goals_insert_own" on goals;
create policy "goals_insert_own" on goals
for insert with check (user_id = auth.uid());

drop policy if exists "goals_update_own" on goals;
create policy "goals_update_own" on goals
for update using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists "goals_delete_own" on goals;
create policy "goals_delete_own" on goals
for delete using (user_id = auth.uid());

-- ============================================================
-- 14. CALENDAR
-- One system for both personal reminders (e.g. "follow up with this
-- candidate in 3 months") and team-wide events (meetings, info
-- sessions, master classes, conferences) - `scope` just labels which
-- kind an event is for display, RLS treats every row the same way as
-- the other personal tables above (own + upline + admin can read).
-- `user_id` is whose calendar the row shows on; `creator_id` is who
-- actually made it, so a broadcast row shows who sent it.
-- ============================================================
create table if not exists calendar_events (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  creator_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  title text not null,
  notes text not null default '',
  event_at timestamptz not null,
  candidate_id uuid references candidates(id) on delete set null,
  scope text not null default 'private' check (scope in ('private', 'downline')),
  created_at timestamptz not null default now()
);

-- Additive: whether the push reminder has already gone out for this
-- event, so send-calendar-reminders' polling query doesn't re-notify the
-- same event on every run within its matching window.
alter table calendar_events add column if not exists reminder_sent boolean not null default false;

-- Additive: which category this event is (drives the color dot on each
-- card so candidate meetings, team events, and personal reminders are
-- tellable apart at a glance) and how long before it to send a push
-- reminder - null means no reminder for this specific event. The column
-- DEFAULT backfills existing rows to 30 (Postgres populates existing
-- rows from an ADD COLUMN ... DEFAULT without a separate UPDATE), which
-- matches the fixed-30-minutes behavior every already-scheduled event
-- had before this became per-event configurable.
alter table calendar_events add column if not exists event_type text not null default 'other';
alter table calendar_events drop constraint if exists calendar_events_event_type_check;
alter table calendar_events add constraint calendar_events_event_type_check check (
  event_type in ('meeting', 'team', 'reminder', 'other')
);
alter table calendar_events add column if not exists reminder_minutes_before int default 30;

-- Additive: how long the event actually runs, in minutes - previously
-- there was no such field at all, so every event rendered as a single
-- instant with no visible length and no way to change one after the
-- fact short of deleting and re-adding it. Defaults (and backfills
-- existing rows) to 30, matching the fixed block height every event
-- effectively had before this was configurable. Drives both the "8:00 -
-- 8:30 PM" range shown on each event and how tall its block is on the
-- Day view grid.
alter table calendar_events add column if not exists duration_minutes int not null default 30;

-- Additive: the IANA time zone (same fixed US list as profiles.timezone)
-- that `event_at`'s wall-clock time was actually entered in. Storing
-- this - rather than only the resulting UTC instant - is what lets
-- re-opening an event for editing show its original intended time (e.g.
-- "8:00 PM" Central) instead of silently re-deriving it in whichever
-- zone the person doing the editing happens to be in right now, which
-- would shift the displayed time even though the event itself hasn't
-- moved. Nullable: an existing event created before this column existed
-- just has no recorded zone, and editing it falls back to the device's
-- own zone the same way adding one always used to.
alter table calendar_events add column if not exists event_timezone text;
alter table calendar_events drop constraint if exists calendar_events_timezone_check;
alter table calendar_events add constraint calendar_events_timezone_check check (
  event_timezone is null or event_timezone in (
    'America/New_York', 'America/Chicago', 'America/Denver', 'America/Phoenix',
    'America/Los_Angeles', 'America/Anchorage', 'Pacific/Honolulu'
  )
);

-- Additive: lets a "Candidate Meeting" event render in a second color
-- (DOWNLINE_CANDIDATE_MEETING_COLOR in lib/constants.ts) when it's
-- actually for a downline's candidate rather than the calendar owner's
-- own - book_candidate_meeting() below sets this automatically (it
-- already knows whether the candidate belongs to the caller or a
-- downline); the plain Add/Edit Event form sets it from a manual
-- checkbox instead, since that form's candidate picker only ever offers
-- the owner's own candidates and has no other way to know.
alter table calendar_events add column if not exists is_downline_candidate boolean not null default false;

-- Additive: recurring events. Deliberately just a repeat rule on the one
-- stored row rather than a materialized row per future occurrence -
-- app/calendar/page.tsx expands recurrence_freq/recurrence_until into
-- virtual occurrences client-side within a bounded window (see
-- expandRecurrence there) for display, and editing/deleting always acts
-- on this one row (the whole series), not a single occurrence - there's
-- no per-instance override/exception concept here, unlike Google
-- Calendar's "this event / this and following / all events" model.
-- Known gap: /api/push/send-calendar-reminders only ever matches this
-- row's own event_at, so a reminder fires for the first occurrence only,
-- never later ones - reminders for recurring events would need their own
-- per-occurrence tracking, out of scope for this pass.
alter table calendar_events add column if not exists recurrence_freq text not null default 'none';
alter table calendar_events drop constraint if exists calendar_events_recurrence_freq_check;
alter table calendar_events add constraint calendar_events_recurrence_freq_check check (
  recurrence_freq in ('none', 'weekly', 'biweekly', 'monthly')
);
-- Null = repeats indefinitely (bounded only by the client's display
-- window, not stored as a real end).
alter table calendar_events add column if not exists recurrence_until timestamptz;

-- Unlike the "personal tables" above (streak_days, assistant_messages,
-- call_ratings — deliberately never shared with a linked spouse),
-- calendar_events IS household-shareable: a married couple wants one
-- shared calendar, not two separate ones. Checked in both directions
-- (household_id lookup either way) rather than the one-directional
-- pattern the other household-shareable tables use, because those
-- tables always write through a single canonicalized owner id
-- (candidates/contacts/pipeline_periods all resolve to `ownerId`
-- client-side) so a row's user_id is never the deferring spouse's own
-- raw id - calendar_events predates that convention and has existing
-- rows under either spouse's own id, so both directions need checking
-- for those legacy rows to stay visible. New rows from either spouse
-- now insert under the shared ownerId going forward (see
-- app/calendar/page.tsx), same as the other shared tables.
alter table calendar_events enable row level security;

drop policy if exists "calendar_events_select_own_or_admin" on calendar_events;
create policy "calendar_events_select_own_or_admin" on calendar_events
for select using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or user_id = (select id from profiles where household_id = auth.uid())
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

drop policy if exists "calendar_events_insert_own" on calendar_events;
create policy "calendar_events_insert_own" on calendar_events
for insert with check (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
);

drop policy if exists "calendar_events_update_own_or_admin" on calendar_events;
create policy "calendar_events_update_own_or_admin" on calendar_events
for update using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or user_id = (select id from profiles where household_id = auth.uid())
  or public.is_app_admin()
)
with check (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or user_id = (select id from profiles where household_id = auth.uid())
  or public.is_app_admin()
);

drop policy if exists "calendar_events_delete_own_or_admin" on calendar_events;
create policy "calendar_events_delete_own_or_admin" on calendar_events
for delete using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or user_id = (select id from profiles where household_id = auth.uid())
  or public.is_app_admin()
);

-- All of a user's downline (any level), for the broadcast function
-- below - is_upline_of only answers "is A upline of B", so this wraps
-- it into "give me every B for this A." Excludes a linked spouse even
-- if they also happen to satisfy is_upline_of (e.g. they entered this
-- person's account number as their own upline when they signed up) -
-- their business data resolves to the exact same owner as this
-- account's own, so they're not really "downline."
create or replace function public.get_downline_user_ids(p_user_id uuid)
returns table (user_id uuid)
language sql
stable
security definer
set search_path = public
as $$
  select id from profiles
  where public.is_upline_of(p_user_id, id)
    and coalesce(household_id, id) <> coalesce(
      (select household_id from profiles where id = p_user_id), p_user_id
    );
$$;

grant execute on function public.get_downline_user_ids(uuid) to authenticated;

-- The mirror of get_downline_user_ids: every upline (any level) of
-- p_user_id, for the "notify my upline about X" push notifications -
-- same household exclusion for the same reason (a linked spouse isn't
-- really "upline," even if they also happen to satisfy is_upline_of).
create or replace function public.get_upline_user_ids(p_user_id uuid)
returns table (user_id uuid)
language sql
stable
security definer
set search_path = public
as $$
  select id from profiles
  where public.is_upline_of(id, p_user_id)
    and coalesce(household_id, id) <> coalesce(
      (select household_id from profiles where id = p_user_id), p_user_id
    );
$$;

grant execute on function public.get_upline_user_ids(uuid) to authenticated;

-- Every downline member (any level, any leg), tagged with which "leg"
-- of the business they belong to - for the Business Structure badges
-- (N legs, N legs + M total people, N legs producing volume/on a Core
-- Run/taking action). A "leg" is a first-level direct recruit's entire
-- line: two direct recruits who happen to be a linked spouse pair
-- collapse into one leg (household-collapsed via coalesce(household_id,
-- id) as leg_root), matching the "spouses count as two people but not
-- two legs" rule - everyone below that first level just inherits their
-- leg_root from whoever recruited them. viewer_unit mirrors
-- is_upline_of's own household expansion so either spouse's direct
-- recruits count as the household's legs, not just whichever partner
-- happens to hold upline_id.
create or replace function public.get_leg_members(p_user_id uuid)
returns table (leg_root uuid, member_id uuid)
language sql
stable
security definer
set search_path = public
as $$
  with recursive viewer_unit as (
    select p_user_id as id
    union
    select household_id from profiles where id = p_user_id and household_id is not null
    union
    select id from profiles where household_id = p_user_id
  ),
  tree as (
    select coalesce(p.household_id, p.id) as leg_root, p.id as member_id
    from profiles p
    where p.upline_id in (select id from viewer_unit)
      and p.id not in (select id from viewer_unit)
    union all
    select t.leg_root, p.id
    from profiles p
    join tree t on p.upline_id = t.member_id
  )
  select distinct leg_root, member_id from tree;
$$;

grant execute on function public.get_leg_members(uuid) to authenticated;

-- Every downline member tagged with how many layers below p_user_id
-- they are (1 = a direct recruit, 2 = their recruit, etc. - "layers,"
-- not "generations," per team terminology) - for the "N Layers Deep"
-- and Second Layer Growth badges, which care about depth rather than
-- which leg (unlike get_leg_members above). Same viewer_unit household
-- expansion as get_leg_members/is_upline_of, for the same reason.
create or replace function public.get_downline_with_depth(p_user_id uuid)
returns table (member_id uuid, depth int)
language sql
stable
security definer
set search_path = public
as $$
  with recursive viewer_unit as (
    select p_user_id as id
    union
    select household_id from profiles where id = p_user_id and household_id is not null
    union
    select id from profiles where household_id = p_user_id
  ),
  tree as (
    select p.id as member_id, 1 as depth
    from profiles p
    where p.upline_id in (select id from viewer_unit)
      and p.id not in (select id from viewer_unit)
    union all
    select p.id, t.depth + 1
    from profiles p
    join tree t on p.upline_id = t.member_id
  )
  select member_id, min(depth)::int as depth from tree group by member_id;
$$;

grant execute on function public.get_downline_with_depth(uuid) to authenticated;

-- Inserts one copy of the event per downline member (any level), each
-- owned by that member so it shows on their own calendar too, not just
-- the creator's. Security definer because the normal insert_own RLS
-- policy would otherwise only allow inserting rows for yourself.
--
-- Dropped and recreated (rather than a bare create or replace) since the
-- parameter list changed - Postgres treats a different signature as a
-- new overload, not a true replacement, which would leave the old
-- 4-argument version callable and stale.
drop function if exists public.broadcast_event_to_downline(text, text, timestamptz, uuid);
drop function if exists public.broadcast_event_to_downline(text, text, timestamptz, uuid, text, int);

-- Signature grew a trailing parameter (is_downline_candidate) - same
-- "new overload, not a true replace" reasoning as send_event_to_recipients
-- below, so the old 8-arg signature has to be dropped first.
drop function if exists public.broadcast_event_to_downline(text, text, timestamptz, uuid, text, int, int, text);

-- Added-parameter signature change is a new overload to Postgres, not a
-- true replace (same reasoning as send_event_to_recipients below) - drop
-- the old 9-arg signature explicitly so it doesn't linger alongside the
-- 11-arg one.
drop function if exists public.broadcast_event_to_downline(text, text, timestamptz, uuid, text, int, int, text, boolean);

create or replace function public.broadcast_event_to_downline(
  p_title text,
  p_notes text,
  p_event_at timestamptz,
  p_candidate_id uuid default null,
  p_event_type text default 'other',
  p_reminder_minutes_before int default 30,
  p_duration_minutes int default 30,
  p_event_timezone text default null,
  p_is_downline_candidate boolean default false,
  p_recurrence_freq text default 'none',
  p_recurrence_until timestamptz default null
)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  v_count int;
begin
  insert into calendar_events (
    user_id, creator_id, title, notes, event_at, candidate_id, scope,
    event_type, reminder_minutes_before, duration_minutes, event_timezone, is_downline_candidate,
    recurrence_freq, recurrence_until
  )
  select
    d.user_id, auth.uid(), p_title, p_notes, p_event_at, p_candidate_id, 'downline',
    p_event_type, p_reminder_minutes_before, p_duration_minutes, p_event_timezone, p_is_downline_candidate,
    p_recurrence_freq, p_recurrence_until
  from public.get_downline_user_ids(auth.uid()) d;
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

grant execute on function public.broadcast_event_to_downline(text, text, timestamptz, uuid, text, int, int, text, boolean, text, timestamptz) to authenticated;

-- Same idea as broadcast_event_to_downline, but to a caller-chosen subset
-- of their downline instead of all of it ("select a specific downline or
-- multiple specific downline" on the Add Event form). Filters
-- p_recipient_ids against get_downline_user_ids(auth.uid()) rather than
-- trusting the array outright - a tampered request can only ever narrow
-- to ids that are already legitimately this caller's downline, never
-- reach outside it.
--
-- Same drop-then-recreate reasoning as broadcast_event_to_downline above:
-- an added-parameter signature change is a new overload to Postgres, not
-- a true replace.
drop function if exists public.send_event_to_recipients(text, text, timestamptz, uuid[], uuid, text, int);
drop function if exists public.send_event_to_recipients(text, text, timestamptz, uuid[], uuid, text, int, int, text);
drop function if exists public.send_event_to_recipients(text, text, timestamptz, uuid[], uuid, text, int, int, text, boolean);

create or replace function public.send_event_to_recipients(
  p_title text,
  p_notes text,
  p_event_at timestamptz,
  p_recipient_ids uuid[],
  p_candidate_id uuid default null,
  p_event_type text default 'other',
  p_reminder_minutes_before int default 30,
  p_duration_minutes int default 30,
  p_event_timezone text default null,
  p_is_downline_candidate boolean default false,
  p_recurrence_freq text default 'none',
  p_recurrence_until timestamptz default null
)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  v_count int;
begin
  insert into calendar_events (
    user_id, creator_id, title, notes, event_at, candidate_id, scope,
    event_type, reminder_minutes_before, duration_minutes, event_timezone, is_downline_candidate,
    recurrence_freq, recurrence_until
  )
  select
    d.user_id, auth.uid(), p_title, p_notes, p_event_at, p_candidate_id, 'downline',
    p_event_type, p_reminder_minutes_before, p_duration_minutes, p_event_timezone, p_is_downline_candidate,
    p_recurrence_freq, p_recurrence_until
  from public.get_downline_user_ids(auth.uid()) d
  where d.user_id = any(p_recipient_ids);
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

grant execute on function public.send_event_to_recipients(text, text, timestamptz, uuid[], uuid, text, int, int, text, boolean, text, timestamptz) to authenticated;

-- Powers the "Upcoming" section of /prospect - any calendar_events row
-- tagged with this candidate (the existing "linked candidate" picker on
-- the Add Event form, or the "Book a Meeting" button on their Candidate
-- Roadmap card) shows up automatically in their code-gated view, same as
-- scheduling it in the app today already shows it on the rep's own
-- calendar. Callable by anon, same reasoning as
-- get_candidate_by_access_code above.
--
-- Deliberately does NOT return the event's own title or notes - both
-- are free text the IBO writes for their OWN calendar/reference (team
-- jargon like "QI1"/"QI2", internal reminders, another IBO's name if an
-- upline is filling in), never meant for the candidate to read. The
-- label shown here is always a generic, computed "Meeting with
-- {whoever booked it}" instead, regardless of whatever the event is
-- actually titled internally. Dropped first since the return shape
-- changed (title is now computed, notes is gone entirely) - `create or
-- replace` can't change a function's return type.
drop function if exists public.get_candidate_upcoming_events(text);
create or replace function public.get_candidate_upcoming_events(p_code text)
returns table (
  event_id uuid,
  title text,
  event_at timestamptz
)
language sql
stable
security definer
set search_path = public
as $$
  select
    e.id,
    'Meeting with ' || coalesce(nullif(trim(p.first_name), ''), 'your IBO'),
    e.event_at
  from calendar_events e
  join candidates c on c.id = e.candidate_id
  left join profiles p on p.id = e.creator_id
  where upper(c.access_code) = upper(p_code)
    and c.filtered_out = false
    and e.event_at >= now()
  order by e.event_at asc;
$$;

grant execute on function public.get_candidate_upcoming_events(text) to anon, authenticated;

-- Powers the "Book a Meeting" button on the Candidate Roadmap card
-- (both an IBO's own candidates, and a downline's candidate while
-- filling in for them - same "Filling In For" pattern already used for
-- candidate_questions/candidate_specific_resources). calendar_events'
-- own RLS only lets someone insert a row under their OWN user_id (or
-- their household's) - there's no upline exception on it, unlike the
-- select/update/delete policies - since a direct client insert has no
-- way to prove "I'm this candidate's upline" the way a join back to
-- candidates can. This function does that check itself (same
-- own/household/upline/admin shape as candidate_specific_resources'
-- insert policy above) and, security definer, inserts the event under
-- the candidate's actual owner - so it lands on the right person's
-- Calendar whether it's booked from their own Roadmap or an upline
-- filling in for them.
create or replace function public.book_candidate_meeting(
  p_candidate_id uuid,
  p_title text,
  p_notes text,
  p_event_at timestamptz,
  p_duration_minutes int default 30,
  p_event_timezone text default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_owner_id uuid;
  v_event_id uuid;
begin
  select user_id into v_owner_id from candidates where id = p_candidate_id;
  if v_owner_id is null then
    raise exception 'Candidate not found.';
  end if;

  if not (
    v_owner_id = auth.uid()
    or v_owner_id = (select household_id from profiles where id = auth.uid())
    or public.is_upline_of(auth.uid(), v_owner_id)
    or public.is_app_admin()
  ) then
    raise exception 'Not authorized to book a meeting for this candidate.';
  end if;

  insert into calendar_events (
    user_id, creator_id, title, notes, event_at, candidate_id, scope,
    event_type, reminder_minutes_before, duration_minutes, event_timezone, is_downline_candidate
  )
  values (
    v_owner_id, auth.uid(), p_title, p_notes, p_event_at, p_candidate_id, 'private',
    'meeting', 30, p_duration_minutes, p_event_timezone,
    -- Already worked out above whether this is the caller's own/household
    -- candidate or a downline's while filling in - reused here instead of
    -- asking the caller to say so separately (they may not even know this
    -- app tracks the distinction).
    not (
      v_owner_id = auth.uid()
      or v_owner_id = (select household_id from profiles where id = auth.uid())
    )
  )
  returning id into v_event_id;

  return v_event_id;
end;
$$;

grant execute on function public.book_candidate_meeting(uuid, text, text, timestamptz, int, text) to authenticated;

-- ============================================================
-- 14b. GOOGLE CALENDAR SYNC — removed
-- Built, then scrapped before real rollout: Google's OAuth verification
-- caps an unverified app at 100 test users for its entire lifetime, and
-- this team already exceeds that, so every member would eventually have
-- needed the app formally verified by Google (a custom domain, a hosted
-- privacy policy, and a multi-week review) just to keep connecting
-- Calendar accounts. Not worth it for one feature. These drops clean up
-- an already-deployed copy of the tables/trigger this used to create;
-- harmless to re-run if they're already gone.
-- ============================================================
drop trigger if exists calendar_events_queue_google_deletes on calendar_events;
drop function if exists public.queue_google_deletes_for_event();
drop table if exists calendar_google_pending_deletes;
drop table if exists calendar_event_google_links;
drop table if exists google_oauth_states;
drop table if exists google_calendar_connections;
drop trigger if exists calendar_events_set_updated_at on calendar_events;
drop function if exists public.set_calendar_events_updated_at();
alter table calendar_events drop column if exists updated_at;

-- ============================================================
-- 15. COMPANY EVENTS (standing, recurring team events)
--
-- Unlike broadcast_event_to_downline (a one-time push to whoever is
-- currently in your downline), a company event is a standing rule: it
-- goes out to every current member right away, AND handle_new_user()
-- above copies every still-upcoming company event onto any new
-- signup's calendar automatically, from here on.
-- ============================================================
create table if not exists company_events (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  notes text not null default '',
  event_at timestamptz not null,
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  unique (title, event_at)
);

alter table company_events enable row level security;

drop policy if exists "company_events_select_all" on company_events;
create policy "company_events_select_all" on company_events
for select using (true);

drop policy if exists "company_events_insert_admin" on company_events;
create policy "company_events_insert_admin" on company_events
for insert with check (public.is_app_admin());

drop policy if exists "company_events_update_admin" on company_events;
create policy "company_events_update_admin" on company_events
for update using (public.is_app_admin()) with check (public.is_app_admin());

drop policy if exists "company_events_delete_admin" on company_events;
create policy "company_events_delete_admin" on company_events
for delete using (public.is_app_admin());

-- Admin-only: records the standing rule (company_events, for future
-- signups) AND immediately broadcasts it to every current member's
-- calendar (on conflict do nothing, so re-running with the same
-- title+time never double-books anyone).
create or replace function public.add_company_event(
  p_title text,
  p_notes text,
  p_event_at timestamptz
)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  v_count int;
begin
  if not public.is_app_admin() then
    raise exception 'Only an admin can add a company event.';
  end if;

  insert into company_events (title, notes, event_at, created_by)
  values (p_title, p_notes, p_event_at, auth.uid())
  on conflict (title, event_at) do update set notes = excluded.notes;

  insert into calendar_events (user_id, creator_id, title, notes, event_at, scope)
  select p.id, auth.uid(), p_title, p_notes, p_event_at, 'downline'
  from profiles p
  where not exists (
    select 1 from calendar_events e
    where e.user_id = p.id and e.title = p_title and e.event_at = p_event_at
  );
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

grant execute on function public.add_company_event(text, text, timestamptz) to authenticated;

-- Admin-only: removes the standing rule so future signups stop getting
-- it. Does not retroactively pull it off anyone's calendar who already
-- has it (they can remove their own copy the same way as any other
-- event, via the existing delete button).
create or replace function public.remove_company_event(p_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_app_admin() then
    raise exception 'Only an admin can remove a company event.';
  end if;

  delete from company_events where id = p_id;
end;
$$;

grant execute on function public.remove_company_event(uuid) to authenticated;

-- ============================================================
-- 16. TEAM EVENT ALBUMS (photo/video gallery for past events)
-- Deliberately independent of company_events above (which are
-- upcoming/standing calendar events an admin schedules ahead of time) -
-- an album is something an admin creates AFTER an event has already
-- happened, purely to hang a photo/video gallery off of, with its own
-- title and date. Visible to everyone; only an admin can create albums
-- or upload/remove media.
--
-- event_photos (photo-only, tied to company_events) never shipped to
-- any real database, so it's dropped outright rather than migrated -
-- nothing to preserve.
-- ============================================================
drop table if exists event_photos;

create table if not exists team_event_albums (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  event_date date not null default current_date,
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);

alter table team_event_albums enable row level security;

drop policy if exists "team_event_albums_select_all" on team_event_albums;
create policy "team_event_albums_select_all" on team_event_albums
for select using (true);

drop policy if exists "team_event_albums_insert_admin" on team_event_albums;
create policy "team_event_albums_insert_admin" on team_event_albums
for insert with check (public.is_app_admin());

drop policy if exists "team_event_albums_update_admin" on team_event_albums;
create policy "team_event_albums_update_admin" on team_event_albums
for update using (public.is_app_admin()) with check (public.is_app_admin());

drop policy if exists "team_event_albums_delete_admin" on team_event_albums;
create policy "team_event_albums_delete_admin" on team_event_albums
for delete using (public.is_app_admin());

-- One row per uploaded photo or video, tied to an album. storage_path is
-- kept alongside media_url so a delete can clean up the actual storage
-- object, not just the row.
create table if not exists event_media (
  id uuid primary key default gen_random_uuid(),
  album_id uuid not null references team_event_albums(id) on delete cascade,
  storage_path text not null,
  media_url text not null,
  media_type text not null default 'photo',
  caption text not null default '',
  uploaded_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);

alter table event_media drop constraint if exists event_media_media_type_check;
alter table event_media add constraint event_media_media_type_check check (
  media_type in ('photo', 'video')
);

alter table event_media enable row level security;

drop policy if exists "event_media_select_all" on event_media;
create policy "event_media_select_all" on event_media
for select using (true);

drop policy if exists "event_media_insert_admin" on event_media;
create policy "event_media_insert_admin" on event_media
for insert with check (public.is_app_admin());

drop policy if exists "event_media_update_admin" on event_media;
create policy "event_media_update_admin" on event_media
for update using (public.is_app_admin()) with check (public.is_app_admin());

drop policy if exists "event_media_delete_admin" on event_media;
create policy "event_media_delete_admin" on event_media
for delete using (public.is_app_admin());

-- Only admins can upload photos/videos (event_media insert is admin-only
-- above), so uploaded_by can't tell who actually showed up - same "no
-- other way to know" gap book_completions solved for reading. One tap
-- on an album from a regular member logs that they were there;
-- household-shareable, no upline fill-in (attending isn't something an
-- upline does on a downline's behalf), same shape as book_completions.
create table if not exists event_attendances (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  album_id uuid not null references team_event_albums(id) on delete cascade,
  created_at timestamptz not null default now(),
  unique (user_id, album_id)
);

alter table event_attendances enable row level security;

drop policy if exists "event_attendances_select_own_or_upline_or_admin" on event_attendances;
create policy "event_attendances_select_own_or_upline_or_admin" on event_attendances for select using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

drop policy if exists "event_attendances_insert_own" on event_attendances;
create policy "event_attendances_insert_own" on event_attendances for insert with check (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
);

drop policy if exists "event_attendances_delete_own" on event_attendances;
create policy "event_attendances_delete_own" on event_attendances for delete using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
);

-- Public-read storage bucket for the actual photo/video files, same
-- pattern as the avatars bucket - but uploads/deletes are admin-only
-- here rather than per-user-folder, since only an admin manages this
-- gallery.
insert into storage.buckets (id, name, public)
values ('event-media', 'event-media', true)
on conflict (id) do nothing;

-- Drop-if-exists guards for the previous (photo-only, company_events-
-- linked) version of this feature's bucket policies, in case that SQL
-- was ever run against a real database before this redesign.
drop policy if exists "event_photos_bucket_public_read" on storage.objects;
drop policy if exists "event_photos_bucket_insert_admin" on storage.objects;
drop policy if exists "event_photos_bucket_delete_admin" on storage.objects;

drop policy if exists "event_media_bucket_public_read" on storage.objects;
create policy "event_media_bucket_public_read" on storage.objects for select
using (bucket_id = 'event-media');

drop policy if exists "event_media_bucket_insert_admin" on storage.objects;
create policy "event_media_bucket_insert_admin" on storage.objects for insert
with check (bucket_id = 'event-media' and public.is_app_admin());

drop policy if exists "event_media_bucket_delete_admin" on storage.objects;
create policy "event_media_bucket_delete_admin" on storage.objects for delete
using (bucket_id = 'event-media' and public.is_app_admin());

-- ============================================================
-- Info Session (IS1/IS2): in person vs. virtual, and if virtual,
-- picking one of a fixed set of recurring weekly webinar slots (see
-- VIRTUAL_WEBINAR_SLOTS in lib/constants.ts) and marking it watched.
-- IS1 and IS2 are two separate real-world sessions a candidate attends
-- at two different points in the process, so each gets its own
-- independent set of columns rather than sharing one.
-- ============================================================
alter table candidates add column if not exists is1_session_mode text check (is1_session_mode in ('in_person', 'virtual'));
alter table candidates add column if not exists is1_webinar_slot text;
alter table candidates add column if not exists is1_webinar_selected_at timestamptz;
alter table candidates add column if not exists is1_watched boolean not null default false;
alter table candidates add column if not exists is1_watched_at timestamptz;

alter table candidates add column if not exists is2_session_mode text check (is2_session_mode in ('in_person', 'virtual'));
alter table candidates add column if not exists is2_webinar_slot text;
alter table candidates add column if not exists is2_webinar_selected_at timestamptz;
alter table candidates add column if not exists is2_watched boolean not null default false;
alter table candidates add column if not exists is2_watched_at timestamptz;

-- "How Does an IBO Earn Income" video: a single fixed video (not an
-- IBO-chosen session mode like IS1/IS2 above), shown by default once a
-- candidate reaches FU1 (step 4) - same one-way "watched" lock as
-- IS1/IS2, so it disappears from /prospect for good the moment they
-- mark it watched. Three knobs on top of that, all folded into the
-- single fu1_video_active computed column below rather than making the
-- client re-derive "should this actually show" from four separate
-- facts:
--   - fu1_video_reveal_step (per-candidate): which step to start
--     showing it at - an IBO can send it earlier than FU1 for a
--     candidate they think is ready sooner (see the check constraint
--     below; capped at FU1 itself, not later - "earlier," not "later").
--   - fu1_video_enabled (per-candidate): the IBO's call to turn it off
--     entirely for one candidate, same as choosing an IS1/IS2 mode.
--   - app_settings.fu1_video_enabled (team-wide): an admin kill switch
--     for the whole feature, see app_settings below.
alter table candidates add column if not exists fu1_video_watched boolean not null default false;
alter table candidates add column if not exists fu1_video_watched_at timestamptz;
alter table candidates add column if not exists fu1_video_enabled boolean not null default true;

-- Which step to start showing it at - defaults to FU1 (4) but an IBO can
-- send it earlier for a candidate they think is ready sooner. Column
-- name kept as "fu1_video_*" throughout even though it's no longer
-- locked to FU1 specifically - only the display name ("How Does an IBO
-- Earn Income") is user-facing; renaming the columns/functions too would
-- just be churn for no behavior change.
alter table candidates add column if not exists fu1_video_reveal_step int not null default 4;
alter table candidates drop constraint if exists candidates_fu1_video_reveal_step_check;
alter table candidates add constraint candidates_fu1_video_reveal_step_check
  check (fu1_video_reveal_step between 0 and 4);

-- Single-row app-wide settings table - same singleton pattern as
-- info_session_flyer above (id boolean primary key default true, a
-- check constraint enforcing exactly one row). Starts with just the FU1
-- video's team-wide switch; future admin-level toggles can grow here as
-- columns instead of a new table each time.
create table if not exists app_settings (
  id boolean primary key default true,
  fu1_video_enabled boolean not null default true,
  constraint app_settings_singleton check (id)
);

insert into app_settings (id) values (true) on conflict (id) do nothing;

alter table app_settings enable row level security;

drop policy if exists "app_settings_read_all" on app_settings;
create policy "app_settings_read_all" on app_settings for select using (true);

drop policy if exists "app_settings_update_admin" on app_settings;
create policy "app_settings_update_admin" on app_settings
for update using (public.is_app_admin()) with check (public.is_app_admin());

-- get_candidate_by_access_code now also returns IS1/IS2/FU1 state so
-- /prospect can render the right card - dropped first since the return
-- table shape is changing.
drop function if exists public.get_candidate_by_access_code(text);
create or replace function public.get_candidate_by_access_code(p_code text)
returns table (
  candidate_id uuid,
  candidate_name text,
  current_step int,
  launched boolean,
  inviter_first_name text,
  inviter_last_name text,
  is1_session_mode text,
  is1_webinar_slot text,
  is1_watched boolean,
  is2_session_mode text,
  is2_webinar_slot text,
  is2_watched boolean,
  fu1_video_watched boolean,
  fu1_video_active boolean
)
language sql
stable
security definer
set search_path = public
as $$
  select c.id, c.name, c.current_step, c.launched, p.first_name, p.last_name,
    c.is1_session_mode, c.is1_webinar_slot, c.is1_watched,
    c.is2_session_mode, c.is2_webinar_slot, c.is2_watched,
    c.fu1_video_watched,
    (
      c.current_step >= c.fu1_video_reveal_step
      and c.fu1_video_enabled
      and not c.fu1_video_watched
      and coalesce((select s.fu1_video_enabled from app_settings s limit 1), true)
    )
  from candidates c
  join profiles p on p.id = c.creator_id
  where upper(c.access_code) = upper(p_code) and c.filtered_out = false;
$$;

grant execute on function public.get_candidate_by_access_code(text) to anon, authenticated;

-- Choosing in-person vs. virtual, and which specific webinar, is the
-- IBO's call (they're the one who knows how the actual conversation
-- with the candidate went) - made directly on the Candidate Roadmap as
-- a normal authenticated update to their own candidates row, covered by
-- the existing candidates RLS (owner/household/admin), no RPC needed.
-- These two anon RPCs from an earlier version of this feature (where
-- the candidate picked their own mode/webinar in /prospect) are no
-- longer used - dropped here in case that version was ever run.
drop function if exists public.set_candidate_info_session_mode(text, text, text);
drop function if exists public.select_candidate_virtual_webinar(text, text, text);

-- Candidate self-service: marking it watched is the one part only the
-- candidate can honestly report, so this stays anon-callable and scoped
-- purely by access_code, same as the other /prospect RPCs.
create or replace function public.mark_candidate_virtual_watched(p_code text, p_step text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_step = 'is1' then
    update candidates set is1_watched = true, is1_watched_at = coalesce(is1_watched_at, now())
    where upper(access_code) = upper(p_code) and filtered_out = false;
  elsif p_step = 'is2' then
    update candidates set is2_watched = true, is2_watched_at = coalesce(is2_watched_at, now())
    where upper(access_code) = upper(p_code) and filtered_out = false;
  elsif p_step = 'fu1' then
    update candidates set fu1_video_watched = true, fu1_video_watched_at = coalesce(fu1_video_watched_at, now())
    where upper(access_code) = upper(p_code) and filtered_out = false;
  else
    raise exception 'invalid step';
  end if;
end;
$$;

grant execute on function public.mark_candidate_virtual_watched(text, text) to anon, authenticated;

-- A permanent library of Info Session speaker flyers - each speaker's
-- graphic is uploaded once, ever, and stays saved here so a new week
-- with a repeat speaker is just picking their name again, not
-- re-uploading the same image. Admin-managed since it's one shared
-- library for the whole team, not per-IBO.
create table if not exists info_session_speakers (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  image_url text not null,
  created_at timestamptz not null default now()
);

alter table info_session_speakers enable row level security;

drop policy if exists "info_session_speakers_read_all" on info_session_speakers;
create policy "info_session_speakers_read_all" on info_session_speakers for select using (true);

drop policy if exists "info_session_speakers_insert_admin" on info_session_speakers;
create policy "info_session_speakers_insert_admin" on info_session_speakers
for insert with check (public.is_app_admin());

drop policy if exists "info_session_speakers_update_admin" on info_session_speakers;
create policy "info_session_speakers_update_admin" on info_session_speakers
for update using (public.is_app_admin()) with check (public.is_app_admin());

drop policy if exists "info_session_speakers_delete_admin" on info_session_speakers;
create policy "info_session_speakers_delete_admin" on info_session_speakers
for delete using (public.is_app_admin());

-- Single admin-managed "who's speaking this week" pointer into the
-- library above - one shared row for the whole team (not per-IBO),
-- since it's one physical weekly event. Was previously its own
-- image_url/speaker_name pair uploaded fresh every week; now it's just
-- a pointer, so picking the speaker is the only weekly action.
create table if not exists info_session_flyer (
  id boolean primary key default true,
  speaker_id uuid references info_session_speakers(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  updated_at timestamptz not null default now(),
  constraint info_session_flyer_singleton check (id)
);

alter table info_session_flyer drop column if exists image_url;
alter table info_session_flyer drop column if exists speaker_name;
alter table info_session_flyer add column if not exists speaker_id uuid references info_session_speakers(id) on delete set null;

insert into info_session_flyer (id) values (true) on conflict (id) do nothing;

alter table info_session_flyer enable row level security;

drop policy if exists "info_session_flyer_read_all" on info_session_flyer;
create policy "info_session_flyer_read_all" on info_session_flyer for select using (true);

drop policy if exists "info_session_flyer_update_admin" on info_session_flyer;
create policy "info_session_flyer_update_admin" on info_session_flyer
for update using (public.is_app_admin()) with check (public.is_app_admin());

-- Powers /prospect's in-person flyer card - callable by anon. Return
-- shape is unchanged from the old per-week version, so nothing on the
-- reading side needed to change, only how the image gets there.
create or replace function public.get_current_info_session_flyer()
returns table (image_url text, speaker_name text)
language sql
stable
security definer
set search_path = public
as $$
  select s.image_url, s.name
  from info_session_flyer f
  join info_session_speakers s on s.id = f.speaker_id
  where f.id = true;
$$;

grant execute on function public.get_current_info_session_flyer() to anon, authenticated;

-- Public-read storage bucket for speaker flyer images, admin-only
-- upload - same pattern as event-media.
insert into storage.buckets (id, name, public)
values ('info-session-flyer', 'info-session-flyer', true)
on conflict (id) do nothing;

drop policy if exists "info_session_flyer_bucket_public_read" on storage.objects;
create policy "info_session_flyer_bucket_public_read" on storage.objects for select
using (bucket_id = 'info-session-flyer');

drop policy if exists "info_session_flyer_bucket_insert_admin" on storage.objects;
create policy "info_session_flyer_bucket_insert_admin" on storage.objects for insert
with check (bucket_id = 'info-session-flyer' and public.is_app_admin());

drop policy if exists "info_session_flyer_bucket_update_admin" on storage.objects;
create policy "info_session_flyer_bucket_update_admin" on storage.objects for update
using (bucket_id = 'info-session-flyer' and public.is_app_admin());

drop policy if exists "info_session_flyer_bucket_delete_admin" on storage.objects;
create policy "info_session_flyer_bucket_delete_admin" on storage.objects for delete
using (bucket_id = 'info-session-flyer' and public.is_app_admin());

-- ============================================================
-- Candidate resource completion tracking: lets the candidate check off
-- each resource (default step resources, per-IBO overrides, and
-- candidate-specific sends alike) as they finish it, so both they and
-- their IBO can see what's actually been done vs. still outstanding.
-- Keyed by the resource's label rather than a foreign key, since
-- default/override resources aren't rows in any table (they're plain
-- data in lib/constants.ts) - label is already the unique identifier
-- candidate_resource_overrides' own "remove" matching relies on, so
-- reusing it here doesn't introduce a new assumption.
-- ============================================================
create table if not exists candidate_resource_completions (
  id uuid primary key default gen_random_uuid(),
  candidate_id uuid not null references candidates(id) on delete cascade,
  resource_label text not null,
  completed_at timestamptz not null default now(),
  unique (candidate_id, resource_label)
);

alter table candidate_resource_completions enable row level security;

-- Read-only for the IBO/upline/admin side - same self/household/upline/
-- admin visibility as candidate_specific_resources, via a join back to
-- the candidate's own row.
drop policy if exists "select_own_or_upline_or_admin" on candidate_resource_completions;
create policy "select_own_or_upline_or_admin" on candidate_resource_completions for select using (
  exists (
    select 1 from candidates c
    where c.id = candidate_resource_completions.candidate_id
      and (
        c.user_id = auth.uid()
        or c.user_id = (select household_id from profiles where id = auth.uid())
        or public.is_upline_of(auth.uid(), c.user_id)
        or public.is_app_admin()
      )
  )
);

-- Powers /prospect's checkboxes - callable by anon for the same reason
-- every other /prospect RPC is.
create or replace function public.get_candidate_resource_completions(p_code text)
returns table (resource_label text)
language sql
stable
security definer
set search_path = public
as $$
  select r.resource_label
  from candidate_resource_completions r
  join candidates c on c.id = r.candidate_id
  where upper(c.access_code) = upper(p_code) and c.filtered_out = false;
$$;

grant execute on function public.get_candidate_resource_completions(text) to anon, authenticated;

-- Toggles one resource on/off for this candidate - unlike Info Session's
-- "watched" flag, this is meant to stay correctable (a candidate can
-- un-check something they clicked by mistake), so it's a plain toggle
-- rather than a one-way lock. Returns the resource's new completed
-- state so the client doesn't need a second round trip to confirm it.
create or replace function public.toggle_candidate_resource_completion(p_code text, p_label text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_candidate_id uuid;
  v_existed boolean;
begin
  select id into v_candidate_id from candidates where upper(access_code) = upper(p_code) and filtered_out = false;
  if v_candidate_id is null then
    raise exception 'invalid code';
  end if;

  select exists(
    select 1 from candidate_resource_completions
    where candidate_id = v_candidate_id and resource_label = p_label
  ) into v_existed;

  if v_existed then
    delete from candidate_resource_completions
    where candidate_id = v_candidate_id and resource_label = p_label;
    return false;
  else
    insert into candidate_resource_completions (candidate_id, resource_label)
    values (v_candidate_id, p_label);
    return true;
  end if;
end;
$$;

grant execute on function public.toggle_candidate_resource_completion(text, text) to anon, authenticated;

-- ============================================================
-- Candidate Questions: a running list a candidate can jot questions into
-- throughout the whole interview process (not tied to any one step), so
-- something that occurs to them between meetings doesn't get forgotten
-- by the time they're actually face to face with their IBO again. The
-- IBO/upline/admin side is read+mark-answered+delete only via normal
-- authenticated CRUD (same as candidate_specific_resources); adding one
-- is candidate-only, via the anon RPC below.
-- ============================================================
create table if not exists candidate_questions (
  id uuid primary key default gen_random_uuid(),
  candidate_id uuid not null references candidates(id) on delete cascade,
  question text not null,
  answered boolean not null default false,
  created_at timestamptz not null default now()
);

alter table candidate_questions enable row level security;

drop policy if exists "select_own_or_upline_or_admin" on candidate_questions;
create policy "select_own_or_upline_or_admin" on candidate_questions for select using (
  exists (
    select 1 from candidates c
    where c.id = candidate_questions.candidate_id
      and (
        c.user_id = auth.uid()
        or c.user_id = (select household_id from profiles where id = auth.uid())
        or public.is_upline_of(auth.uid(), c.user_id)
        or public.is_app_admin()
      )
  )
);

-- Marking a question answered (after actually discussing it) is the only
-- IBO-side write - no insert policy here since a candidate's own RPC
-- below is the only way a row gets created.
drop policy if exists "update_own_or_upline_or_admin" on candidate_questions;
create policy "update_own_or_upline_or_admin" on candidate_questions for update using (
  exists (
    select 1 from candidates c
    where c.id = candidate_questions.candidate_id
      and (
        c.user_id = auth.uid()
        or c.user_id = (select household_id from profiles where id = auth.uid())
        or public.is_upline_of(auth.uid(), c.user_id)
        or public.is_app_admin()
      )
  )
);

drop policy if exists "delete_own_or_upline_or_admin" on candidate_questions;
create policy "delete_own_or_upline_or_admin" on candidate_questions for delete using (
  exists (
    select 1 from candidates c
    where c.id = candidate_questions.candidate_id
      and (
        c.user_id = auth.uid()
        or c.user_id = (select household_id from profiles where id = auth.uid())
        or public.is_upline_of(auth.uid(), c.user_id)
        or public.is_app_admin()
      )
  )
);

-- Powers /prospect's question list - callable by anon for the same
-- reason every other /prospect RPC is.
create or replace function public.get_candidate_questions(p_code text)
returns table (id uuid, question text, answered boolean, created_at timestamptz)
language sql
stable
security definer
set search_path = public
as $$
  select q.id, q.question, q.answered, q.created_at
  from candidate_questions q
  join candidates c on c.id = q.candidate_id
  where upper(c.access_code) = upper(p_code) and c.filtered_out = false
  order by q.created_at asc;
$$;

grant execute on function public.get_candidate_questions(text) to anon, authenticated;

create or replace function public.add_candidate_question(p_code text, p_question text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_candidate_id uuid;
begin
  if trim(coalesce(p_question, '')) = '' then
    raise exception 'Question cannot be empty.';
  end if;

  select id into v_candidate_id from candidates where upper(access_code) = upper(p_code) and filtered_out = false;
  if v_candidate_id is null then
    raise exception 'invalid code';
  end if;

  insert into candidate_questions (candidate_id, question) values (v_candidate_id, trim(p_question));
end;
$$;

grant execute on function public.add_candidate_question(text, text) to anon, authenticated;

-- Lets a candidate undo a mis-typed or since-irrelevant question of
-- their own - scoped to p_code so one candidate can't remove another's
-- (the id alone wouldn't otherwise prove ownership for an anon caller).
create or replace function public.remove_candidate_question(p_code text, p_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from candidate_questions q
  using candidates c
  where q.candidate_id = c.id
    and upper(c.access_code) = upper(p_code)
    and c.filtered_out = false
    and q.id = p_id;
end;
$$;

grant execute on function public.remove_candidate_question(text, uuid) to anon, authenticated;

-- ============================================================
-- Optional Resources: a shared, admin-managed library of podcasts/
-- articles/etc. that any IBO can choose to send - either as a one-off to
-- a specific candidate (candidate_specific_resources) or added to their
-- own automatic per-step defaults (candidate_resource_overrides) - so
-- picking one is a couple of taps instead of retyping the title/detail/
-- link from scratch every time. Read-only for every IBO; only an admin
-- manages what's actually in the library.
-- ============================================================
create table if not exists optional_resources (
  id uuid primary key default gen_random_uuid(),
  label text not null,
  detail text not null default '',
  url text,
  estimate text,
  created_at timestamptz not null default now()
);

-- Splits the library into easy-to-browse groups (Audios / Reading /
-- Other) instead of one long alphabetical list, now that it's grown
-- past a handful of hand-typed entries - existing rows default to
-- 'reading'; reclassify any of those from the Optional Resources
-- Library card in the app. 'other' is for anything that isn't cleanly
-- one or the other - a worksheet, a video, something bundled with both
-- a document and an audio.
alter table optional_resources add column if not exists kind text not null default 'reading';
alter table optional_resources drop constraint if exists optional_resources_kind_check;
alter table optional_resources add constraint optional_resources_kind_check check (kind in ('audio', 'reading', 'other'));

alter table optional_resources enable row level security;

drop policy if exists "optional_resources_read_all" on optional_resources;
create policy "optional_resources_read_all" on optional_resources for select using (true);

drop policy if exists "optional_resources_insert_admin" on optional_resources;
create policy "optional_resources_insert_admin" on optional_resources
for insert with check (public.is_app_admin());

drop policy if exists "optional_resources_update_admin" on optional_resources;
create policy "optional_resources_update_admin" on optional_resources
for update using (public.is_app_admin()) with check (public.is_app_admin());

drop policy if exists "optional_resources_delete_admin" on optional_resources;
create policy "optional_resources_delete_admin" on optional_resources
for delete using (public.is_app_admin());

-- One-time seed so this doesn't have to be re-typed in the app - safe to
-- re-run (the whole point of this file), since it only inserts when a
-- row with this exact label doesn't already exist. Feel free to delete
-- this block once it's landed, or add more the same way, or just use the
-- Optional Resources Library card in the app going forward.
insert into optional_resources (label, detail, url, estimate)
select
  'New Emeralds - Kopecky',
  '',
  'https://www.dropbox.com/scl/fi/4p8rkrsgsyjt4d87mq64m/New-Emeralds-Kopecky-S07-1054-AUD.mp3?rlkey=w6uqbsw3wfdzbog8j9pfgfdt3&st=dejo2pdp&dl=0',
  '38:48'
where not exists (
  select 1 from optional_resources where label = 'New Emeralds - Kopecky'
);

-- One-time seed: every default Candidate/Onboarding resource that has a
-- real link, copied into the shared library so any IBO can also send one
-- of these (e.g. an onboarding resource to a candidate, or vice versa) when
-- there's a gap between meetings - not just the items IBOs have typed in by
-- hand so far. Safe to re-run (only inserts when a row with this exact label
-- doesn't already exist). Internal in-app links (e.g. /library?tab=...) are
-- deliberately excluded - not something to send to a candidate or teammate.
insert into optional_resources (label, detail, url, estimate)
select '📄 Summary: Business of the 21st Century', 'By Robert Kiyosaki.', 'https://www.dropbox.com/scl/fi/i8w3xa044x2ulwsdz3dhf/FILE_5085.pdf?rlkey=6usnhsbvivt23l5loggb528jr&st=9x5tos9p&dl=0', '~20 min read'
where not exists (select 1 from optional_resources where label = '📄 Summary: Business of the 21st Century');

insert into optional_resources (label, detail, url, estimate)
select '📰 What Is Network Marketing?', 'Entrepreneur.com', 'https://www.entrepreneur.com/building-a-business/marketing/types-of-marketing/what-is-network-marketing', '~5 min read'
where not exists (select 1 from optional_resources where label = '📰 What Is Network Marketing?');

insert into optional_resources (label, detail, url, estimate)
select '📰 Why Gen Z Is Betting on Direct Selling', 'Entrepreneur.com — and why that matters for the future of work.', 'https://apac.entrepreneur.com/news-and-trends/why-gen-z-is-betting-on-direct-selling-and-why-that-matters/498981', '~5 min read'
where not exists (select 1 from optional_resources where label = '📰 Why Gen Z Is Betting on Direct Selling');

insert into optional_resources (label, detail, url, estimate)
select '🎧 Digital Flea Market of Dreams', 'Podcast by John Resch.', 'https://www.dropbox.com/scl/fi/hweysii7kmg5bouqffb0h/Digital-Flea-Market-of-Dreams.m4a?rlkey=1xj0oe66ffhew7i34rx7aau5d&st=0ako2bu6&dl=0', '~17 min listen'
where not exists (select 1 from optional_resources where label = '🎧 Digital Flea Market of Dreams');

insert into optional_resources (label, detail, url, estimate)
select '📖 The Go-Giver', 'A Little Story About a Powerful Business Idea.', 'https://static1.squarespace.com/static/60393221d492e05ee012873d/t/6a0a719fcc48ee3edc7304e8/1779069345436/The+Go-Giver_+A+Little+Story+About+a+Powerful+Business+Idea.pdf', '~2 hr read'
where not exists (select 1 from optional_resources where label = '📖 The Go-Giver');

insert into optional_resources (label, detail, url, estimate)
select '🎧 How Do You Want to Live?', 'By Alex and Laura Angle.', 'https://www.dropbox.com/scl/fi/y4p9por067phvvbqrth1c/How-Do-You-Want-to-LIve-S15-1349-AUD.mp3?rlkey=j4oac7vz8tn7l11uac6oen2nx&st=q3gf0eho&dl=0', '~1 hr 12 min listen'
where not exists (select 1 from optional_resources where label = '🎧 How Do You Want to Live?');

insert into optional_resources (label, detail, url, estimate)
select '🎧 Financial Stability of the 21st Century', 'By Greg Duncan.', 'https://www.dropbox.com/scl/fi/3nyufs0dzu18631ipdws4/NLA-Financial-Stability-in-the-21st-Century-L15-1347-AUD.mp3?rlkey=k6jfttm6qu2yu7vdeahjwjw7d&st=w6aj44pc&dl=0', '~1 hr 19 min listen'
where not exists (select 1 from optional_resources where label = '🎧 Financial Stability of the 21st Century');

insert into optional_resources (label, detail, url, estimate)
select '📄 The 25 Laws of Doing the Impossible', 'By Patrick Bet-David.', 'https://www.patrickbetdavid.com/wp-content/uploads/2014/09/Doing-the-Impossible-by-Patrick-Bet-David.pdf', '~2 hr read'
where not exists (select 1 from optional_resources where label = '📄 The 25 Laws of Doing the Impossible');

insert into optional_resources (label, detail, url, estimate)
select '🎧 List Ditto Associate', 'A Successful Business Start — by Dirk and Laura Taylor.', 'https://www.dropbox.com/scl/fi/aqva3wgmylgqtbrmq1cuk/NLA-List-Ditto-Associate-A-Successful-Business-Start-L15-1599-AUD.mp3?rlkey=q7qwyzqhltsvriaxjxxdnuvsw&st=xwloolsq&dl=0', '~42 min listen'
where not exists (select 1 from optional_resources where label = '🎧 List Ditto Associate');

insert into optional_resources (label, detail, url, estimate)
select '🎧 Dissatisfied', 'By Manny Winston.', 'https://www.dropbox.com/scl/fi/0qwvy8fjneyujka5ktol4/Dissatisfied-L16-1961-AUD.mp3?rlkey=bfht15w18iks4d3ol055sh320&st=yjzjnrzh&dl=0', '~26 min listen'
where not exists (select 1 from optional_resources where label = '🎧 Dissatisfied');

insert into optional_resources (label, detail, url, estimate)
select '🎧 At the Highest Level', 'By Mark Nathan.', 'https://www.dropbox.com/scl/fi/uqu8f0lafz9pgt3n8lmln/NLA-At-the-Highest-Level-L14-1058-AUD.mp3?rlkey=3dns0ztlonxxb825akxy2ef88&st=y06uv48f&dl=0', '~50 min listen'
where not exists (select 1 from optional_resources where label = '🎧 At the Highest Level');

insert into optional_resources (label, detail, url, estimate)
select '🎧 Excited to Confident', 'Audio by Alex and Laura Angle — listen before your Budget Session.', 'https://www.dropbox.com/scl/fi/nem1bqacjnfo4r3mtgraa/Excited-to-Confident-L22-3613-AUD.mp3?rlkey=0z1shlbvk28ndg7tfuk0p64za&st=revpnfob&dl=0', null
where not exists (select 1 from optional_resources where label = '🎧 Excited to Confident');

insert into optional_resources (label, detail, url, estimate)
select '📋 Homework: Budget Worksheet & Audio', 'Listen to the audio explaining how to fill out the budget, then bring your completed budget to your next meeting with your coach.', 'https://www.dropbox.com/scl/fo/9provgioq5ijeudeaebt1/ACExQWjHLo9nFbsXm8gUBYE?rlkey=k2kadsk4wmc9h0am8nn13lxl1&st=8u9146yf&dl=0', null
where not exists (select 1 from optional_resources where label = '📋 Homework: Budget Worksheet & Audio');

insert into optional_resources (label, detail, url, estimate)
select '🎥 Budgeting Talk', 'Video by Michael and Ashley Koebel.', 'https://onedrive.live.com/?qt=allmyphotos&photosData=%2Fshare%2FC3BD18A001D78AD7%218727%3Fithint%3Dvideo%26e%3DeP7aU4%26migratedtospo%3Dtrue&cid=C3BD18A001D78AD7&id=C3BD18A001D78AD7%218727&redeem=aHR0cHM6Ly8xZHJ2Lm1zL3YvYy9jM2JkMThhMDAxZDc4YWQ3L0VkZUsxd0dnR0wwZ2dNTVhJZ0FBQUFBQlhDNURySjFva0FrNF9jYXRWQWs1aEE%5FZT1lUDdhVTQ&v=photos', null
where not exists (select 1 from optional_resources where label = '🎥 Budgeting Talk');

insert into optional_resources (label, detail, url, estimate)
select '📄 List Builder Worksheet', 'The official worksheet — work through it name by name: sources to start with, first names, occupations, professionals you rely on, and lifestyle prompts.', 'https://www.dropbox.com/scl/fi/uk77jor2r0zbqjqewy81c/List-Builder.jpg?rlkey=5ddroczo5hp2mhzlqdb9mbzsz&st=vel3s2wu&dl=0', null
where not exists (select 1 from optional_resources where label = '📄 List Builder Worksheet');

insert into optional_resources (label, detail, url, estimate)
select '🎧 Crush Your List', 'Audio by Jim Mueller and John Resch — listen before working through your worksheet.', 'https://www.dropbox.com/scl/fi/u0882axmar8z7hqasf110/Crudh-your-List.m4a?rlkey=rjqmmqtn30vqpkwi1liyjosgk&st=ikn3lgnt&dl=0', null
where not exists (select 1 from optional_resources where label = '🎧 Crush Your List');

insert into optional_resources (label, detail, url, estimate)
select '🎥 Customer Survey Training', 'Video by Laura Angle — watch before doing customer surveys.', 'https://www.youtube.com/watch?v=-4e9twlrGDk', null
where not exists (select 1 from optional_resources where label = '🎥 Customer Survey Training');

insert into optional_resources (label, detail, url, estimate)
select '🎥 The Phases', 'Video by Alex Angle — how to establish the productive habits that create long-term momentum in your business.', 'https://youtu.be/evGVhOBtizs', null
where not exists (select 1 from optional_resources where label = '🎥 The Phases');

insert into optional_resources (label, detail, url, estimate)
select '🎧 Homework: First Round Draft Pick', 'Audio by Mark and Meredith Nathan — listen to this for your Session 5 homework.', 'https://www.dropbox.com/scl/fi/217gvovuxyyui3zpcl8gl/First-Round-Draft-Pick-S11-0054-AUD.mp3?rlkey=nr7rv7u9iunt9itl4obilhpy6&st=8h9cka6w&dl=0', null
where not exists (select 1 from optional_resources where label = '🎧 Homework: First Round Draft Pick');

-- One-time classification pass for the New Emeralds + 19-default seed
-- rows above: the `kind` column didn't exist yet when they were first
-- inserted, so ALTER TABLE ... ADD COLUMN backfilled all of them to the
-- 'reading' default. Podcasts/pure audio get flipped to 'audio' here
-- just this once; anything left alone (Summary of Business of the 21st
-- Century, What Is Network Marketing?, Why Gen Z, The Go-Giver, The 25
-- Laws) is genuinely text/reading, so the default was already correct.
update optional_resources set kind = 'audio' where label in (
  'New Emeralds - Kopecky',
  '🎧 Digital Flea Market of Dreams',
  '🎧 How Do You Want to Live?',
  '🎧 Financial Stability of the 21st Century',
  '🎧 List Ditto Associate',
  '🎧 Dissatisfied',
  '🎧 At the Highest Level',
  '🎧 Excited to Confident',
  '🎧 Crush Your List',
  '🎧 Homework: First Round Draft Pick'
) and kind = 'reading';

-- Same one-time pass: worksheets and videos aren't cleanly audio or
-- reading, so they land in 'other' instead.
update optional_resources set kind = 'other' where label in (
  '📋 Homework: Budget Worksheet & Audio',
  '📄 List Builder Worksheet',
  '🎥 Budgeting Talk',
  '🎥 Customer Survey Training',
  '🎥 The Phases'
) and kind in ('audio', 'reading');

-- One-time content cleanup pass, per a live review of what had been typed
-- into the library so far: adds the missing 🎧 prefix (matching the
-- already-seeded audio entries), normalizes capitalization, adds a trailing
-- period to "Podcast by ..." details for consistency, reclassifies these to
-- 'audio' (every one has "Podcast" in its detail - per instruction, anything
-- labeled podcast belongs on the audio side), and reformats the estimate to
-- match the "~N min/hr listen" convention used everywhere else instead of a
-- bare duration. Matches by each row's original label, so - like every other
-- one-time content fix in this file - it's a no-op once already applied and
-- safe to leave in on a re-run.
update optional_resources set
  label = '🎧 Call Me Fanatical',
  detail = 'Podcast by Larry Winters.',
  estimate = '~1 hr 3 min listen',
  kind = 'audio'
where label = 'Call me Fanatical';

update optional_resources set
  label = '🎧 Career Day',
  detail = 'Podcast by Alex and Laura Angle.',
  estimate = '~27 min listen',
  kind = 'audio'
where label = 'Career Day';

update optional_resources set
  label = '🎧 Championing Your Dream',
  detail = 'Podcast by Caryn McGrath.',
  estimate = '~32 min listen',
  kind = 'audio'
where label = 'Championing your dream';

update optional_resources set
  label = '🎧 Decide to Be Legendary',
  detail = 'Podcast by Alex and Laura Angle.',
  estimate = '~54 min listen',
  kind = 'audio'
where label = 'Decide to be legendary';

update optional_resources set
  label = '🎧 Developing Leadership',
  detail = 'Podcast by Dean and Marcie Whalen.',
  estimate = '~1 hr 23 min listen',
  kind = 'audio'
where label = 'Developing Leadership';

update optional_resources set
  label = '🎧 Domesticated',
  detail = 'Podcast by Matt and Alana Grotewold.',
  estimate = '~44 min listen',
  kind = 'audio'
where label = 'Domesticated';

update optional_resources set
  label = '🎧 Dumpster Mentality',
  detail = 'Podcast by Larry Winters.',
  estimate = '~1 hr 10 min listen',
  kind = 'audio'
where label = 'Dumpster Mentality';

update optional_resources set
  label = '🎧 Emerald Success Story - Angle',
  detail = 'Podcast by Alex and Laura Angle.',
  estimate = '~59 min listen',
  kind = 'audio'
where label = 'Emerald Success Story- Angle';

update optional_resources set
  label = '🎧 Emerald Success Story - McGrath',
  detail = 'Podcast.',
  estimate = '~34 min listen',
  kind = 'audio'
where label = 'Emerald Success Story- McGrath';

update optional_resources set
  label = '🎧 Emerald Success Story - Wilkins',
  detail = 'Podcast by Devon and Renae Wilkins.',
  estimate = '~29 min listen',
  kind = 'audio'
where label = 'Emerald Success Story- Wilkins';

update optional_resources set
  label = '🎧 Extreme Freedom',
  detail = 'Podcast by Paul and Morgan Kopecky.',
  estimate = '~1 hr 11 min listen',
  kind = 'audio'
where label = 'Extreme Freedom';

update optional_resources set
  label = '🎧 Extreme Ownership',
  detail = 'Podcast by Paul and Morgan Kopecky.',
  estimate = '~57 min listen',
  kind = 'audio'
where label = 'Extreme Ownership';

update optional_resources set
  label = '🎧 Finally Moments',
  detail = 'Podcast by Paul and Morgan Kopecky.',
  estimate = '~28 min listen',
  kind = 'audio'
where label = 'Finally Moments';

update optional_resources set
  label = '🎧 Platinum to Ruby Decisions',
  detail = 'Podcast by Manny Winston.',
  estimate = '~23 min listen',
  kind = 'audio'
where label = 'Platinum to Ruby Decisions';

update optional_resources set
  label = '🎧 Ruby Success Story - Abbott',
  detail = 'Podcast by Jason and Milynda Abbott.',
  estimate = '~30 min listen',
  kind = 'audio'
where label = 'Ruby Success Story- Abbott';

update optional_resources set
  label = '🎧 Skydivers',
  detail = 'Podcast by Alex and Laura Angle.',
  estimate = '~58 min listen',
  kind = 'audio'
where label = 'Skydivers';

update optional_resources set
  label = '🎧 Snip Snip',
  detail = 'Podcast by Brad and Julie Duncan.',
  estimate = '~1 hr 12 min listen',
  kind = 'audio'
where label = 'Snip Snip';

update optional_resources set
  label = '🎧 The 4 Minute Mile',
  detail = 'Podcast by Howie and Theresa Danzik.',
  estimate = '~1 hr 12 min listen',
  kind = 'audio'
where label = 'The 4 Minute Mile';

update optional_resources set
  label = '🎧 The Journey Is the Prize',
  detail = 'Podcast by Paul and Morgan Kopecky.',
  estimate = '~49 min listen',
  kind = 'audio'
where label = 'The Journey is the Prize';

update optional_resources set
  label = '🎧 Tomorrow Is Too Late',
  detail = 'Podcast by Joe and Marybeth Markiewicz.',
  estimate = '~1 hr 1 min listen',
  kind = 'audio'
where label = 'Tomorrow is too Late';

update optional_resources set
  label = '🎧 Your Business Will Never Outgrow Your Self-Image',
  detail = 'Podcast by Greg and Jacquie Francis.',
  estimate = '~38 min listen',
  kind = 'audio'
where label = 'Your business will never outgrow your self image';

-- Leaving the ALL-CAPS title as-is pending confirmation it's not deliberate -
-- only fixing what isn't in question (still clearly audio, still a bare
-- duration to reformat).
update optional_resources set
  detail = 'Podcast by Danny and Renate Snipes.',
  estimate = '~34 min listen',
  kind = 'audio'
where label = 'WORDS';

-- Confirmed a true accidental duplicate of the already-seeded
-- "New Emeralds - Kopecky" (same recording, this row just had the
-- McGrath file's link instead) - safe to re-run, no-ops once removed.
delete from optional_resources where label = 'New Emeralds- Kopecky';

-- Confirmed "Snip Snip"'s link was the correct one all along; this row
-- had the wrong (Snip Snip's) link - swapped in the real Angle recording.
update optional_resources
set url = 'https://www.dropbox.com/scl/fi/9r1f9j6qkbcrxbu3j68jv/Emerald-Success-Story-Angle-L11-0221-AUD.mp3?rlkey=lvinm6ork0my2cbn31adf1hoy&st=d17413c8&dl=0'
where label = '🎧 Emerald Success Story - Angle';

-- This row's label said "...of the 21st Century" while the AUDIOS entry
-- (lib/library-data.ts) has always said "...In The 21st Century" - a word
-- difference normalizeTitle() can't paper over the way it now does for
-- dash variants, so the link never surfaced even though it was seeded
-- correctly. Renamed to match the app's title exactly, and refreshed the
-- Dropbox link to the newer share link (same recording, new rlkey/token).
update optional_resources
set
  label = '🎧 Financial Stability In The 21st Century',
  url = 'https://www.dropbox.com/scl/fi/y20r3u6rhlhvx6xnpeup3/NLA-Financial-Stability-in-the-21st-Century-L15-1347-AUD.mp3?rlkey=2wc67eptr1wn5a18vubfbirxg&st=bf20bm6w&dl=0'
where label = '🎧 Financial Stability of the 21st Century';

-- Ruby Success Story - Abbott has (at least) two rows floating around: the
-- old seeded "🎧 Ruby Success Story - Abbott" row, and a row added later
-- through the in-app admin panel labeled with the AUDIOS entry's full title
-- ("Ruby Success Story – Jason & Milynda Abbott"). Neither had a url. Covers
-- every label variant seen so far so this is a no-op on whichever doesn't exist.
update optional_resources
set url = 'https://www.dropbox.com/scl/fi/r0vxcisthh3qpzb5m9be7/Ruby-Success-Story-Abbott-L21-3422-AUD.mp3?rlkey=n6azt4rp6j5ghl4ip9iu93kmd&st=bbempm0y&dl=0'
where label in (
  '🎧 Ruby Success Story - Abbott',
  'Ruby Success Story - Abbott',
  'Ruby Success Story – Jason & Milynda Abbott',
  '🎧 Ruby Success Story – Jason & Milynda Abbott'
);

-- One-time content cleanup pass, per a live review of the newly-added book
-- PDFs: adds the missing 📖 prefix (one consistent emoji for every
-- book, matching the podcast cleanup earlier), normalizes title-case
-- capitalization, and adds a missing "The"/matches the exact wording of the
-- corresponding FIRST_YEAR_BOOKS/ADVANCED_LIBRARY entry (lib/library-data.ts)
-- where one exists, so the Books tab's auto-link (normalizeTitle() match)
-- actually fires for those titles. Matches by each row's original label, so
-- - like every other one-time content fix in this file - it's a no-op once
-- already applied and safe to leave in on a re-run.
update optional_resources set label = '📖 13 Things Mentally Strong People Do' where label = '13 things mentally strong people do';
update optional_resources set label = '📖 The 5 Love Languages' where label = '5 love languages';
update optional_resources set label = '📖 The 7 Habits of Highly Effective People' where label = '7 habits of highly effective people';
update optional_resources set label = '📖 Acres of Diamonds' where label = 'Acres of diamonds';
update optional_resources set label = '📖 Art of Dealing With People' where label = 'Art of dealing with people';
update optional_resources set label = '📖 Atomic Habits' where label = 'Atomic Habits';
update optional_resources set label = '📖 Business of the 21st Century' where label = 'Business of the 21st Century';
update optional_resources set label = '📖 The Compound Effect' where label = 'Compound effect';
update optional_resources set label = '📖 Crucial Conversations' where label = 'Crucial conversations';
update optional_resources set label = '📖 Deep Work' where label = 'Deep work';
update optional_resources set label = '📖 Developing the Leader Within You' where label = 'Developing the leader within you';
update optional_resources set label = '📖 Emotional Intelligence 2.0' where label = 'Emotional intelligence 2.0';
update optional_resources set label = '📖 The Energy Bus' where label = 'Energy Bus';
update optional_resources set label = '📖 Fanatical Prospecting' where label = 'Fanatical prospecting';
update optional_resources set label = '📖 How I Raised Myself From Failure to Success in Selling' where label = 'How I raised myself from failure to success in selling';
update optional_resources set label = '📖 How to Have Confidence and Power Dealing With People' where label = 'How to have confidence and power dealing with people';
update optional_resources set label = '📖 How to Make People Like You in 90 Seconds or Less' where label = 'How to make people like you in 90 seconds or less';
update optional_resources set label = '📖 How to Talk to Absolutely Anybody' where label = 'How to talk to absolutely anybody';
update optional_resources set label = '📖 How to Win Friends and Influence People' where label = 'How to win friends and influence people';
update optional_resources set label = '📖 Make Your Bed' where label = 'Make your bed';
update optional_resources set label = '📖 Man''s Search for Meaning' where label = 'Man’s search for meaning';
update optional_resources set label = '📖 Max Out Your Life' where label = 'Max out your life';
update optional_resources set label = '📖 Maximized Manhood' where label = 'Maximized manhood';
update optional_resources set label = '📖 Million Dollar Makeover' where label = 'Million dollar makeover';
update optional_resources set label = '📖 Outliers' where label = 'Outliers';
update optional_resources set label = '📖 Outwitting the Devil' where label = 'Outwitting the devil';
update optional_resources set label = '📖 Purpose Driven Life' where label = 'Purpose driven life';
update optional_resources set label = '📖 Rich Dad Poor Dad' where label = 'Rich Dad Poor Dad';
update optional_resources set label = '📖 Skill With People' where label = 'Skill with people';
update optional_resources set label = '📖 Start With Why' where label = 'Start with why';
update optional_resources set label = '📖 The Case for Christ' where label = 'The case for christ';
update optional_resources set label = '📖 The Defining Decade' where label = 'The defining decade';
update optional_resources set label = '📖 The Dream Is Everything' where label = 'The dream is everything';
update optional_resources set label = '📖 The Four Year Career' where label = 'The four year career';
update optional_resources set label = '📖 The Greatest Salesman in the World' where label = 'The greatest salesman in the world';
update optional_resources set label = '📖 The Obstacle Is the Way' where label = 'The obstacle is the way';
update optional_resources set label = '📖 The Road Less Traveled' where label = 'The road less traveled';
update optional_resources set label = '📖 The Slight Edge' where label = 'The slight edge';
update optional_resources set label = '📖 Think Again' where label = 'Think again';
update optional_resources set label = '📖 Think and Grow Rich' where label = 'Think and Grow Rich';
update optional_resources set label = '📖 Traction' where label = 'Traction';
update optional_resources set label = '📖 What to Say When You Talk to Yourself' where label = 'What to say when you talk to yourself';
update optional_resources set label = '📖 Wild at Heart' where label = 'Wild at heart';
update optional_resources set label = '📖 Your Business Shouldn''t Need You' where label = 'Your business shouldn’t need you';
update optional_resources set label = '📖 Your Next 5 Moves' where label = 'Your next 5 moves';

-- "Magic of thinking big" had its link typed into the Estimate field instead
-- of Link by mistake - moves it to url (where it belongs) and clears the
-- bogus estimate, on top of the same title-case/matching/emoji fix as above.
update optional_resources set
  label = '📖 The Magic of Thinking Big',
  url = 'https://librarykvbina.home.blog/wp-content/uploads/2019/12/the_magic_of_thinking_big.pdf',
  estimate = null
where label = 'Magic of thinking big';

-- The Think and Grow Rich PDF link went bad - pulling the library entry
-- until there's a working replacement (the plain title stays on the
-- Books tab either way, via FIRST_YEAR_BOOKS - it just won't be a link
-- until something's re-added here with a working url).
delete from optional_resources where label = '📖 Think and Grow Rich';

-- Confirmed: the real title is "...Don't Do", not "...Do".
update optional_resources
set label = '📖 13 Things Mentally Strong People Don''t Do'
where label = '📖 13 Things Mentally Strong People Do';

-- ============================================================
-- Badges: a video-game-style achievement system layered on top of
-- data that's already tracked everywhere else in the app (streaks,
-- PV, pipeline stage counts) plus one new self-reported counter
-- (books finished, since there was no existing tracker for that).
-- The catalog of badges themselves (key, label, description, icon,
-- which metric it checks, what threshold) lives in lib/badges.ts, not
-- the database - this table only ever stores which badge_key a real
-- person has actually earned. Same household-shareable-plus-upline
-- -fill-in pattern as pipeline_periods: an upline filling in a
-- downline's pipeline numbers can trigger that downline earning a
-- badge, so insert needs to allow that, not just self.
-- ============================================================
create table if not exists user_badges (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  badge_key text not null,
  earned_at timestamptz not null default now(),
  unique (user_id, badge_key)
);

alter table user_badges enable row level security;

drop policy if exists "user_badges_select_own_or_upline_or_admin" on user_badges;
create policy "user_badges_select_own_or_upline_or_admin" on user_badges for select using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

drop policy if exists "user_badges_insert_own_or_upline_or_admin" on user_badges;
create policy "user_badges_insert_own_or_upline_or_admin" on user_badges for insert with check (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

-- Public-safe badges list for the "tap a name on the Leaderboard" page,
-- same reasoning/shape as get_public_profile - badges are meant to be
-- seen by any teammate as a bragging-rights display, not just
-- self/household/upline, so this bypasses user_badges' narrower RLS the
-- same way get_public_profile bypasses profiles' RLS. No internal
-- authorization check, same as get_public_profile/get_current_streak.
-- Alex and Laura administer the whole team rather than running their own
-- personal business inside it - Badges is a team-member feature, not
-- something meant to apply to them (the app's client code already skips
-- awarding badges to these two accounts and hides the Badges tab for
-- them; this is the matching server-side suppression so a public
-- profile never shows badges for them either).
-- Badges are evaluated and stored at the household level (checkAndAwardBadges
-- always runs against ownerId = household_id ?? id - see AuthGate), but a
-- linked spouse's own public profile is looked up by their individual id,
-- not their household owner's. Resolving to the household owner here (same
-- coalesce pattern the rest of the household-sharing logic uses) is what
-- makes a "deferring" spouse's own profile show the household's actually-
-- earned badges instead of always reading zero.
create or replace function public.get_public_badges(p_user_id uuid)
returns table (badge_key text, earned_at timestamptz)
language sql
stable
security definer
set search_path = public
as $$
  select badge_key, earned_at from user_badges
  where user_id = coalesce((select household_id from profiles where id = p_user_id), p_user_id)
    and not exists (
      select 1 from profiles
      where id = p_user_id and email in ('alexangle@me.com', 'laurasangle@gmail.com')
    )
  order by earned_at desc;
$$;

grant execute on function public.get_public_badges(uuid) to authenticated;

-- checkAndAwardBadges only ever runs with the CURRENT logged-in user's own
-- ownerId (Today dashboard mount, Badges tab mount) - an account that
-- rarely opens either of those itself (e.g. an upline fills in their
-- pipeline numbers for them) never gets evaluated, so its badges can sit
-- at zero forever even if it genuinely qualifies for some. This lets the
-- public profile page opportunistically evaluate whoever it's showing,
-- resolved to their real household owner id (same as AuthGate's own
-- ownerId, so it never creates a second, inconsistent badge record under
-- an individual id) - returns null for Alex/Laura so that call site can
-- skip them the same way every other call site already does.
create or replace function public.get_badge_owner_id(p_user_id uuid)
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select case
    when exists (
      select 1 from profiles
      where id = coalesce((select household_id from profiles where id = p_user_id), p_user_id)
        and email in ('alexangle@me.com', 'laurasangle@gmail.com')
    ) then null
    else coalesce((select household_id from profiles where id = p_user_id), p_user_id)
  end;
$$;

grant execute on function public.get_badge_owner_id(uuid) to authenticated;

-- Avatar/leveling system: point values per badge live client-side
-- (lib/badges.ts, lib/levels.ts), not here - these two bulk functions
-- just hand the Leaderboard everything it needs to compute a level for
-- every row it renders in one round-trip, rather than one query per
-- person. Both are "seen by any teammate" the same way get_public_profile
-- and get_public_badges already are.
--
-- Photo is personal (not household-merged, same as the rest of a
-- profile), so one row per individual account.
create or replace function public.get_all_public_photos()
returns table (user_id uuid, photo_url text)
language sql
stable
security definer
set search_path = public
as $$
  select id, photo_url from profiles
  where photo_url is not null and photo_url <> ''
    and email not in ('alexangle@me.com', 'laurasangle@gmail.com');
$$;

grant execute on function public.get_all_public_photos() to authenticated;

-- Badges are household-merged (stored under ownerId = household_id ??
-- id - see get_badge_owner_id above), but each spouse's own individual
-- profile still needs to resolve to the same level. Joining every
-- user_badges row to every profile whose own id OR household_id matches
-- its owner returns a row under BOTH spouses' own individual ids, so the
-- client never has to do its own household resolution for this - it can
-- just group by whatever id it already has on hand (a Leaderboard row's
-- user_id, a public profile's id, etc).
create or replace function public.get_all_earned_badge_keys()
returns table (individual_id uuid, badge_key text)
language sql
stable
security definer
set search_path = public
as $$
  select p.id as individual_id, ub.badge_key
  from user_badges ub
  join profiles p on p.id = ub.user_id or p.household_id = ub.user_id
  where p.email not in ('alexangle@me.com', 'laurasangle@gmail.com');
$$;

grant execute on function public.get_all_earned_badge_keys() to authenticated;

-- One-time cleanup (safe to re-run, it's a no-op once already applied):
-- clears out any badges Alex/Laura's accounts already accumulated
-- before this exclusion existed.
delete from user_badges
where user_id in (
  select id from profiles where email in ('alexangle@me.com', 'laurasangle@gmail.com')
);

-- A "+1 book finished" self-report, since there's no other way to know
-- someone actually read something (unlike audios, which already track
-- a per-day listen_count). Household-shareable like contacts/candidates
-- - no upline fill-in, since finishing a book isn't something an upline
-- does on a downline's behalf.
create table if not exists book_completions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  completed_at timestamptz not null default now()
);

alter table book_completions enable row level security;

drop policy if exists "book_completions_select_own_or_upline_or_admin" on book_completions;
create policy "book_completions_select_own_or_upline_or_admin" on book_completions for select using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

drop policy if exists "book_completions_insert_own" on book_completions;
create policy "book_completions_insert_own" on book_completions for insert with check (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
);

drop policy if exists "book_completions_delete_own" on book_completions;
create policy "book_completions_delete_own" on book_completions for delete using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
);

-- A single generic self-report log for every "no other way to know"
-- one-off/repeatable action a badge needs (same gap book_completions
-- solved for reading) - one `kind`-tagged table instead of a new table
-- per action, since the list of these kept growing. Household-shareable,
-- no upline fill-in, same shape/reasoning as book_completions.
create table if not exists activity_logs (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  kind text not null,
  created_at timestamptz not null default now()
);

alter table activity_logs drop constraint if exists activity_logs_kind_check;
alter table activity_logs add constraint activity_logs_kind_check check (
  kind in (
    'sample_bag_given', 'customer_survey_completed', 'weekly_training_attended',
    'monthly_masterclass_attended', 'quarterly_conference_attended', 'story_practiced'
  )
);

alter table activity_logs enable row level security;

drop policy if exists "activity_logs_select_own_or_upline_or_admin" on activity_logs;
create policy "activity_logs_select_own_or_upline_or_admin" on activity_logs for select using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

drop policy if exists "activity_logs_insert_own" on activity_logs;
create policy "activity_logs_insert_own" on activity_logs for insert with check (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
);

drop policy if exists "activity_logs_delete_own" on activity_logs;
create policy "activity_logs_delete_own" on activity_logs for delete using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
);

-- One row per calendar day a person actually opens the app - logged
-- automatically (not self-reported) once per day from AuthGate, for the
-- Daily Visitor badge's "longest consecutive days opened" streak.
-- Individual per login, not household-shared, same as streak_days -
-- app usage is a personal habit, not shared business data.
create table if not exists app_opens (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  day date not null default current_date,
  unique (user_id, day)
);

alter table app_opens enable row level security;

drop policy if exists "app_opens_select_own_or_upline_or_admin" on app_opens;
create policy "app_opens_select_own_or_upline_or_admin" on app_opens for select using (
  user_id = auth.uid()
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

drop policy if exists "app_opens_insert_own" on app_opens;
create policy "app_opens_insert_own" on app_opens for insert with check (user_id = auth.uid());

-- One RPC computing every raw number lib/badges.ts's thresholds get
-- compared against, rather than one query per badge from the client.
-- "Longest ever" (not "current") for anything streak-shaped, same
-- reasoning as get_longest_streak: a badge earned once should stay
-- earned even after the underlying streak later resets. No internal
-- authorization check, same as get_current_streak/get_longest_streak -
-- this is leaderboard-adjacent data (PV, pipeline counts, streaks) already
-- visible to any authenticated user through existing leaderboard RPCs.
-- Dropped and recreated (not a bare create or replace) since the return
-- table's column list keeps growing - Postgres won't let CREATE OR
-- REPLACE FUNCTION change an existing return-table shape.
drop function if exists public.get_badge_metrics(uuid);
create or replace function public.get_badge_metrics(p_user_id uuid)
returns table (
  longest_core_run_streak int,
  max_monthly_pv int,
  max_day1_ditto_pv int,
  longest_core300_streak int,
  longest_ditto_streak int,
  max_audios_day int,
  longest_audio_streak int,
  max_questions_day int,
  max_yeses_day int,
  max_questions_week int,
  max_yeses_week int,
  max_qi1_week int,
  max_qi1_month int,
  has_goals boolean,
  max_books_in_a_year int,
  max_ab_contacts int,
  max_contacts_added_month int,
  total_customer_sales int,
  max_single_sale_pv int,
  max_sales_month_pv int,
  max_is1_month int,
  max_is2_month int,
  max_fu1_month int,
  max_fu1_month_team int,
  max_fu2_month int,
  max_fu2_month_team int,
  total_launches int,
  longest_launch_streak int,
  total_launches_team int,
  has_fast_launch boolean,
  has_perfect_month boolean,
  core_run_streak_count_10plus int,
  max_meetings_week int,
  max_meetings_month int,
  team_events_attended int,
  has_spouse_linked boolean,
  has_fast_onboarding boolean,
  has_triple_threat boolean,
  total_badges_earned int,
  distinct_core300_months int,
  times_improved int,
  longest_trivia_streak int,
  has_weekend_warrior boolean,
  leg_count int,
  total_downline_people int,
  has_org_combo_3_10 boolean,
  has_org_combo_6_25 boolean,
  has_org_combo_6_50 boolean,
  has_org_combo_9_75 boolean,
  has_org_combo_12_100 boolean,
  legs_with_volume int,
  legs_on_core_run int,
  legs_taking_action int,
  call_ratings_count int,
  sample_bags_given int,
  has_customer_survey boolean,
  has_weekly_training boolean,
  has_monthly_masterclass boolean,
  has_quarterly_conference boolean,
  has_story_practiced boolean,
  app_opened_streak int,
  has_profile_complete boolean,
  note_taker_count int,
  max_downline_depth int,
  has_duplication_nation boolean,
  has_mentor boolean,
  has_multiplier boolean,
  times_liked_received int,
  likes_given int,
  filtered_out_count int,
  has_organized_pipeline boolean,
  has_new_year_core300 boolean,
  has_summer_core300 boolean,
  has_pay_it_forward boolean,
  has_chain_reaction boolean,
  second_gen_or_deeper_count int,
  max_sales_year_count int,
  resource_recipients_count int,
  good_neighbor_days int,
  has_iron_streaker boolean,
  total_candidates_added int,
  total_contacts_count int,
  has_first_qi1 boolean,
  onboarding_sessions_unlocked int,
  has_full_funnel boolean,
  max_questionnaire_month int,
  max_calendar_events_month int,
  has_caught_up_notifications boolean,
  total_perfect_trivia_days int,
  has_played_diamond_chase boolean,
  diamond_chase_times_improved int,
  max_diamond_run_score int,
  longest_weekday_streak_weeks int,
  longest_any_pv_streak int,
  max_qi1_month_team int,
  has_team10_qi1_8 boolean,
  has_dreams_filled boolean,
  distinct_goal_periods_count int,
  has_goal_getter boolean,
  has_household_streak boolean,
  total_audios_lifetime int,
  total_books_lifetime int,
  has_whole_team boolean,
  has_anniversary boolean,
  distinct_product_categories_count int,
  xs_sales_count int,
  amway_home_sales_count int,
  max_story_shares_month int,
  total_story_shares_lifetime int,
  distinct_call_rating_types_count int,
  qi2_ratings_count int,
  fu1_ratings_count int,
  fu2_ratings_count int,
  info_sessions_watched_count int,
  virtual_session_candidates_count int,
  in_person_session_candidates_count int,
  max_read_minutes_day int,
  total_read_minutes_lifetime int,
  has_fully_resourced boolean,
  household_core_run_together_days int,
  total_meetings_lifetime int,
  has_played_all_games boolean,
  max_diamond_chase_score int,
  has_weekend_qi1 boolean,
  longest_any_component_streak int,
  has_repeat_customer boolean,
  max_sales_count_month int,
  has_rising_tide boolean,
  has_team_ditto boolean,
  patient_teacher_count int,
  weekend_visitor_count int,
  has_wide_and_deep boolean,
  has_legacy_builder boolean,
  questionnaire_ratings_count int,
  has_push_subscription boolean,
  has_team_broadcaster boolean,
  has_profile_photo boolean,
  has_hometown_filled boolean,
  has_favorite_audios_filled boolean,
  has_favorite_books_filled boolean,
  distinct_audio_titles_count int,
  has_streak_gamer boolean,
  has_shared_vision boolean,
  has_founders_circle boolean,
  has_steady_growth boolean,
  has_full_circle boolean,
  current_active_candidates_count int,
  has_mentors_mentor boolean,
  has_screenshot_shared boolean,
  total_trivia_correct_lifetime int,
  has_leap_day_core_run boolean,
  has_new_years_core_run boolean,
  has_independence_day_core_run boolean,
  badges_within_30_days_count int,
  has_triple_crown boolean,
  core_run_streak_count_30plus int,
  has_all_in boolean,
  has_team_spirit boolean,
  longest_qi1_month_8_streak int,
  longest_qi1_month_10_streak int,
  max_legs_launched_year int,
  personal_active_pipeline_count int,
  team_active_pipeline_count int
)
language sql
stable
security definer
set search_path = public
as $$
  with legs as (
    select * from public.get_leg_members(p_user_id)
  ),
  -- "Team of N"/org-combo "total people" badges count the badge-earner
  -- too, not just their downline - 1 person, or 2 if they're linked to a
  -- spouse (same "spouses count as two people" rule get_leg_members
  -- already applies to everyone else). Legs themselves are unaffected -
  -- you're not a leg of your own team.
  self_count as (
    select case
      when exists (select 1 from profiles where id = p_user_id and household_id is not null)
        or exists (select 1 from profiles where household_id = p_user_id)
      then 2
      else 1
    end as n
  )
  select
    public.get_longest_streak(p_user_id),
    (select coalesce(max(pv), 0)::int from monthly_pv where user_id = p_user_id),
    (select coalesce(max(day1_ditto_pv), 0)::int from monthly_pv where user_id = p_user_id),
    (
      select coalesce(max(cnt), 0)::int from (
        select count(*) as cnt from (
          select period_start - (row_number() over (order by period_start))::int * interval '1 month' as grp
          from monthly_pv
          where user_id = p_user_id and pv >= 300
        ) islands
        group by grp
      ) runs
    ),
    (
      select coalesce(max(cnt), 0)::int from (
        select count(*) as cnt from (
          select period_start - (row_number() over (order by period_start))::int * interval '1 month' as grp
          from monthly_pv
          where user_id = p_user_id and day1_ditto_pv >= 100
        ) islands
        group by grp
      ) runs
    ),
    (select coalesce(max(listen_count), 0)::int from streak_days where user_id = p_user_id),
    (
      select coalesce(max(cnt), 0)::int from (
        select count(*) as cnt from (
          select day - (row_number() over (order by day))::int * interval '1 day' as grp
          from streak_days
          where user_id = p_user_id and listen_count >= 5
        ) islands
        group by grp
      ) runs
    ),
    (select coalesce(max(questions), 0)::int from pipeline_periods where user_id = p_user_id and period_type = 'daily'),
    (select coalesce(max(yeses), 0)::int from pipeline_periods where user_id = p_user_id and period_type = 'daily'),
    (select coalesce(max(questions), 0)::int from pipeline_periods where user_id = p_user_id and period_type = 'weekly'),
    (select coalesce(max(yeses), 0)::int from pipeline_periods where user_id = p_user_id and period_type = 'weekly'),
    (select coalesce(max(qi1), 0)::int from pipeline_periods where user_id = p_user_id and period_type = 'weekly'),
    (select coalesce(max(qi1), 0)::int from pipeline_periods where user_id = p_user_id and period_type = 'monthly'),
    (exists (select 1 from goals where user_id = p_user_id)),
    (
      select coalesce(max(cnt), 0)::int from (
        select count(*) as cnt from book_completions
        where user_id = p_user_id
        group by extract(year from completed_at)
      ) yearly
    ),
    (select count(*)::int from contacts where user_id = p_user_id and category in ('A', 'B')),
    (
      select coalesce(max(cnt), 0)::int from (
        select count(*) as cnt from contacts
        where user_id = p_user_id and category in ('A', 'B')
        group by date_trunc('month', created_at)
      ) t
    ),
    (select count(*)::int from customer_sales where user_id = p_user_id),
    (select coalesce(max(amount), 0)::int from customer_sales where user_id = p_user_id),
    (
      select coalesce(max(total), 0)::int from (
        select sum(amount) as total from customer_sales
        where user_id = p_user_id
        group by period_start
      ) t
    ),
    (select coalesce(max(is1), 0)::int from pipeline_periods where user_id = p_user_id and period_type = 'monthly'),
    (select coalesce(max(is2), 0)::int from pipeline_periods where user_id = p_user_id and period_type = 'monthly'),
    (select coalesce(max(fu1), 0)::int from pipeline_periods where user_id = p_user_id and period_type = 'monthly'),
    (
      select coalesce(max(total), 0)::int from (
        select sum(fu1) as total from pipeline_periods
        where period_type = 'monthly'
          and (user_id = p_user_id or user_id in (select user_id from public.get_downline_user_ids(p_user_id)))
        group by period_start
      ) t
    ),
    (select coalesce(max(fu2), 0)::int from pipeline_periods where user_id = p_user_id and period_type = 'monthly'),
    (
      select coalesce(max(total), 0)::int from (
        select sum(fu2) as total from pipeline_periods
        where period_type = 'monthly'
          and (user_id = p_user_id or user_id in (select user_id from public.get_downline_user_ids(p_user_id)))
        group by period_start
      ) t
    ),
    (select count(*)::int from candidates where user_id = p_user_id and launched = true),
    (
      select coalesce(max(cnt), 0)::int from (
        select count(*) as cnt from (
          select period_start - (row_number() over (order by period_start))::int * interval '1 month' as grp
          from pipeline_periods
          where user_id = p_user_id and period_type = 'monthly' and launches >= 1
        ) islands
        group by grp
      ) runs
    ),
    (
      select count(*)::int from candidates
      where launched = true
        and (user_id = p_user_id or user_id in (select user_id from public.get_downline_user_ids(p_user_id)))
    ),
    (
      exists (
        select 1 from candidates
        where user_id = p_user_id and launched = true and launched_at is not null
          and launched_at::date - connected_date <= 30
      )
    ),
    (
      exists (
        select 1 from (
          select
            count(*) as qualifying_days,
            extract(day from (date_trunc('month', day) + interval '1 month' - interval '1 day'))::int as days_in_month
          from streak_days
          where user_id = p_user_id and (read and listen and daily_update and story_share or off_day)
          group by date_trunc('month', day)
        ) t
        where qualifying_days >= days_in_month
      )
    ),
    (
      select count(*)::int from (
        select count(*) as cnt from (
          select day - (row_number() over (order by day))::int * interval '1 day' as grp
          from streak_days
          where user_id = p_user_id and (read and listen and daily_update and story_share or off_day)
        ) islands
        group by grp
      ) runs
      where cnt >= 10
    ),
    (
      select coalesce(max(total), 0)::int from (
        select sum(meetings) as total from streak_days
        where user_id = p_user_id
        group by date_trunc('week', day)
      ) t
    ),
    (
      select coalesce(max(total), 0)::int from (
        select sum(meetings) as total from streak_days
        where user_id = p_user_id
        group by date_trunc('month', day)
      ) t
    ),
    (select count(distinct album_id)::int from event_attendances where user_id = p_user_id),
    (exists (select 1 from profiles where id = p_user_id and household_id is not null)),
    (
      exists (
        select 1 from profiles
        where id = p_user_id and onboarding_completed_at is not null
          and onboarding_completed_at::date - created_at::date <= 60
      )
    ),
    (
      exists (
        select 1 from monthly_pv mp
        where mp.user_id = p_user_id and mp.pv >= 300 and mp.day1_ditto_pv >= 100
          and (
            select count(*) from streak_days sd
            where sd.user_id = p_user_id
              and (sd.read and sd.listen and sd.daily_update and sd.story_share or sd.off_day)
              and date_trunc('month', sd.day) = mp.period_start
          ) >= extract(day from (mp.period_start + interval '1 month' - interval '1 day'))::int
      )
    ),
    (
      select count(*)::int from user_badges
      where user_id = p_user_id
        and badge_key not in ('grand_slam', 'half_century', 'century_club', 'legend', 'halfway_there', 'halfway_there_plus')
    ),
    (select count(distinct period_start)::int from monthly_pv where user_id = p_user_id and pv >= 300),
    (select coalesce(max(times_improved), 0)::int from game_high_scores where user_id = p_user_id),
    public.get_longest_trivia_streak(p_user_id),
    (
      exists (
        select 1 from streak_days sat
        join streak_days sun on sun.user_id = sat.user_id and sun.day = sat.day + 1
        where sat.user_id = p_user_id
          and extract(isodow from sat.day) = 6
          and sat.meetings > 0
          and sun.meetings > 0
      )
    ),
    (select count(distinct leg_root)::int from legs),
    (select count(distinct member_id)::int from legs) + (select n from self_count),
    (
      (select count(distinct leg_root) from legs) >= 3
      and (select count(distinct member_id) from legs) + (select n from self_count) >= 10
    ),
    (
      (select count(distinct leg_root) from legs) >= 6
      and (select count(distinct member_id) from legs) + (select n from self_count) >= 25
    ),
    (
      (select count(distinct leg_root) from legs) >= 6
      and (select count(distinct member_id) from legs) + (select n from self_count) >= 50
    ),
    (
      (select count(distinct leg_root) from legs) >= 9
      and (select count(distinct member_id) from legs) + (select n from self_count) >= 75
    ),
    (
      (select count(distinct leg_root) from legs) >= 12
      and (select count(distinct member_id) from legs) + (select n from self_count) >= 100
    ),
    (
      select count(distinct lm.leg_root)::int from legs lm
      join monthly_pv mp on mp.user_id = lm.member_id
        and mp.period_start = date_trunc('month', current_date)::date
        and mp.pv > 0
    ),
    (
      select count(distinct lm.leg_root)::int from legs lm
      where public.get_current_streak(lm.member_id) > 0
    ),
    (
      select count(distinct lm.leg_root)::int from legs lm
      join pipeline_periods pp on pp.user_id = lm.member_id
        and pp.period_type = 'monthly'
        and pp.period_start = date_trunc('month', current_date)::date
        and (
          pp.questions + pp.yeses + pp.qi1 + pp.qi2 + pp.is1 + pp.fu1
          + pp.is2 + pp.fu2 + pp.questionnaire + pp.launches
        ) > 0
    ),
    (select count(*)::int from call_ratings where user_id = p_user_id),
    (select count(*)::int from activity_logs where user_id = p_user_id and kind = 'sample_bag_given'),
    (exists (select 1 from activity_logs where user_id = p_user_id and kind = 'customer_survey_completed')),
    (exists (select 1 from activity_logs where user_id = p_user_id and kind = 'weekly_training_attended')),
    (exists (select 1 from activity_logs where user_id = p_user_id and kind = 'monthly_masterclass_attended')),
    (exists (select 1 from activity_logs where user_id = p_user_id and kind = 'quarterly_conference_attended')),
    (exists (select 1 from activity_logs where user_id = p_user_id and kind = 'story_practiced')),
    (
      select coalesce(max(cnt), 0)::int from (
        select count(*) as cnt from (
          select day - (row_number() over (order by day))::int * interval '1 day' as grp
          from app_opens
          where user_id = p_user_id
        ) islands
        group by grp
      ) runs
    ),
    (
      exists (
        select 1 from profiles
        where id = p_user_id
          and photo_url is not null and photo_url <> ''
          and hometown is not null and hometown <> ''
          and background is not null and background <> ''
          and favorite_audio_1 is not null and favorite_audio_1 <> ''
          and favorite_audio_2 is not null and favorite_audio_2 <> ''
          and favorite_audio_3 is not null and favorite_audio_3 <> ''
          and favorite_book_1 is not null and favorite_book_1 <> ''
          and favorite_book_2 is not null and favorite_book_2 <> ''
          and favorite_book_3 is not null and favorite_book_3 <> ''
          and team_impact is not null and team_impact <> ''
      )
    ),
    (select count(*)::int from candidates where user_id = p_user_id and notes <> ''),
    (select coalesce(max(depth), 0)::int from public.get_downline_with_depth(p_user_id)),
    (
      (
        select count(*)::int from (
          select distinct leg_root from legs
        ) my_legs
        where (
          select count(distinct sub.leg_root) from public.get_leg_members(my_legs.leg_root) sub
        ) >= 3
      ) >= 3
    ),
    (
      exists (
        select 1 from user_badges
        where badge_key = 'first_launch'
          and user_id in (select user_id from public.get_downline_user_ids(p_user_id))
      )
    ),
    (
      exists (
        select 1 from (
          select date_trunc('month', earned_at) as m, count(distinct user_id) as cnt
          from user_badges
          where badge_key = 'first_launch'
            and user_id in (select user_id from public.get_downline_user_ids(p_user_id))
          group by date_trunc('month', earned_at)
        ) t where cnt >= 2
      )
    ),
    (
      select count(*)::int from leaderboard_likes
      where entry_key = 'streak:' || p_user_id::text
         or entry_key = 'active_candidates:' || p_user_id::text
         or entry_key = 'game:' || p_user_id::text
         or entry_key like 'core300:%:' || p_user_id::text
         or entry_key like 'ditto:%:' || p_user_id::text
         or entry_key like ('milestone:' || p_user_id::text || ':%')
         or entry_key like 'qi1_rhythm:%:%:' || p_user_id::text
    ),
    (select count(*)::int from leaderboard_likes where liker_id = p_user_id),
    (select count(*)::int from candidates where user_id = p_user_id and filtered_out = true),
    (
      exists (
        select 1 from candidates
        where user_id = p_user_id and launched = false and filtered_out = false and current_step >= 1
      )
      and not exists (
        select 1 from candidates
        where user_id = p_user_id and launched = false and filtered_out = false
          and current_step >= 1 and notes = ''
      )
    ),
    (
      exists (
        select 1 from monthly_pv
        where user_id = p_user_id and pv >= 300 and extract(month from period_start) = 1
      )
    ),
    (
      exists (
        select 1 from monthly_pv j
        where j.user_id = p_user_id and extract(month from j.period_start) = 6 and j.pv >= 300
          and exists (
            select 1 from monthly_pv jl
            where jl.user_id = p_user_id and jl.pv >= 300
              and extract(month from jl.period_start) = 7
              and extract(year from jl.period_start) = extract(year from j.period_start)
          )
          and exists (
            select 1 from monthly_pv a
            where a.user_id = p_user_id and a.pv >= 300
              and extract(month from a.period_start) = 8
              and extract(year from a.period_start) = extract(year from j.period_start)
          )
      )
    ),
    (
      exists (
        select 1 from profiles dr
        where (
          dr.upline_id = p_user_id
          or dr.upline_id = (select household_id from profiles where id = p_user_id)
        )
        and exists (select 1 from candidates c where c.user_id = dr.id and c.launched = true)
      )
    ),
    (
      exists (
        select 1
        from profiles g1
        join profiles g2 on g2.upline_id = g1.id
        join profiles g3 on g3.upline_id = g2.id
        where (
          g1.upline_id = p_user_id
          or g1.upline_id = (select household_id from profiles where id = p_user_id)
        )
        and exists (
          select 1 from candidates c1
          where c1.user_id = g1.id and c1.launched and c1.launched_at is not null
            and exists (
              select 1 from candidates c2
              where c2.user_id = g2.id and c2.launched and c2.launched_at is not null
                and date_trunc('quarter', c2.launched_at) = date_trunc('quarter', c1.launched_at)
                and exists (
                  select 1 from candidates c3
                  where c3.user_id = g3.id and c3.launched and c3.launched_at is not null
                    and date_trunc('quarter', c3.launched_at) = date_trunc('quarter', c1.launched_at)
                )
            )
        )
      )
    ),
    (select count(*)::int from public.get_downline_with_depth(p_user_id) where depth >= 2),
    (
      select coalesce(max(cnt), 0)::int from (
        select count(*) as cnt from customer_sales
        where user_id = p_user_id
        group by extract(year from period_start)
      ) t
    ),
    (
      (select count(distinct candidate_id)::int from candidate_specific_resources where sent_by = p_user_id)
      + (select count(distinct recipient_id)::int from member_resources where sent_by = p_user_id)
    ),
    (
      select count(*)::int from pipeline_periods
      where last_edited_by = p_user_id and user_id <> p_user_id and period_type = 'daily'
    ),
    (
      (
        select count(*) from user_badges
        where user_id = p_user_id
          and badge_key in ('core_run_10', 'core_run_30', 'core_run_60', 'core_run_90', 'core_run_365')
      ) = 5
    ),
    (select count(*)::int from candidates where user_id = p_user_id),
    (select count(*)::int from contacts where user_id = p_user_id),
    (
      exists (
        select 1 from pipeline_periods
        where user_id = p_user_id and period_type = 'daily' and qi1 >= 1
      )
    ),
    (select coalesce(onboarding_unlocked_through, 1)::int from profiles where id = p_user_id),
    (
      exists (
        select 1 from candidates where user_id = p_user_id and launched = true and current_step = 9
      )
    ),
    (select coalesce(max(questionnaire), 0)::int from pipeline_periods where user_id = p_user_id and period_type = 'monthly'),
    (
      select coalesce(max(cnt), 0)::int from (
        select count(*) as cnt from calendar_events
        where creator_id = p_user_id
        group by date_trunc('month', event_at)
      ) t
    ),
    (
      exists (select 1 from sent_notifications where user_id = p_user_id or user_id is null)
      and (
        select max(created_at) from sent_notifications where user_id = p_user_id or user_id is null
      ) <= coalesce((select notifications_last_viewed_at from profiles where id = p_user_id), '-infinity'::timestamptz)
    ),
    (select count(*)::int from trivia_daily_results where user_id = p_user_id and total_count > 0 and correct_count = total_count),
    (exists (select 1 from snake_high_scores where user_id = p_user_id)),
    (select coalesce(max(times_improved), 0)::int from snake_high_scores where user_id = p_user_id),
    (select coalesce(max(best_score), 0)::int from game_high_scores where user_id = p_user_id),
    (
      select coalesce(max(cnt), 0)::int from (
        select count(*) as cnt from (
          select week_start - (row_number() over (order by week_start))::int * interval '1 week' as grp
          from (
            select date_trunc('week', day)::date as week_start
            from streak_days
            where user_id = p_user_id
              and (read and listen and daily_update and story_share or off_day)
              and extract(isodow from day) between 1 and 5
            group by date_trunc('week', day)
            having count(*) = 5
          ) perfect_weeks
        ) islands
        group by grp
      ) runs
    ),
    (
      select coalesce(max(cnt), 0)::int from (
        select count(*) as cnt from (
          select period_start - (row_number() over (order by period_start))::int * interval '1 month' as grp
          from monthly_pv
          where user_id = p_user_id and pv > 0
        ) islands
        group by grp
      ) runs
    ),
    (
      select coalesce(max(total), 0)::int from (
        select sum(qi1) as total from pipeline_periods
        where period_type = 'monthly'
          and (user_id = p_user_id or user_id in (select user_id from public.get_downline_user_ids(p_user_id)))
        group by period_start
      ) t
    ),
    (
      -- Fixed to require 8 different people/couples on the team to each
      -- individually hit 8 QI1s in the same month (like 8 of them earning
      -- their own "8 QI1s in a Month" badge at once) - not just the whole
      -- team's QI1s summed to 8, which any team of 10 clears trivially.
      -- Grouped by coalesce(household_id, id) so a linked spouse pair
      -- counts as one unit either way, matching self_count/leg_root.
      (select count(distinct member_id) from legs) + (select n from self_count) >= 10
      and (
        select coalesce(max(unit_count), 0) from (
          select pp.period_start, count(distinct coalesce(pr.household_id, pr.id)) as unit_count
          from pipeline_periods pp
          join profiles pr on pr.id = pp.user_id
          where pp.period_type = 'monthly'
            and pp.qi1 >= 8
            and (pp.user_id = p_user_id or pp.user_id in (select member_id from legs))
          group by pp.period_start
        ) t
      ) >= 8
    ),
    (
      exists (
        select 1 from profiles
        where id = p_user_id and dream_5_year <> '' and dream_10_year <> '' and dream_lifetime <> ''
      )
    ),
    (select count(distinct period)::int from goals where user_id = p_user_id),
    (
      exists (
        select 1 from goals g
        where g.user_id = p_user_id
          and g.metric in ('questions', 'yeses', 'qi1s')
          and g.target > 0
          and exists (
            select 1 from pipeline_periods pp
            where pp.user_id = p_user_id and pp.period_type = g.period
              and (
                (g.metric = 'questions' and pp.questions >= g.target)
                or (g.metric = 'yeses' and pp.yeses >= g.target)
                or (g.metric = 'qi1s' and pp.qi1 >= g.target)
              )
          )
      )
    ),
    (
      public.get_current_streak(p_user_id) >= 30
      and exists (
        select 1 from (
          select coalesce(
            (select household_id from profiles where id = p_user_id),
            (select id from profiles where household_id = p_user_id)
          ) as spouse_id
        ) s
        where s.spouse_id is not null
          and public.get_current_streak(s.spouse_id) >= 30
      )
    ),
    (select coalesce(sum(listen_count), 0)::int from streak_days where user_id = p_user_id),
    (select count(*)::int from book_completions where user_id = p_user_id),
    (
      exists (
        select 1 from profiles dr
        where dr.upline_id = p_user_id
           or dr.upline_id = (select household_id from profiles where id = p_user_id)
      )
      and not exists (
        select 1 from profiles dr
        where (
          dr.upline_id = p_user_id
          or dr.upline_id = (select household_id from profiles where id = p_user_id)
        )
        and not exists (select 1 from user_badges ub where ub.user_id = dr.id)
      )
    ),
    (
      exists (
        select 1 from candidates
        where user_id = p_user_id and launched = true and launched_at is not null
          and launched_at <= now() - interval '1 year'
      )
    ),
    (
      select count(distinct cat)::int
      from customer_sales, unnest(categories) as cat
      where user_id = p_user_id
    ),
    (select count(*)::int from customer_sales where user_id = p_user_id and 'XS' = any(categories)),
    (select count(*)::int from customer_sales where user_id = p_user_id and 'Amway Home' = any(categories)),
    (
      select coalesce(max(total), 0)::int from (
        select sum(story_shares) as total from streak_days
        where user_id = p_user_id
        group by date_trunc('month', day)
      ) t
    ),
    (select coalesce(sum(story_shares), 0)::int from streak_days where user_id = p_user_id),
    (select count(distinct call_type)::int from call_ratings where user_id = p_user_id),
    (select count(*)::int from call_ratings where user_id = p_user_id and call_type = 'QI2'),
    (select count(*)::int from call_ratings where user_id = p_user_id and call_type = 'FU1'),
    (select count(*)::int from call_ratings where user_id = p_user_id and call_type = 'FU2'),
    (select count(*)::int from candidates where user_id = p_user_id and (is1_watched or is2_watched)),
    (
      select count(*)::int from candidates
      where user_id = p_user_id
        and (is1_session_mode = 'virtual' or is2_session_mode = 'virtual')
    ),
    (
      select count(*)::int from candidates
      where user_id = p_user_id
        and (is1_session_mode = 'in_person' or is2_session_mode = 'in_person')
    ),
    (select coalesce(max(read_minutes), 0)::int from streak_days where user_id = p_user_id),
    (select coalesce(sum(read_minutes), 0)::int from streak_days where user_id = p_user_id),
    (
      exists (
        select 1 from candidates c
        where c.user_id = p_user_id
          and (select count(*) from candidate_specific_resources csr where csr.candidate_id = c.id) >= 1
          and (select count(*) from candidate_resource_completions crc where crc.candidate_id = c.id)
              >= (select count(*) from candidate_specific_resources csr where csr.candidate_id = c.id)
      )
    ),
    (
      select count(*)::int from streak_days s1
      join streak_days s2 on s2.day = s1.day
        and s2.user_id = coalesce(
          (select household_id from profiles where id = p_user_id),
          (select id from profiles where household_id = p_user_id)
        )
      where s1.user_id = p_user_id
        and s1.read and s1.listen and s1.daily_update and s1.story_share
        and s2.read and s2.listen and s2.daily_update and s2.story_share
    ),
    (select coalesce(sum(meetings), 0)::int from streak_days where user_id = p_user_id),
    (
      exists (select 1 from game_high_scores where user_id = p_user_id)
      and exists (select 1 from snake_high_scores where user_id = p_user_id)
      and exists (select 1 from trivia_daily_results where user_id = p_user_id)
    ),
    (select coalesce(max(best_score), 0)::int from snake_high_scores where user_id = p_user_id),
    (
      exists (
        select 1 from pipeline_periods
        where user_id = p_user_id and period_type = 'daily' and qi1 >= 1
          and extract(isodow from period_start) in (6, 7)
      )
    ),
    (
      select coalesce(max(cnt), 0)::int from (
        select count(*) as cnt from (
          select day - (row_number() over (order by day))::int * interval '1 day' as grp
          from streak_days
          where user_id = p_user_id and (read or listen or daily_update or story_share)
        ) islands
        group by grp
      ) runs
    ),
    (
      exists (
        select 1 from customer_sales
        where user_id = p_user_id
        group by description
        having count(*) >= 3
      )
    ),
    (
      select coalesce(max(cnt), 0)::int from (
        select count(*) as cnt from customer_sales
        where user_id = p_user_id
        group by period_start
      ) t
    ),
    (
      exists (
        select 1 from (
          select period_start, count(distinct user_id) as cnt
          from monthly_pv
          where pv >= 300
            and user_id in (select user_id from public.get_downline_user_ids(p_user_id))
          group by period_start
        ) t
        where cnt >= 3
      )
    ),
    (
      exists (
        select 1 from (
          select period_start, count(distinct user_id) as cnt
          from monthly_pv
          where day1_ditto_pv >= 100
            and user_id in (select user_id from public.get_downline_user_ids(p_user_id))
          group by period_start
        ) t
        where cnt >= 3
      )
    ),
    (select count(distinct target_id)::int from onboarding_grants where granter_id = p_user_id),
    (
      select count(*)::int from app_opens sat
      join app_opens sun on sun.user_id = sat.user_id and sun.day = sat.day + 1
      where sat.user_id = p_user_id and extract(isodow from sat.day) = 6
    ),
    (
      (select count(distinct leg_root) from legs) >= 6
      and (select coalesce(max(depth), 0) from public.get_downline_with_depth(p_user_id)) >= 3
    ),
    (
      exists (
        select 1 from public.get_downline_with_depth(p_user_id) d
        where d.depth >= 4
          and exists (select 1 from candidates c where c.user_id = d.member_id and c.launched = true)
      )
    ),
    (select count(*)::int from call_ratings where user_id = p_user_id and call_type = 'Questionnaire'),
    (exists (select 1 from push_subscriptions where user_id = p_user_id)),
    (exists (select 1 from calendar_events where creator_id = p_user_id and scope = 'downline')),
    (exists (select 1 from profiles where id = p_user_id and photo_url is not null and photo_url <> '')),
    (exists (select 1 from profiles where id = p_user_id and hometown is not null and hometown <> '')),
    (
      exists (
        select 1 from profiles
        where id = p_user_id
          and favorite_audio_1 is not null and favorite_audio_1 <> ''
          and favorite_audio_2 is not null and favorite_audio_2 <> ''
          and favorite_audio_3 is not null and favorite_audio_3 <> ''
      )
    ),
    (
      exists (
        select 1 from profiles
        where id = p_user_id
          and favorite_book_1 is not null and favorite_book_1 <> ''
          and favorite_book_2 is not null and favorite_book_2 <> ''
          and favorite_book_3 is not null and favorite_book_3 <> ''
      )
    ),
    (select count(distinct item)::int from streak_days, unnest(listen_items) as item where user_id = p_user_id),
    (
      public.get_current_streak(p_user_id) >= 14
      and public.get_current_trivia_streak(p_user_id) >= 14
    ),
    (
      exists (
        select 1 from profiles where id = p_user_id
          and dream_5_year <> '' and dream_10_year <> '' and dream_lifetime <> ''
      )
      and exists (
        select 1 from profiles sp
        where sp.id = coalesce(
          (select household_id from profiles where id = p_user_id),
          (select id from profiles where household_id = p_user_id)
        )
        and sp.dream_5_year <> '' and sp.dream_10_year <> '' and sp.dream_lifetime <> ''
      )
    ),
    (
      (
        select count(*)::int from (
          select distinct leg_root from legs
        ) roots
        where (
          select count(distinct sub.member_id) from public.get_leg_members(roots.leg_root) sub
        ) >= 5
      ) >= 3
    ),
    (
      (
        select count(*)::int from generate_series(0, 3) as g(n)
        where exists (
          select 1 from (select distinct leg_root from legs) roots
          join profiles p on p.id = roots.leg_root
          where date_trunc('quarter', p.created_at) = date_trunc('quarter', current_date) - (g.n * interval '3 months')
        )
      ) = 4
    ),
    (
      exists (
        select 1 from contacts c
        join candidates cd on cd.user_id = c.user_id and lower(trim(cd.name)) = lower(trim(c.name))
        where c.user_id = p_user_id
      )
    ),
    (select count(*)::int from candidates where user_id = p_user_id and launched = false and filtered_out = false),
    (
      exists (
        select 1 from onboarding_grants og1
        where og1.granter_id = p_user_id
          and exists (select 1 from onboarding_grants og2 where og2.granter_id = og1.target_id)
      )
    ),
    (exists (select 1 from assistant_messages where user_id = p_user_id and image_data is not null)),
    (select coalesce(sum(correct_count), 0)::int from trivia_daily_results where user_id = p_user_id),
    (
      exists (
        select 1 from streak_days
        where user_id = p_user_id and extract(month from day) = 2 and extract(day from day) = 29
          and (read or listen or daily_update or story_share)
      )
    ),
    (
      exists (
        select 1 from streak_days
        where user_id = p_user_id and extract(month from day) = 1 and extract(day from day) = 1
          and (read or listen or daily_update or story_share)
      )
    ),
    (
      exists (
        select 1 from streak_days
        where user_id = p_user_id and extract(month from day) = 7 and extract(day from day) = 4
          and (read or listen or daily_update or story_share)
      )
    ),
    (
      select count(*)::int from user_badges ub
      where ub.user_id = p_user_id
        and ub.earned_at <= (select created_at from profiles where id = p_user_id) + interval '30 days'
        and ub.badge_key not in ('grand_slam', 'half_century', 'century_club', 'legend', 'halfway_there', 'halfway_there_plus')
    ),
    (
      exists (
        select 1 from monthly_pv mp
        where mp.user_id = p_user_id and mp.pv >= 300
          and (
            select coalesce(max(qi1), 0) from pipeline_periods
            where user_id = p_user_id and period_type = 'monthly' and period_start = mp.period_start
          ) >= 10
          and (
            select count(*) from streak_days sd
            where sd.user_id = p_user_id and date_trunc('month', sd.day) = mp.period_start
              and (sd.read and sd.listen and sd.daily_update and sd.story_share or sd.off_day)
          ) >= extract(day from (mp.period_start + interval '1 month' - interval '1 day'))::int
      )
    ),
    (
      select count(*)::int from (
        select count(*) as cnt from (
          select day - (row_number() over (order by day))::int * interval '1 day' as grp
          from streak_days
          where user_id = p_user_id and (read and listen and daily_update and story_share or off_day)
        ) islands
        group by grp
      ) runs
      where cnt >= 30
    ),
    (
      exists (select 1 from candidates where user_id = p_user_id and launched = false and filtered_out = false)
      and exists (select 1 from goals where user_id = p_user_id)
      and public.get_current_streak(p_user_id) > 0
    ),
    (
      exists (
        select 1 from event_attendances ea
        join team_event_albums a on a.id = ea.album_id
        where ea.user_id = p_user_id
          and a.event_date between (select created_at::date from profiles where id = p_user_id)
            and (select created_at::date from profiles where id = p_user_id) + 30
      )
    ),
    (
      select coalesce(max(cnt), 0)::int from (
        select count(*) as cnt from (
          select period_start - (row_number() over (order by period_start))::int * interval '1 month' as grp
          from pipeline_periods
          where user_id = p_user_id and period_type = 'monthly' and qi1 >= 8
        ) islands
        group by grp
      ) runs
    ),
    (
      select coalesce(max(cnt), 0)::int from (
        select count(*) as cnt from (
          select period_start - (row_number() over (order by period_start))::int * interval '1 month' as grp
          from pipeline_periods
          where user_id = p_user_id and period_type = 'monthly' and qi1 >= 10
        ) islands
        group by grp
      ) runs
    ),
    (
      select coalesce(max(cnt), 0)::int from (
        select count(distinct roots.leg_root) as cnt
        from (select distinct leg_root from legs) roots
        join profiles p on p.id = roots.leg_root
        group by extract(year from p.created_at)
      ) t
    ),
    -- Candidates actively in this person's own pipeline right now
    -- (not Launched, not Filtered Out, past the bare "Yes" step) - backs
    -- the Pipeline (Personal) 5/10/15/20 badges. A live count, not a
    -- lifetime max like most other metrics here, since "how many are in
    -- my pipeline today" is inherently a snapshot - it can go up or back
    -- down (a launch or a filter-out reduces it) without that being a
    -- regression worth losing the badge over, so like every other
    -- >= threshold check this only ever needs to have been true once.
    (
      select count(*)::int from candidates
      where user_id = p_user_id and launched = false and filtered_out = false and current_step >= 1
    ),
    -- Same idea, but this person's candidates AND every downline
    -- member's candidates combined - backs the Pipeline (Team) 5/10/15/20
    -- badges. Same self-plus-downline join get_downline_user_ids already
    -- powers for every other "_team" metric above.
    (
      select count(*)::int from candidates
      where launched = false and filtered_out = false and current_step >= 1
        and (
          user_id = p_user_id
          or user_id in (select user_id from public.get_downline_user_ids(p_user_id))
        )
    );
$$;

grant execute on function public.get_badge_metrics(uuid) to authenticated;

-- The sole definition of sent_notifications' kind check constraint (see
-- the note back at the table's own CREATE TABLE block) - every kind ever
-- added lives in this one list, most-recently 'story_liked'/
-- 'story_commented' (merged in from a second drop/add-constraint block
-- that had drifted in further down the file - exactly the mistake this
-- comment already warned against once; consolidated back into this one
-- block rather than repeating it) plus 'budget_worksheet_completed' (My
-- Budget). Add new kinds by editing this list in place; never add a
-- second drop/add-constraint block elsewhere in this file for the same
-- constraint.
alter table sent_notifications drop constraint if exists sent_notifications_kind_check;
alter table sent_notifications add constraint sent_notifications_kind_check check (
  kind in (
    'daily_stat_leaders', 'weekly_stat_leaders', 'monthly_stat_leaders', 'core_run_reminder',
    'calendar_reminder', 'calendar_event_added', 'call_rating_submitted', 'core_run_completed',
    'pipeline_5plus', 'onboarding_unlocked', 'games_unlocked', 'badge_earned',
    'mission_reminder', 'volume_reminder', 'goals_reminder',
    'leaderboard_liked', 'story_posted', 'candidate_launched', 'candidate_resource_completed',
    'prospect_link_visited', 'member_resource_sent', 'library_resource_added', 'streak_milestone_reached',
    'downline_signup_linked', 'trivia_streak_reminder', 'app_inactive_reminder', 'streak_break_downline',
    'admin_weekly_report', 'engagement_filler',
    'candidate_filtered_out', 'customer_sale_logged', 'onboarding_completed',
    'story_liked', 'story_commented', 'budget_worksheet_completed'
  )
);

-- Additive: dedups the prospect_link_visited push to at most once per
-- candidate per day - without this, a candidate refreshing their
-- resources page (or leaving the tab open and coming back) would fire a
-- fresh push to their rep every single time, which is noise, not signal.
-- Written by the anonymous (no rep session) /api/notify/prospect-event
-- route, same access-code-is-the-only-credential trust model every
-- other /prospect write already uses.
alter table candidates add column if not exists last_visit_notified_on date;

-- ============================================================
-- STORIES
-- A daily, rotating business-building prompt (STORY_PROMPTS in
-- lib/constants.ts - same "list lives in TS, not a table" convention as
-- CANDIDATE_STEP_RESOURCES/ONBOARDING_SESSIONS, since it's fixed
-- editorial content, not user data) that everyone on the team answers
-- with a photo post. Company-wide visible (same `for select using
-- (true)` convention as company_events/team_event_albums/event_media)
-- rather than scoped to a downline - the whole point is a shared daily
-- prompt everyone sees the same answers to, like Today's Sales.
-- "Expires" after 24 hours purely by no longer being returned by
-- get_active_stories() below - nothing ever deletes the row, so there's
-- no real cleanup job needed, just like get_daily_sales_feed()'s
-- `created_at::date = current_date` window naturally starting fresh
-- every midnight.
-- ============================================================
create table if not exists story_posts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  prompt text not null,
  photo_url text not null,
  caption text not null default '',
  created_at timestamptz not null default now()
);

-- Renamed once video posts became possible - "photo_url" holding a video
-- link read as a bug waiting to happen. Same conditional-rename pattern
-- streak_days.read_pages -> read_minutes uses above, so this stays a
-- no-op on a re-run against a database that's already been migrated.
do $$
begin
  if exists (
    select 1 from information_schema.columns
    where table_name = 'story_posts' and column_name = 'photo_url'
  ) and not exists (
    select 1 from information_schema.columns
    where table_name = 'story_posts' and column_name = 'media_url'
  ) then
    alter table story_posts rename column photo_url to media_url;
  elsif not exists (
    select 1 from information_schema.columns
    where table_name = 'story_posts' and column_name = 'media_url'
  ) then
    alter table story_posts add column media_url text not null default '';
  end if;
end $$;

-- Additive: which kind of file media_url actually points to, same
-- convention as event_media.media_type - drives whether a story renders
-- as an <img> or a <video> client-side.
alter table story_posts add column if not exists media_type text not null default 'photo';
alter table story_posts drop constraint if exists story_posts_media_type_check;
alter table story_posts add constraint story_posts_media_type_check check (
  media_type in ('photo', 'video')
);

alter table story_posts enable row level security;

drop policy if exists "story_posts_select_all" on story_posts;
create policy "story_posts_select_all" on story_posts for select using (true);

drop policy if exists "story_posts_insert_own" on story_posts;
create policy "story_posts_insert_own" on story_posts for insert with check (user_id = auth.uid());

-- Own post can be taken down early (posted the wrong thing, changed
-- their mind); admin can remove anything, same as every other
-- team-wide-visible content table in this file.
drop policy if exists "story_posts_delete_own_or_admin" on story_posts;
create policy "story_posts_delete_own_or_admin" on story_posts for delete using (
  user_id = auth.uid() or public.is_app_admin()
);

-- Public-read storage bucket for the actual story photo/video files,
-- same per-user-folder pattern as avatars - anyone can view, only the
-- uploader can insert/delete their own folder's files. Name kept as
-- "story-photos" even now that videos live here too - renaming a
-- storage bucket means moving every existing object, not just editing
-- a column, so it wasn't worth it for a name that's otherwise invisible
-- to anyone but a developer reading this file.
insert into storage.buckets (id, name, public)
values ('story-photos', 'story-photos', true)
on conflict (id) do nothing;

-- Explicit per-bucket cap instead of leaving file_size_limit null (which
-- falls back to whatever the project's dashboard-configured global
-- default happens to be - often too small for a real phone video clip,
-- and invisible from this file since it's not something a SQL migration
-- can see or change). 200MB comfortably covers a 20-30 second phone
-- video at typical quality with headroom to spare. Re-runnable update
-- (not just the initial insert above) so this takes effect even on a
-- bucket that already existed before this line was added.
update storage.buckets set file_size_limit = 209715200 where id = 'story-photos';

drop policy if exists "story_photos_bucket_public_read" on storage.objects;
create policy "story_photos_bucket_public_read" on storage.objects for select
using (bucket_id = 'story-photos');

drop policy if exists "story_photos_bucket_insert_own" on storage.objects;
create policy "story_photos_bucket_insert_own" on storage.objects for insert
with check (bucket_id = 'story-photos' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists "story_photos_bucket_delete_own" on storage.objects;
create policy "story_photos_bucket_delete_own" on storage.objects for delete
using (bucket_id = 'story-photos' and (storage.foldername(name))[1] = auth.uid()::text);

-- Every story posted in the last 24 hours, newest first, joined to the
-- poster's name/team - same shape/intent as get_daily_sales_feed()
-- (security definer so it's readable team-wide regardless of who's
-- calling, computed fresh on every load rather than needing a cron to
-- "expire" anything).
--
-- Dropped first since the return shape changed (photo_url -> media_url,
-- plus a new media_type column) - `create or replace` can't change a
-- function's return type.
drop function if exists public.get_active_stories();
create or replace function public.get_active_stories()
returns table (
  story_id uuid,
  user_id uuid,
  first_name text,
  last_name text,
  team text,
  prompt text,
  media_url text,
  media_type text,
  caption text,
  created_at timestamptz
)
language sql
stable
security definer
set search_path = public
as $$
  select sp.id, pr.id, pr.first_name, pr.last_name, pr.team, sp.prompt, sp.media_url, sp.media_type, sp.caption, sp.created_at
  from story_posts sp
  join profiles pr on pr.id = sp.user_id
  where sp.created_at > now() - interval '24 hours'
  order by sp.created_at desc;
$$;

grant execute on function public.get_active_stories() to authenticated;

-- Manual reminder flag for the Gemini Assistant Google Group - the app
-- has no way to call Google's API to add/remove members (the account
-- behind the Gem is a personal Gmail, not Workspace, so there's no
-- Admin SDK access), so this just tracks "has the rep marked this done"
-- for the reminder card shown on a launched candidate's card.
alter table candidates add column if not exists gemini_group_added boolean not null default false;

-- ============================================================
-- 13. FREE PLATFORM UPGRADES (Realtime + full-text search)
-- Three additions that ride entirely on infrastructure already paid
-- for - Supabase Realtime (same Postgres database, just a different
-- read mode) and Postgres full-text search (native to Postgres) - no
-- new service, no new bill, unlike the Assistant/SMS-style additions
-- discussed but not built.
-- ============================================================

-- Real full-text search on candidates (name + notes), replacing the
-- Search page's two separate ilike queries. A generated column instead
-- of a trigger - stays in sync automatically, no trigger function to
-- maintain. Name weighted 'A' (matches rank higher) over notes 'B'.
alter table candidates add column if not exists search_vector tsvector
  generated always as (
    setweight(to_tsvector('english', coalesce(name, '')), 'A') ||
    setweight(to_tsvector('english', coalesce(notes, '')), 'B')
  ) stored;

create index if not exists candidates_search_vector_idx on candidates using gin (search_vector);

-- Realtime: lets the client subscribe to live changes on these two
-- tables (unread notification badge, live Leaderboard like counts)
-- instead of only refreshing on next load. Guarded with an existence
-- check since re-adding an already-published table errors rather than
-- no-ops, unlike every other statement in this file.
do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and tablename = 'sent_notifications'
  ) then
    alter publication supabase_realtime add table sent_notifications;
  end if;
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and tablename = 'leaderboard_likes'
  ) then
    alter publication supabase_realtime add table leaderboard_likes;
  end if;
end $$;

-- 15. INSIGHTS TAB -------------------------------------------------------
-- Personal analytics hub - stage conversion rates, live pace projection,
-- a Core-Run-vs-launches correlation view, a downline rollup trend, and
-- a user-configurable pinned-KPI row. Every number it shows already
-- exists in pipeline_periods/streak_days; the only new state needed is
-- which stage keys someone chose to pin at the top of their own page.
alter table profiles add column if not exists pinned_kpis text[] not null default array['questions','yeses','qi1','launches'];

alter table profiles drop constraint if exists profiles_pinned_kpis_check;
alter table profiles add constraint profiles_pinned_kpis_check check (
  pinned_kpis <@ array['questions','yeses','qi1','qi2','is1','fu1','is2','fu2','questionnaire','launches']
);

-- 16. LEADERBOARD: SPOTLIGHT + ARENA TABS --------------------------------
-- Two more brainstormed tabs (Spotlight, Arena) that turned out to overlap
-- enough with the existing Leaderboard page that they became two more
-- category tabs on it instead of two more nav entries - Arena is still
-- ranking-based content, and Spotlight's percentile framing is literally
-- about the rank display Leaderboard already has.

-- Your Rank: where the caller stands (rank + percentile) among everyone
-- who logged a pipeline_periods row for a given period/stage. The stage
-- key has to be interpolated into the query (there's no column-name bind
-- parameter), so it's validated against the same fixed PIPELINE_STAGES
-- list as every other stage-key check constraint in this file before
-- going anywhere near format() - the same dynamic-SQL-with-an-allowlist
-- pattern the storage-bucket RLS loop earlier in this file already uses.
create or replace function public.get_my_rank(
  p_period_type text,
  p_period_start date,
  p_stage_key text
)
returns table (rank bigint, total bigint, value int)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_sql text;
begin
  if p_stage_key not in (
    'questions','yeses','qi1','qi2','is1','fu1','is2','fu2','questionnaire','launches'
  ) then
    raise exception 'invalid stage key: %', p_stage_key;
  end if;
  v_sql := format(
    $q$
      with ranked as (
        select user_id, %I as value,
          rank() over (order by %I desc) as rnk,
          count(*) over () as total
        from pipeline_periods
        where period_type = $1 and period_start = $2
      )
      select rnk, total, value from ranked where user_id = $3
    $q$,
    p_stage_key, p_stage_key
  );
  return query execute v_sql using p_period_type, p_period_start, auth.uid();
end;
$$;

grant execute on function public.get_my_rank(text, date, text) to authenticated;

-- Rising Star: the single biggest week-over-week Questions gainer -
-- weekly only (a daily/monthly equivalent would need a different
-- previous-period offset, and Questions is the one metric everyone logs
-- regardless of where they are in the pipeline). Ties aren't broken
-- further - whoever sorts first wins the one row returned, same
-- "good enough, not worth a tiebreak rule" call as other single-winner
-- leaderboard rows in this file.
create or replace function public.get_rising_star(p_period_start date)
returns table (
  user_id uuid, first_name text, last_name text, team text,
  this_week int, last_week int, delta int
)
language sql
stable
security definer
set search_path = public
as $$
  with cur as (
    select user_id, questions from pipeline_periods
    where period_type = 'weekly' and period_start = p_period_start
  ),
  prev as (
    select user_id, questions from pipeline_periods
    where period_type = 'weekly' and period_start = (p_period_start - interval '7 days')::date
  )
  select p.id, p.first_name, p.last_name, p.team,
    coalesce(c.questions, 0), coalesce(pr.questions, 0),
    coalesce(c.questions, 0) - coalesce(pr.questions, 0) as delta
  from profiles p
  join cur c on c.user_id = p.id
  left join prev pr on pr.user_id = p.id
  where p.team is not null
  order by delta desc
  limit 1;
$$;

grant execute on function public.get_rising_star(date) to authenticated;

-- Wall of Fame: a real historical feed, not a new log table - reads back
-- team-wide (bypassing the normal only-yours-or-broadcast sent_notifications
-- RLS, same security-definer carve-out get_recent_milestones/get_new_members
-- already use) instead of logging anything new. Deliberately limited to
-- streak_milestone_reached and badge_earned - the only two kinds where
-- sent_notifications.user_id is actually the achiever. candidate_launched
-- and onboarding_completed both notify the achiever's UPLINE, not the
-- achiever themselves, so their rows' user_id would credit the wrong
-- person here.
create or replace function public.get_wall_of_fame(p_limit int default 30)
returns table (
  user_id uuid, first_name text, last_name text, team text,
  kind text, title text, body text, created_at timestamptz
)
language sql
stable
security definer
set search_path = public
as $$
  select p.id, p.first_name, p.last_name, p.team, sn.kind, sn.title, sn.body, sn.created_at
  from sent_notifications sn
  join profiles p on p.id = sn.user_id
  where sn.kind in ('streak_milestone_reached', 'badge_earned')
    and p.team is not null
  order by sn.created_at desc
  limit p_limit;
$$;

grant execute on function public.get_wall_of_fame(int) to authenticated;

-- Hall of Records: permanent all-time company bests, one row per record -
-- distinct from Wall of Fame above (a feed of individual milestone
-- *events*) and from the Team Leaders lists elsewhere (rolling-window
-- averages) - this is the single best day/month/streak/launch ever
-- logged, company-wide, that never gets bumped by a rolling window
-- aging out. Only the streak record needs the "islands" gaps-and-islands
-- trick get_longest_streak already uses per-person - here it runs across
-- every user_id at once (partitioned, not filtered to one) to find the
-- single best streak anyone has ever hit. A record with no qualifying
-- data yet (nobody's launched a candidate, for instance) simply
-- contributes no row rather than a placeholder.
create or replace function public.get_hall_of_records()
returns table (
  record_key text,
  title text,
  icon text,
  value numeric,
  unit text,
  first_name text,
  last_name text,
  team text,
  user_id uuid,
  achieved_on date
)
language sql
stable
security definer
set search_path = public
as $$
  with streak_record as (
    with qualifying as (
      select sd.user_id, sd.day from streak_days sd
      where sd.read and sd.listen and sd.daily_update and sd.story_share or sd.off_day
    ),
    islands as (
      select q.user_id, q.day,
        q.day - (row_number() over (partition by q.user_id order by q.day))::int * interval '1 day' as grp
      from qualifying q
    ),
    lengths as (
      select i.user_id, count(*) as cnt, max(i.day) as end_day
      from islands i
      group by i.user_id, i.grp
    )
    select l.user_id, l.cnt::numeric as value, l.end_day as achieved_on
    from lengths l
    order by l.cnt desc
    limit 1
  ),
  questions_record as (
    select pp.user_id, pp.questions::numeric as value, pp.period_start as achieved_on
    from pipeline_periods pp
    where pp.period_type = 'daily'
    order by pp.questions desc nulls last
    limit 1
  ),
  yeses_record as (
    select pp.user_id, pp.yeses::numeric as value, pp.period_start as achieved_on
    from pipeline_periods pp
    where pp.period_type = 'daily'
    order by pp.yeses desc nulls last
    limit 1
  ),
  qi1_record as (
    select pp.user_id, pp.qi1::numeric as value, pp.period_start as achieved_on
    from pipeline_periods pp
    where pp.period_type = 'daily'
    order by pp.qi1 desc nulls last
    limit 1
  ),
  launch_record as (
    select c.user_id, (c.launched_at::date - c.connected_date)::numeric as value, c.launched_at::date as achieved_on
    from candidates c
    where c.launched and c.launched_at is not null
    order by (c.launched_at::date - c.connected_date) asc
    limit 1
  ),
  pv_record as (
    select mp.user_id, mp.pv::numeric as value, mp.period_start as achieved_on
    from monthly_pv mp
    order by mp.pv desc nulls last
    limit 1
  ),
  combined as (
    select 'streak' as record_key, 'Longest Core Run Streak' as title, '🔥' as icon,
      value, 'days' as unit, user_id, achieved_on
    from streak_record
    union all
    select 'questions', 'Most Questions in a Day', '❓', value, 'in one day', user_id, achieved_on
    from questions_record
    union all
    select 'yeses', 'Most Yeses in a Day', '✅', value, 'in one day', user_id, achieved_on
    from yeses_record
    union all
    select 'qi1', 'Most QI1s in a Day', '🎯', value, 'in one day', user_id, achieved_on
    from qi1_record
    union all
    select 'launch', 'Fastest Launch', '⚡', value, 'days from connect to launch', user_id, achieved_on
    from launch_record
    union all
    select 'pv', 'Highest PV in a Month', '🚀', value, 'PV', user_id, achieved_on
    from pv_record
  )
  select c.record_key, c.title, c.icon, c.value, c.unit,
    pr.first_name, pr.last_name, pr.team, c.user_id, c.achieved_on
  from combined c
  join profiles pr on pr.id = c.user_id
  where c.value > 0;
$$;

grant execute on function public.get_hall_of_records() to authenticated;

-- Everyone with a team, for the Spotlight tab's "this week's random
-- teammate" pick - the actual randomness (seeded by week number, so
-- everyone sees the same pick all week rather than a new one per reload)
-- happens client-side over this list, same as how weekStart-based
-- determinism already works elsewhere in the app.
--
-- Dropped first even on what was originally this function's first-ever
-- definition: two later sections in this same file redefine it again
-- with a wider return shape (last_active_at, then photo_url), and once
-- a database has run past either of those, re-running the WHOLE file
-- from the top hits this bare create-or-replace before it ever reaches
-- either later drop - without this drop, that's the exact
-- "cannot change return type of existing function" (42P13) Postgres
-- throws when a create-or-replace tries to narrow an existing
-- function's columns back down.
drop function if exists public.get_all_team_members();
create or replace function public.get_all_team_members()
returns table (user_id uuid, first_name text, last_name text, team text)
language sql
stable
security definer
set search_path = public
as $$
  select id, first_name, last_name, team from profiles where team is not null order by id;
$$;

grant execute on function public.get_all_team_members() to authenticated;

-- Arena: admin-created, time-boxed team competitions with their own
-- leaderboard - distinct from the evergreen period-based Leaderboard
-- tabs, which never end and always cover the whole team on a fixed
-- daily/weekly/monthly cadence.
create table if not exists team_challenges (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  stage_key text not null check (
    stage_key in ('questions','yeses','qi1','qi2','is1','fu1','is2','fu2','questionnaire','launches')
  ),
  starts_on date not null,
  ends_on date not null check (ends_on >= starts_on),
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);

alter table team_challenges enable row level security;

-- Visible to the whole team, same as every other Leaderboard tab - only
-- creating/editing/removing a challenge is admin-only.
drop policy if exists "team_challenges_select_all" on team_challenges;
create policy "team_challenges_select_all" on team_challenges for select using (true);

drop policy if exists "team_challenges_admin_insert" on team_challenges;
create policy "team_challenges_admin_insert" on team_challenges for insert with check (public.is_app_admin());

drop policy if exists "team_challenges_admin_update" on team_challenges;
create policy "team_challenges_admin_update" on team_challenges for update using (public.is_app_admin());

drop policy if exists "team_challenges_admin_delete" on team_challenges;
create policy "team_challenges_admin_delete" on team_challenges for delete using (public.is_app_admin());

-- A challenge's own leaderboard: sums daily pipeline_periods for its
-- stage_key across its date range, for everyone on a team - same
-- allowlisted-then-format()'d dynamic SQL as get_my_rank above, since
-- stage_key again has to be interpolated as a column name.
create or replace function public.get_challenge_leaderboard(p_challenge_id uuid)
returns table (user_id uuid, first_name text, last_name text, team text, value bigint)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_stage text;
  v_start date;
  v_end date;
  v_sql text;
begin
  select stage_key, starts_on, ends_on into v_stage, v_start, v_end
  from team_challenges where id = p_challenge_id;
  if v_stage is null then
    return;
  end if;
  v_sql := format(
    $q$
      select p.id, p.first_name, p.last_name, p.team, coalesce(sum(pp.%I), 0)::bigint as value
      from profiles p
      left join pipeline_periods pp on pp.user_id = p.id and pp.period_type = 'daily'
        and pp.period_start between $1 and $2
      where p.team is not null
      group by p.id, p.first_name, p.last_name, p.team
      order by value desc
    $q$,
    v_stage
  );
  return query execute v_sql using v_start, v_end;
end;
$$;

grant execute on function public.get_challenge_leaderboard(uuid) to authenticated;

-- 17. BADGES: VAULT TAB --------------------------------------------------
-- The last of the brainstormed tabs (Vault) folded into an existing page
-- rather than becoming its own nav entry - a personal career-highlight
-- archive belongs next to Badges (also personal, also achievement-
-- tracking), not off on its own.

-- Personal Bests: the single best day/week/month ever logged for each of
-- the four headline stats, unpivoted with a plain UNION ALL rather than
-- the format()/execute dynamic SQL get_my_rank/get_challenge_leaderboard
-- use elsewhere - only 4 fixed stage columns are ever needed here, so
-- there's no column name to interpolate and no allowlist to check.
-- Guarded to self/upline/admin, same shape as every other per-person RPC
-- in this file, even though the client only ever calls this with its own
-- id today.
create or replace function public.get_personal_bests(p_user_id uuid)
returns table (period_type text, stage_key text, best_value int, period_start date)
language sql
stable
security definer
set search_path = public
as $$
  with unpivoted as (
    select period_type, period_start, 'questions' as stage_key, questions as value
    from pipeline_periods where user_id = p_user_id
    union all
    select period_type, period_start, 'yeses', yeses from pipeline_periods where user_id = p_user_id
    union all
    select period_type, period_start, 'qi1', qi1 from pipeline_periods where user_id = p_user_id
    union all
    select period_type, period_start, 'launches', launches from pipeline_periods where user_id = p_user_id
  ),
  ranked as (
    select *, row_number() over (partition by period_type, stage_key order by value desc, period_start desc) as rn
    from unpivoted
  )
  select period_type, stage_key, value, period_start
  from ranked
  where rn = 1
    and (
      p_user_id = auth.uid()
      or public.is_upline_of(auth.uid(), p_user_id)
      or public.is_app_admin()
    );
$$;

grant execute on function public.get_personal_bests(uuid) to authenticated;

-- 18. STORIES: LAST ACTIVE + LIKES/COMMENTS ------------------------------
-- Live-only presence made Pulse's "Active Now" list empty almost all the
-- time in practice - the odds of two specific people having the app open
-- in the exact same moment are low. A persisted last_active_at closes
-- that gap with a "Recently Active" list underneath it.
alter table profiles add column if not exists last_active_at timestamptz;

-- Same "column list keeps growing, drop first" note get_badge_metrics'
-- own definition already carries - Postgres won't let create-or-replace
-- change an existing return-table shape.
drop function if exists public.get_all_team_members();
create or replace function public.get_all_team_members()
returns table (user_id uuid, first_name text, last_name text, team text, last_active_at timestamptz)
language sql
stable
security definer
set search_path = public
as $$
  select id, first_name, last_name, team, last_active_at from profiles where team is not null order by id;
$$;

grant execute on function public.get_all_team_members() to authenticated;

-- Story comments - a real thread, not just likes. Same select-open,
-- insert-own, delete-own-or-admin shape as story_posts' own "Take Down"
-- pattern, since a comment is exactly as public as the story it's on
-- (get_active_stories() has no team/upline restriction at all).
create table if not exists story_comments (
  id uuid primary key default gen_random_uuid(),
  story_id uuid not null references story_posts(id) on delete cascade,
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  body text not null,
  created_at timestamptz not null default now()
);

alter table story_comments enable row level security;

drop policy if exists "story_comments_select_all" on story_comments;
create policy "story_comments_select_all" on story_comments for select using (true);

drop policy if exists "story_comments_insert_own" on story_comments;
create policy "story_comments_insert_own" on story_comments for insert with check (user_id = auth.uid());

drop policy if exists "story_comments_delete_own_or_admin" on story_comments;
create policy "story_comments_delete_own_or_admin" on story_comments for delete using (
  user_id = auth.uid() or public.is_app_admin()
);

-- Joins in the commenter's name/team, same reason get_likers already
-- does this instead of a plain PostgREST select - there's no FK
-- PostgREST can walk from story_comments to profiles (only to auth.users).
create or replace function public.get_story_comments(p_story_id uuid)
returns table (
  id uuid, user_id uuid, first_name text, last_name text, team text, body text, created_at timestamptz
)
language sql
stable
security definer
set search_path = public
as $$
  select c.id, c.user_id, p.first_name, p.last_name, p.team, c.body, c.created_at
  from story_comments c
  join profiles p on p.id = c.user_id
  where c.story_id = p_story_id
  order by c.created_at asc;
$$;

grant execute on function public.get_story_comments(uuid) to authenticated;

-- Story likes reuse the existing leaderboard_likes table (entry_key is
-- already a free-form string, nothing leaderboard-specific about its
-- schema) with entry_key = 'story:' || story_id, instead of a second
-- near-identical likes table - get_likers(p_entry_keys) already works
-- unchanged for any entry_key shape. ('story_liked'/'story_commented'
-- themselves were added to sent_notifications_kind_check back at that
-- constraint's one sole definition, not here - see the note there.)

-- 19. STORIES: PULSE AVATAR ROW -------------------------------------------
-- Pulse dropped from its own tab to an always-visible avatar row at the
-- top of Stories - needs the actual photo to show a face, not just a
-- name, so get_all_team_members grows photo_url on top of its existing
-- columns. Same "shape changed, drop first" note as its last two bumps.
drop function if exists public.get_all_team_members();
create or replace function public.get_all_team_members()
returns table (
  user_id uuid, first_name text, last_name text, team text,
  last_active_at timestamptz, photo_url text
)
language sql
stable
security definer
set search_path = public
as $$
  select id, first_name, last_name, team, last_active_at, photo_url
  from profiles where team is not null order by id;
$$;

grant execute on function public.get_all_team_members() to authenticated;

-- ============================================================
-- 20. INNOVATION BOX
-- A private feedback channel to admin, not a public board - reworked
-- from an earlier "everyone sees and votes on everyone's ideas" design
-- per direct feedback: the team wants a place to mastermind and raise
-- questions or ideas straight to whoever runs it, not a shared,
-- votable list. Split into exactly two kinds (question/idea) instead of
-- the old open/planned/shipped status workflow - simpler, and status-
-- tracking implied a public roadmap that no longer exists here. Voting
-- is gone entirely along with it (nothing to vote on if you can't see
-- anyone else's posts).
-- ============================================================
-- No `create table` for innovation_ideas ever existed in this file - the
-- table was created by hand directly in Supabase's dashboard back when
-- this feature first shipped, and every change since has been an `alter
-- table` against that already-existing table, so this was never caught.
-- Added here (reconstructed from the columns every alter/policy/function
-- below actually references) so a genuinely fresh database has somewhere
-- for those to land - found and fixed while duplicating this app for the
-- McGrath team, whose Supabase project never had the by-hand table.
create table if not exists innovation_ideas (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  body text not null,
  kind text not null default 'idea',
  created_at timestamptz not null default now()
);

alter table innovation_ideas drop constraint if exists innovation_ideas_status_check;
alter table innovation_ideas drop column if exists status;
alter table innovation_ideas add column if not exists kind text;
update innovation_ideas set kind = 'idea' where kind is null;
alter table innovation_ideas alter column kind set not null;
alter table innovation_ideas drop constraint if exists innovation_ideas_kind_check;
alter table innovation_ideas add constraint innovation_ideas_kind_check check (kind in ('question', 'idea'));

drop table if exists innovation_idea_votes;
drop function if exists public.toggle_innovation_vote(uuid);

alter table innovation_ideas enable row level security;

-- Only the poster and an admin can ever see a given row - the whole
-- point of the rework. is_app_admin() (defined at the top of this file)
-- covers all three team-lead emails, not just one hardcoded address.
drop policy if exists "innovation_ideas_select_all" on innovation_ideas;
drop policy if exists "innovation_ideas_select_own_or_admin" on innovation_ideas;
create policy "innovation_ideas_select_own_or_admin" on innovation_ideas
  for select using (user_id = auth.uid() or public.is_app_admin());

drop policy if exists "innovation_ideas_insert_own" on innovation_ideas;
create policy "innovation_ideas_insert_own" on innovation_ideas
  for insert with check (user_id = auth.uid());

drop policy if exists "innovation_ideas_update_admin" on innovation_ideas;

drop policy if exists "innovation_ideas_delete_own_or_admin" on innovation_ideas;
create policy "innovation_ideas_delete_own_or_admin" on innovation_ideas
  for delete using (user_id = auth.uid() or public.is_app_admin());

-- Every idea/question the caller is allowed to see (their own, or
-- everyone's if they're an admin), with the poster's name attached -
-- SECURITY DEFINER purely to resolve first_name/last_name/team across
-- the auth.users -> profiles boundary in one round trip, not to widen
-- who can see what (the where clause here mirrors the table's own RLS
-- above exactly). The old version returned a different column shape
-- (status/vote_count/voted_by_me instead of kind) - CREATE OR REPLACE
-- can't change a RETURNS TABLE shape, so the old one has to actually be
-- dropped first.
drop function if exists public.get_innovation_ideas();
create or replace function public.get_innovation_ideas()
returns table (
  id uuid,
  kind text,
  body text,
  user_id uuid,
  first_name text,
  last_name text,
  team text,
  created_at timestamptz
)
language sql
stable
security definer
set search_path = public
as $$
  select i.id, i.kind, i.body, i.user_id, pr.first_name, pr.last_name, pr.team, i.created_at
  from innovation_ideas i
  join profiles pr on pr.id = i.user_id
  where i.user_id = auth.uid() or public.is_app_admin()
  order by i.created_at desc;
$$;

grant execute on function public.get_innovation_ideas() to authenticated;

-- ============================================================
-- 21. WEEKLY REFLECTION (private, never shared)
-- Unlike the Daily Update (a real message sent to your upline through
-- the LTD Messaging App - see the Onboarding guide card), this is
-- explicitly private: nobody else, not even upline or admin, can read
-- it. RLS enforces `user_id = auth.uid()` on every operation, with no
-- security-definer carve-out anywhere else in this file reading it back
-- for someone else (the household-shared tables all get their household
-- read explicitly documented elsewhere - this one deliberately has none).
-- One row per person per week (unique on user_id/week_start), auto-saved
-- on blur the same way the Goals page's Dream textareas already work.
-- ============================================================
create table if not exists reflections (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  week_start date not null,
  body text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (user_id, week_start)
);

alter table reflections enable row level security;

drop policy if exists "reflections_select_own" on reflections;
create policy "reflections_select_own" on reflections
  for select using (user_id = auth.uid());

drop policy if exists "reflections_insert_own" on reflections;
create policy "reflections_insert_own" on reflections
  for insert with check (user_id = auth.uid());

drop policy if exists "reflections_update_own" on reflections;
create policy "reflections_update_own" on reflections
  for update using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists "reflections_delete_own" on reflections;
create policy "reflections_delete_own" on reflections
  for delete using (user_id = auth.uid());

-- ============================================================
-- 22. WELCOME VIDEO
-- A single, permanent welcome video (from the team's founders) that
-- every new team member sees exactly once, the first time they open the
-- real app after finishing signup - before Onboarding Session 1, not
-- gated behind it. The video itself is an unlisted YouTube upload
-- embedded via the IFrame Player API (WelcomeVideoOverlay.tsx), not
-- Supabase Storage - an 11-minute video is well over the 50MB Storage
-- upload cap on the free tier, and YouTube already hosts/streams it for
-- free with no size limit. No table needed here beyond the one column
-- below: there's only ever one video, swapped by changing a single id
-- constant in the component, not something an admin manages in-app.
-- ============================================================
alter table profiles add column if not exists welcome_video_watched_at timestamptz;

-- One-time backfill: without this, every existing team member's column
-- is null exactly the same as a genuinely brand-new signup's, and the
-- whole team would see the welcome overlay once this ships - it's meant
-- for people launching from here forward, not a retroactive replay for
-- everyone already on the team. Filtered by created_at against this
-- feature's ship date rather than "where welcome_video_watched_at is
-- null" - the column is null for a real new signup too until they
-- actually watch it, and this file is safe to re-run any time, so a
-- plain IS NULL filter would wrongly mark every not-yet-watched new
-- signup as watched on the next re-run.
update profiles set welcome_video_watched_at = created_at
where welcome_video_watched_at is null and created_at < '2026-08-15'::date;

-- Tracks a "skip for now" tap separately from actually finishing the
-- video (welcome_video_watched_at) - purely a "last skipped" timestamp,
-- not something that changes when the overlay shows. The overlay is
-- meant to keep auto-playing on every app open (AuthGate.tsx's
-- needsWelcomeVideo checks only welcome_video_watched_at) until someone
-- actually finishes it, same as Onboarding Session 1 staying locked the
-- whole time - see the Session 1 unlock check in
-- app/onboarding/page.tsx and app/onboarding/[session]/page.tsx. No
-- backfill needed: every account grandfathered into
-- welcome_video_watched_at above already has needsWelcomeVideo = false
-- regardless of this column, and a real new signup correctly starts
-- with both columns null.
alter table profiles add column if not exists welcome_video_skipped_at timestamptz;

-- One-time re-send: the team now wants literally everyone - including
-- people who were grandfathered out of it above - to see the welcome
-- video the next time they open the app, not just people signing up
-- from here forward. Only clears rows whose welcome_video_watched_at
-- still exactly equals their created_at, which is the one-time
-- backfill's own signature (it's the only code path that ever sets them
-- equal) - so this is safe to leave in and re-run forever: a real watch
-- always sets welcome_video_watched_at to the moment they finished it,
-- which won't coincidentally match created_at, so once someone actually
-- (re)watches it after this ships, a later re-run of this file leaves
-- them alone instead of clearing them again. welcome_video_skipped_at
-- doesn't need clearing alongside it - every row this matches came from
-- the backfill, which never went through the real overlay, so it can't
-- have a skip on file. Session 1 briefly re-locks for anyone this
-- clears (see the Session 1 unlock check in app/onboarding/page.tsx and
-- app/onboarding/[session]/page.tsx) until they watch it again - nothing
-- else in the app is affected.
update profiles set welcome_video_watched_at = null
where welcome_video_watched_at = created_at and created_at < '2026-08-15'::date;

-- ============================================================
-- 23. MY BUDGET (Budget Session worksheet, in-app)
-- Replaces the Google Sheet used in the Budget Session (Onboarding
-- Session 1) with an in-app version an upline can see get filled out,
-- rather than something that only ever lived in a Dropbox link.
-- Household-shared like pipeline/candidates/contacts - a linked couple
-- runs one household budget, not two separate ones, so user_id here is
-- the household owner's id (profile.household_id ?? their own id,
-- resolved client-side the same way app/team/page.tsx already does for
-- the other household-shared tables), and either spouse reads/writes
-- the same row. This was originally one row per person with owner-only
-- access ("financial disclosure is personal even between linked
-- spouses") - the team changed that; see the migration below for how
-- any already-separate per-spouse rows get folded into one. Amounts
-- live in a handful of jsonb maps keyed by the line-item slugs in
-- BUDGET_*_ITEMS (lib/constants.ts) rather than one column per line
-- item - the sheet has ~55 line items across 6 sections, and a flexible
-- jsonb map means a future content change (renaming a line item's
-- label, adding one) doesn't need a migration. fixed_expenses entries
-- are {amount, due} (due mirrors the sheet's "Date Bill Due 1st-15th |
-- 15th-30th" column); debts entries are {payment, interest_rate,
-- total_owed}; every other section is a flat {slug: amount} map. See
-- lib/budget.ts's computeBudgetTotals for how these six maps turn into
-- the sheet's own Cash Flow summary.
-- ============================================================
create table if not exists budget_worksheets (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null unique default auth.uid() references auth.users(id) on delete cascade,
  income jsonb not null default '{}'::jsonb,
  fixed_expenses jsonb not null default '{}'::jsonb,
  variable_expenses jsonb not null default '{}'::jsonb,
  debts jsonb not null default '{}'::jsonb,
  business_investments jsonb not null default '{}'::jsonb,
  savings jsonb not null default '{}'::jsonb,
  -- Set once someone taps "Mark Budget Complete" - stays null the whole
  -- time they're still filling it in. Drives the checkmark on the
  -- Classroom homework link, the Team tab's Budget card for an upline,
  -- and the one-time budget_worksheet_completed push fired on the
  -- null -> not-null transition (app/budget/page.tsx). Editing again
  -- after completion updates the numbers without clearing this or
  -- re-notifying - "Mark Incomplete" is the only thing that resets it,
  -- same reversible-flag shape as candidates.launched/filtered_out.
  completed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists budget_worksheets_user_id_idx on budget_worksheets(user_id);

alter table budget_worksheets enable row level security;

-- Same "own household row, any-level upline, or admin" shape as
-- candidate_specific_resources above, checked via a plain household_id
-- column read rather than get_household_partner_id() - that RPC exists
-- to resolve the link from either direction when there's no "owner" row
-- to check against (My Profile's own display), but here the row is
-- always attributed to whichever side is the actual owner, so only the
-- deferring side ever needs the extra clause (the owner already matches
-- on user_id = auth.uid()) - same reasoning candidate_specific_
-- resources' policies use.
drop policy if exists "budget_worksheets_select_own_or_upline_or_admin" on budget_worksheets;
drop policy if exists "budget_worksheets_select_own_or_spouse_or_upline_or_admin" on budget_worksheets;
drop policy if exists "budget_worksheets_select_own_or_household_or_upline_or_admin" on budget_worksheets;
create policy "budget_worksheets_select_own_or_household_or_upline_or_admin" on budget_worksheets for select using (
  user_id = auth.uid()
  or user_id = (select household_id from profiles where id = auth.uid())
  or public.is_upline_of(auth.uid(), user_id)
  or public.is_app_admin()
);

drop policy if exists "budget_worksheets_insert_own" on budget_worksheets;
drop policy if exists "budget_worksheets_insert_own_or_spouse" on budget_worksheets;
drop policy if exists "budget_worksheets_insert_own_or_household" on budget_worksheets;
create policy "budget_worksheets_insert_own_or_household" on budget_worksheets for insert with check (
  user_id = auth.uid() or user_id = (select household_id from profiles where id = auth.uid())
);

drop policy if exists "budget_worksheets_update_own" on budget_worksheets;
drop policy if exists "budget_worksheets_update_own_or_spouse" on budget_worksheets;
drop policy if exists "budget_worksheets_update_own_or_household" on budget_worksheets;
create policy "budget_worksheets_update_own_or_household" on budget_worksheets for update using (
  user_id = auth.uid() or user_id = (select household_id from profiles where id = auth.uid())
) with check (
  user_id = auth.uid() or user_id = (select household_id from profiles where id = auth.uid())
);

-- One-time consolidation: fold any budget that was already saved under
-- a deferring spouse's own id (from before this became household-
-- shared) into the actual household owner's row, same owner the RLS
-- policies above now check against. Two passes, both naturally
-- idempotent - once a deferring side has no row of its own left,
-- neither WHERE clause matches it again on a re-run:
--  1. Owner has no row yet: promote the deferring side's row to the
--     owner's id - it becomes the shared row outright, no data lost.
--  2. Owner already has their own row: the deferring side's row is a
--     genuine duplicate (both partners independently started one) -
--     the owner's row stays canonical and the duplicate is dropped.
--     Whichever numbers were in the now-dropped row are gone; this is
--     a one-time reconciliation the household is expected to redo
--     together going forward, not an attempt to merge two different
--     sets of numbers automatically.
update budget_worksheets bw
set user_id = p.household_id
from profiles p
where bw.user_id = p.id
  and p.household_id is not null
  and not exists (select 1 from budget_worksheets bw2 where bw2.user_id = p.household_id);

delete from budget_worksheets bw
using profiles p
where bw.user_id = p.id
  and p.household_id is not null
  and exists (select 1 from budget_worksheets bw2 where bw2.user_id = p.household_id);

-- ============================================================
-- 24. LIGHT / DARK MODE
-- An independent axis from profiles.theme_color (accent color) -
-- picking a theme_color like "sapphire" or a custom hex still works the
-- same in either mode. Applied by AuthGate setting data-mode="light" on
-- <html> (see lib/applyTheme.ts's applyColorMode) which flips
-- --color-navy*, the Tailwind slate-200..600 tokens, and --color-white
-- via the ":root[data-mode=\"light\"]" block in app/globals.css - the
-- same "override the token, not every call site" trick data-theme
-- already uses for accent colors.
-- ============================================================
alter table profiles add column if not exists color_mode text not null default 'dark';
alter table profiles drop constraint if exists profiles_color_mode_check;
alter table profiles add constraint profiles_color_mode_check check (color_mode in ('dark', 'light'));

-- ============================================================
-- 25. HOME ACTIVITY REMINDERS (Volume / Goals / Core Run / Stories)
-- One card on Home points at whichever one of these four is currently
-- behind - which one to show (never more than one at once, see
-- components/ActivityReminderCard.tsx) is decided client-side, but
-- which ones currently qualify is decided here so the "is this person
-- behind" logic lives in one place instead of being re-derived in the
-- client from four separate table shapes.
--
-- p_as_of_day defaults to current_date (Postgres session timezone, UTC
-- on Supabase) for the same reason get_current_streak/get_core_run_status
-- take it explicitly above - the client passes the browser's local
-- getToday() so someone west of UTC doesn't get judged against the
-- wrong calendar day for a few hours every evening.
--
-- Goals intentionally checks "ever set one, at all" rather than "this
-- period" - same one-time-only framing send-daily-nudges' goals_reminder
-- already uses (once set, this stops forever), not a recurring nag.
-- Core Run's qualifying-day shape matches get_current_streak's exactly
-- (full day or an off day), and Stories/Volume are straightforward
-- current-week/current-month windows off p_as_of_day.
-- ============================================================
create or replace function public.get_activity_reminder_flags(p_as_of_day date default current_date)
returns table (
  needs_volume boolean,
  needs_goals boolean,
  needs_core_run boolean,
  needs_stories boolean
)
language sql
stable
security definer
set search_path = public
as $$
  select
    not exists (
      select 1 from monthly_pv
      where user_id = auth.uid()
        and period_start = date_trunc('month', p_as_of_day)::date
        and pv > 0
    ),
    not exists (
      select 1 from goals where user_id = auth.uid()
    ),
    not exists (
      select 1 from streak_days
      where user_id = auth.uid()
        and day between p_as_of_day - 3 and p_as_of_day
        and (read and listen and daily_update and story_share or off_day)
    ),
    not exists (
      select 1 from story_posts
      where user_id = auth.uid()
        and created_at >= date_trunc('week', p_as_of_day)
    );
$$;

grant execute on function public.get_activity_reminder_flags(date) to authenticated;

-- ============================================================
-- 26. PRE-LAUNCH QUESTIONNAIRE (in-app, step 7)
-- The team's real 9-question document (see QUESTIONNAIRE_QUESTIONS in
-- lib/constants.ts), answered directly in /prospect instead of over a
-- call or a paper copy - nine fixed columns rather than a normalized
-- one-row-per-answer table, same "typed columns for a fixed, small set
-- of fields" convention as IS1/IS2's own columns above. Always visible/
-- editable while at step 7 (no one-way "watched" lock like the FU1
-- video - a candidate should be able to revise an answer), and the IBO
-- reads them straight off the same candidates row via the existing
-- owner/household/admin RLS - no new policy needed there.
-- ============================================================
alter table candidates add column if not exists questionnaire_response_1 text not null default '';
alter table candidates add column if not exists questionnaire_response_2 text not null default '';
alter table candidates add column if not exists questionnaire_response_3 text not null default '';
alter table candidates add column if not exists questionnaire_response_4 text not null default '';
alter table candidates add column if not exists questionnaire_response_5 text not null default '';
alter table candidates add column if not exists questionnaire_response_6 text not null default '';
alter table candidates add column if not exists questionnaire_response_7 text not null default '';
alter table candidates add column if not exists questionnaire_response_8 text not null default '';
alter table candidates add column if not exists questionnaire_response_9 text not null default '';

-- Per-candidate opt-out - the IBO's call, same idea as the FU1 video's
-- own on/off switch, for a candidate they'd rather handle this some
-- other way.
alter table candidates add column if not exists questionnaire_enabled boolean not null default true;

-- get_candidate_by_access_code now also returns questionnaire_enabled
-- (whether to show the card at all) - the 9 answers themselves are
-- fetched/saved through the two functions below instead of bloating
-- this one further, since they're only ever relevant right at step 7.
drop function if exists public.get_candidate_by_access_code(text);
create or replace function public.get_candidate_by_access_code(p_code text)
returns table (
  candidate_id uuid,
  candidate_name text,
  current_step int,
  launched boolean,
  inviter_first_name text,
  inviter_last_name text,
  is1_session_mode text,
  is1_webinar_slot text,
  is1_watched boolean,
  is2_session_mode text,
  is2_webinar_slot text,
  is2_watched boolean,
  fu1_video_watched boolean,
  fu1_video_active boolean,
  questionnaire_enabled boolean
)
language sql
stable
security definer
set search_path = public
as $$
  select c.id, c.name, c.current_step, c.launched, p.first_name, p.last_name,
    c.is1_session_mode, c.is1_webinar_slot, c.is1_watched,
    c.is2_session_mode, c.is2_webinar_slot, c.is2_watched,
    c.fu1_video_watched,
    (
      c.current_step >= c.fu1_video_reveal_step
      and c.fu1_video_enabled
      and not c.fu1_video_watched
      and coalesce((select s.fu1_video_enabled from app_settings s limit 1), true)
    ),
    c.questionnaire_enabled
  from candidates c
  join profiles p on p.id = c.creator_id
  where upper(c.access_code) = upper(p_code) and c.filtered_out = false;
$$;

grant execute on function public.get_candidate_by_access_code(text) to anon, authenticated;

create or replace function public.get_candidate_questionnaire_responses(p_code text)
returns table (
  response_1 text, response_2 text, response_3 text, response_4 text, response_5 text,
  response_6 text, response_7 text, response_8 text, response_9 text
)
language sql
stable
security definer
set search_path = public
as $$
  select
    questionnaire_response_1, questionnaire_response_2, questionnaire_response_3,
    questionnaire_response_4, questionnaire_response_5, questionnaire_response_6,
    questionnaire_response_7, questionnaire_response_8, questionnaire_response_9
  from candidates
  where upper(access_code) = upper(p_code) and filtered_out = false;
$$;

grant execute on function public.get_candidate_questionnaire_responses(text) to anon, authenticated;

-- Candidate self-service, same access-code-only trust model as
-- mark_candidate_virtual_watched - saves one answer at a time (on blur,
-- from the client) rather than the whole set, so switching fields never
-- risks clobbering one answer while saving another.
create or replace function public.save_candidate_questionnaire_response(
  p_code text, p_index int, p_answer text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_index = 1 then
    update candidates set questionnaire_response_1 = p_answer where upper(access_code) = upper(p_code) and filtered_out = false;
  elsif p_index = 2 then
    update candidates set questionnaire_response_2 = p_answer where upper(access_code) = upper(p_code) and filtered_out = false;
  elsif p_index = 3 then
    update candidates set questionnaire_response_3 = p_answer where upper(access_code) = upper(p_code) and filtered_out = false;
  elsif p_index = 4 then
    update candidates set questionnaire_response_4 = p_answer where upper(access_code) = upper(p_code) and filtered_out = false;
  elsif p_index = 5 then
    update candidates set questionnaire_response_5 = p_answer where upper(access_code) = upper(p_code) and filtered_out = false;
  elsif p_index = 6 then
    update candidates set questionnaire_response_6 = p_answer where upper(access_code) = upper(p_code) and filtered_out = false;
  elsif p_index = 7 then
    update candidates set questionnaire_response_7 = p_answer where upper(access_code) = upper(p_code) and filtered_out = false;
  elsif p_index = 8 then
    update candidates set questionnaire_response_8 = p_answer where upper(access_code) = upper(p_code) and filtered_out = false;
  elsif p_index = 9 then
    update candidates set questionnaire_response_9 = p_answer where upper(access_code) = upper(p_code) and filtered_out = false;
  else
    raise exception 'invalid question index';
  end if;
end;
$$;

grant execute on function public.save_candidate_questionnaire_response(text, int, text) to anon, authenticated;

-- ============================================================
-- 27. TEAM STORY / TESTIMONIALS
-- ============================================================
-- A shareable page about the *team*, not Amway as a company - the
-- differentiator IBOs actually lean on early in the process. One
-- testimonial per IBO (a quote, an optional photo, an optional video
-- link), self-submitted and admin-approved before it ever shows up on
-- the public page. Same self-serve-but-gated shape as everything else
-- here: RLS lets an author see/edit only their own row, and any edit
-- they make resets approved back to false (the with check below) - only
-- an admin can flip it to true. Deliberately not wired into the
-- pipeline/candidate-resource machinery at all: it's a standalone public
-- page (see get_public_team_testimonials + /our-team) an IBO can send to
-- anyone, in or out of the pipeline, optional the same way every other
-- resource is - add it to the Optional Resources library from the
-- Resources tab if you also want it offered through Candidate Resources,
-- nothing here requires that.
create table if not exists team_testimonials (
  id uuid primary key default gen_random_uuid(),
  author_id uuid not null references profiles(id) on delete cascade,
  quote text not null,
  photo_url text,
  video_url text,
  approved boolean not null default false,
  created_at timestamptz not null default now(),
  unique (author_id)
);

-- Optional fields alongside the quote, same "just a couple more text
-- columns on the same row" shape as everything else here.
alter table team_testimonials add column if not exists background text;
alter table team_testimonials add column if not exists location text;

-- Admin-controlled display order on the public page - null (the
-- default, every existing row before this) falls back to newest-first
-- via the "nulls last" + created_at tiebreak below, so nothing needs
-- backfilling. The moment an admin reorders anything on /team-story, the
-- client writes explicit sequential 0..n-1 values across every live
-- testimonial at once (see reorderLive in app/team-story/page.tsx), so
-- there's never a mix of some rows ordered and some not.
alter table team_testimonials add column if not exists display_order int;

alter table team_testimonials enable row level security;

drop policy if exists "team_testimonials_select_own_or_admin" on team_testimonials;
create policy "team_testimonials_select_own_or_admin" on team_testimonials
for select using (author_id = auth.uid() or public.is_app_admin());

drop policy if exists "team_testimonials_insert_own" on team_testimonials;
create policy "team_testimonials_insert_own" on team_testimonials
for insert with check (author_id = auth.uid() and approved = false);

-- Lets an admin fill in (and directly publish) a story on someone
-- else's behalf - collected informally and typed in, same as the
-- "Admin enters them" idea considered and not used for the normal
-- self-serve flow, now added just for admins on top of it.
drop policy if exists "team_testimonials_insert_admin" on team_testimonials;
create policy "team_testimonials_insert_admin" on team_testimonials
for insert with check (public.is_app_admin());

drop policy if exists "team_testimonials_update_own" on team_testimonials;
create policy "team_testimonials_update_own" on team_testimonials
for update using (author_id = auth.uid()) with check (author_id = auth.uid() and approved = false);

drop policy if exists "team_testimonials_update_admin" on team_testimonials;
create policy "team_testimonials_update_admin" on team_testimonials
for update using (public.is_app_admin()) with check (public.is_app_admin());

drop policy if exists "team_testimonials_delete_own" on team_testimonials;
create policy "team_testimonials_delete_own" on team_testimonials
for delete using (author_id = auth.uid());

drop policy if exists "team_testimonials_delete_admin" on team_testimonials;
create policy "team_testimonials_delete_admin" on team_testimonials
for delete using (public.is_app_admin());

-- Public, anon-callable (the whole point is a link anyone can open with
-- no code and no login) - only approved rows, joined to the author's
-- name/photo so a submission without its own photo_url falls back to
-- their normal profile photo instead of showing nothing. First name
-- only, no last name. household_id can be set on either half of a
-- linked-spouse couple (see the "deferring side" comment further up
-- this file), so the partner lookup checks both directions - same
-- pattern get_individual_leaders() uses - and renders as "Alex & Laura"
-- when a partner is found.
drop function if exists public.get_public_team_testimonials();
create or replace function public.get_public_team_testimonials()
returns table (
  id uuid,
  author_name text,
  photo_url text,
  quote text,
  video_url text,
  background text,
  location text
)
language sql
stable
security definer
set search_path = public
as $$
  select t.id,
    case
      when partner.id is not null then p.first_name || ' & ' || partner.first_name
      else p.first_name
    end,
    coalesce(t.photo_url, p.photo_url),
    t.quote,
    t.video_url,
    t.background,
    t.location
  from team_testimonials t
  join profiles p on p.id = t.author_id
  left join profiles partner on partner.id = p.household_id or partner.household_id = p.id
  where t.approved = true
  order by t.display_order asc nulls last, t.created_at desc;
$$;

grant execute on function public.get_public_team_testimonials() to anon, authenticated;

-- Admin-only counterpart for the "Needs Your Approval" queue on
-- /team-story - same author-name resolution (first name only, both
-- halves of a linked-spouse couple) as get_public_team_testimonials
-- above, just over the not-yet-approved rows instead. Gated by
-- is_app_admin() in the where clause rather than a separate RLS policy -
-- a non-admin calling this just gets an empty result, no error.
drop function if exists public.get_pending_team_testimonials();
create or replace function public.get_pending_team_testimonials()
returns table (
  id uuid,
  author_id uuid,
  author_name text,
  photo_url text,
  quote text,
  video_url text,
  background text,
  location text
)
language sql
stable
security definer
set search_path = public
as $$
  select t.id, t.author_id,
    case
      when partner.id is not null then p.first_name || ' & ' || partner.first_name
      else p.first_name
    end,
    t.photo_url,
    t.quote,
    t.video_url,
    t.background,
    t.location
  from team_testimonials t
  join profiles p on p.id = t.author_id
  left join profiles partner on partner.id = p.household_id or partner.household_id = p.id
  where t.approved = false and public.is_app_admin();
$$;

grant execute on function public.get_pending_team_testimonials() to authenticated;

-- ============================================================
-- 28. CLAIM CANDIDATE HISTORY
-- ============================================================
-- A launched candidate's pre-launch stuff (the extra resources their
-- IBO sent them one-off, their Pre-Launch Questionnaire answers, which
-- resources they'd already checked off, IS1/IS2/FU1-video watched
-- state) all lives keyed by candidate_id, with no link at all to the
-- profiles row they get once they actually sign up and launch - those
-- are two entirely separate flows (the anon/access-code /prospect view
-- vs. a real authenticated account). This lets a brand-new IBO type
-- their old access code into Classroom once to link the two, after
-- which the Classroom page reads their history straight through the
-- exact same anon-callable /prospect RPCs
-- (get_candidate_by_access_code, get_candidate_questionnaire_responses,
-- get_candidate_specific_resources, get_candidate_resource_completions)
-- using the claimed code - no new read RPCs needed for the data itself,
-- just this link.
alter table candidates add column if not exists claimed_by_user_id uuid references profiles(id) on delete set null;

-- One-way lock, same shape as the IS1/IS2/FU1 "watched" locks: a code
-- can only ever be claimed once, and an account can only ever claim
-- once - not a real uniqueness constraint (partial-null-friendly) but
-- application-level, same reasoning as the FU1 reveal-step check
-- constraint elsewhere in this file.
create or replace function public.claim_candidate_history(p_code text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_candidate_id uuid;
begin
  if exists (select 1 from candidates where claimed_by_user_id = auth.uid()) then
    raise exception 'You''ve already claimed a candidate history.';
  end if;
  select id into v_candidate_id from candidates where upper(access_code) = upper(p_code);
  if v_candidate_id is null then
    raise exception 'That code doesn''t match anyone.';
  end if;
  update candidates set claimed_by_user_id = auth.uid()
  where id = v_candidate_id and claimed_by_user_id is null;
  if not found then
    raise exception 'That code has already been claimed.';
  end if;
end;
$$;

grant execute on function public.claim_candidate_history(text) to authenticated;

-- Lets the Classroom page find its own claimed code (if any) on load,
-- then feed it straight into the existing /prospect RPCs above.
create or replace function public.get_my_claimed_candidate_code()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select access_code from candidates where claimed_by_user_id = auth.uid() limit 1;
$$;

grant execute on function public.get_my_claimed_candidate_code() to authenticated;

-- ============================================================
-- 29. CANDIDATE SELF-SERVICE TIME ZONE
-- ============================================================
-- The IBO could already set a candidate's time zone by hand on the
-- Candidate Roadmap (candidates.timezone, added earlier - "Same as me"
-- means null, falling back to the IBO's own zone), but that means
-- guessing or asking separately. This lets the candidate set it
-- themselves the first time they open /prospect, same access-code-only
-- trust model as every other anon /prospect RPC - it's the same column
-- either side can set, so whichever one actually knows the answer can
-- fill it in.
--
-- get_candidate_by_access_code now also returns timezone, so /prospect
-- knows whether to show the one-time picker at all (null = never set,
-- show it; anything else = already answered, stay hidden for good).
drop function if exists public.get_candidate_by_access_code(text);
create or replace function public.get_candidate_by_access_code(p_code text)
returns table (
  candidate_id uuid,
  candidate_name text,
  current_step int,
  launched boolean,
  inviter_first_name text,
  inviter_last_name text,
  is1_session_mode text,
  is1_webinar_slot text,
  is1_watched boolean,
  is2_session_mode text,
  is2_webinar_slot text,
  is2_watched boolean,
  fu1_video_watched boolean,
  fu1_video_active boolean,
  questionnaire_enabled boolean,
  timezone text
)
language sql
stable
security definer
set search_path = public
as $$
  select c.id, c.name, c.current_step, c.launched, p.first_name, p.last_name,
    c.is1_session_mode, c.is1_webinar_slot, c.is1_watched,
    c.is2_session_mode, c.is2_webinar_slot, c.is2_watched,
    c.fu1_video_watched,
    (
      c.current_step >= c.fu1_video_reveal_step
      and c.fu1_video_enabled
      and not c.fu1_video_watched
      and coalesce((select s.fu1_video_enabled from app_settings s limit 1), true)
    ),
    c.questionnaire_enabled,
    c.timezone
  from candidates c
  join profiles p on p.id = c.creator_id
  where upper(c.access_code) = upper(p_code) and c.filtered_out = false;
$$;

grant execute on function public.get_candidate_by_access_code(text) to anon, authenticated;

create or replace function public.set_candidate_timezone(p_code text, p_timezone text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_timezone not in (
    'America/New_York', 'America/Chicago', 'America/Denver', 'America/Phoenix',
    'America/Los_Angeles', 'America/Anchorage', 'Pacific/Honolulu'
  ) then
    raise exception 'Invalid time zone: %', p_timezone;
  end if;

  update candidates set timezone = p_timezone
  where upper(access_code) = upper(p_code) and filtered_out = false;
end;
$$;

grant execute on function public.set_candidate_timezone(text, text) to anon, authenticated;

-- ============================================================
-- 30. SUCCESS STORIES (Classroom)
-- ============================================================
-- A separate tab on Classroom, apart from the 5 onboarding sessions -
-- short videos of real people on the team sharing how their business
-- has grown. Company-wide content (same "one shared list, admin
-- manages it" shape as optional_resources), not tied to any one
-- session or user. Gated client-side (app/onboarding/page.tsx) on
-- having all 5 sessions unlocked - deliberately not RLS-enforced past
-- plain authentication, same as optional_resources, since nothing here
-- is sensitive.
create table if not exists success_story_videos (
  id uuid primary key default gen_random_uuid(),
  author_name text not null,
  youtube_url text not null,
  display_order int,
  created_at timestamptz not null default now()
);

-- Additive: optional supporting screenshots shown below the video itself
-- (e.g. a PV-growth progression) - most videos have none, hence the
-- empty-array default rather than a required field. image_caption is a
-- short label shown above that set of screenshots (e.g. "400 to 7,500 PV
-- in 10 months") - null when there's nothing worth captioning.
alter table success_story_videos add column if not exists image_urls text[] not null default '{}'::text[];
alter table success_story_videos add column if not exists image_caption text;

alter table success_story_videos enable row level security;

drop policy if exists "success_story_videos_read_all" on success_story_videos;
create policy "success_story_videos_read_all" on success_story_videos for select using (true);

drop policy if exists "success_story_videos_insert_admin" on success_story_videos;
create policy "success_story_videos_insert_admin" on success_story_videos
for insert with check (public.is_app_admin());

drop policy if exists "success_story_videos_update_admin" on success_story_videos;
create policy "success_story_videos_update_admin" on success_story_videos
for update using (public.is_app_admin()) with check (public.is_app_admin());

drop policy if exists "success_story_videos_delete_admin" on success_story_videos;
create policy "success_story_videos_delete_admin" on success_story_videos
for delete using (public.is_app_admin());

-- Seed the first one - safe to re-run, only inserts if it's not already there.
insert into success_story_videos (author_name, youtube_url, display_order)
select 'Dominic', 'https://youtu.be/Sii5MdsSX1g?is=FoMjV7SFszDdL0MH', 0
where not exists (select 1 from success_story_videos where author_name = 'Dominic');

-- Adam's video - includes two screenshots showing his PV progression
-- (400 to 7,500+ over about 10 months) below the video itself.
insert into success_story_videos (author_name, youtube_url, display_order, image_urls, image_caption)
select
  'Adam',
  'https://youtu.be/mMomd3LTmS0?is=PXmE2oK7k0mMmP9n',
  1,
  array['/success-stories/adam-pv-2024-05.jpg', '/success-stories/adam-pv-2025-03.jpg'],
  '400 to 7,500 PV in 10 months at 22 years old'
where not exists (select 1 from success_story_videos where author_name = 'Adam');

-- Covers the case where "Adam" was already added (e.g. through the
-- in-app Add Video form, which has no image fields) before this ran.
update success_story_videos
set
  image_urls = array['/success-stories/adam-pv-2024-05.jpg', '/success-stories/adam-pv-2025-03.jpg'],
  image_caption = '400 to 7,500 PV in 10 months at 22 years old'
where author_name = 'Adam';

-- Dominic's Potential Earnings screenshot, same "image below the video"
-- treatment as Adam's above.
update success_story_videos
set
  image_urls = array['/success-stories/dominic-potential-earnings-2024-11.jpg'],
  image_caption = '20,000 monthly PV at 24 years old'
where author_name = 'Dominic';

-- ============================================================
-- Private beta: redesigned homepage (Adam-only)
--
-- Scoped to exactly one account (adamangle@icloud.com) - deliberately
-- narrower than is_app_admin()/isPrimaryUser() above, which also cover
-- Alex and Laura. This is Adam's own personal product beta, not an
-- admin feature, so it gets its own identity check rather than reusing
-- theirs. Mirrors is_app_admin()'s exact shape: a verified-identity SQL
-- function plus a matching client-side check in lib/constants.ts
-- (isBetaUser), kept in sync the same way PRIMARY_EMAILS already is.
--
-- feature_flags is a kill switch on top of that identity check - two
-- independent gates, either one off and the beta homepage falls back to
-- the original app. It starts disabled (false) on purpose; nothing in
-- this migration turns the beta on by itself, and only Adam's own
-- account can ever read or flip this row (see the policies below).
-- ============================================================
create or replace function public.is_beta_user()
returns boolean
language sql
stable
as $$
  select lower(coalesce(auth.jwt() ->> 'email', '')) = 'adamangle@icloud.com';
$$;

create table if not exists feature_flags (
  key text primary key,
  enabled boolean not null default false,
  updated_at timestamptz not null default now()
);

insert into feature_flags (key, enabled)
select 'beta_homepage_v2', false
where not exists (select 1 from feature_flags where key = 'beta_homepage_v2');

alter table feature_flags enable row level security;

drop policy if exists "beta_user_select" on feature_flags;
create policy "beta_user_select" on feature_flags for select using (public.is_beta_user());

drop policy if exists "beta_user_update" on feature_flags;
create policy "beta_user_update" on feature_flags for update using (public.is_beta_user()) with check (public.is_beta_user());

-- ============================================================
-- My Businesses: which business "modules" a member has added to their
-- homepage, and in what order. Deliberately an ordinary per-user table
-- (not gated to is_beta_user()) even though only the beta homepage
-- writes to it today - Phase 4 plans this opening up to every member,
-- and building it as a normal user-owned table now means no migration
-- is needed later, just a new UI entry point. Removing a business here
-- only ever deletes this one preference row - it never touches
-- candidates/pipeline_periods/contacts/etc, so "remove from homepage"
-- can never lose underlying business data.
-- ============================================================
create table if not exists user_businesses (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  business_key text not null,
  display_order int not null default 0,
  is_primary boolean not null default false,
  created_at timestamptz not null default now(),
  unique (user_id, business_key)
);

alter table user_businesses enable row level security;

drop policy if exists "select_own_or_admin" on user_businesses;
create policy "select_own_or_admin" on user_businesses for select using (user_id = auth.uid() or public.is_app_admin());

drop policy if exists "insert_own" on user_businesses;
create policy "insert_own" on user_businesses for insert with check (user_id = auth.uid());

drop policy if exists "update_own" on user_businesses;
create policy "update_own" on user_businesses for update using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists "delete_own" on user_businesses;
create policy "delete_own" on user_businesses for delete using (user_id = auth.uid());

-- ============================================================
-- Personal financial dashboard: deliberately the strictest RLS in this
-- file - owner-only, no is_app_admin()/is_upline_of() override at all,
-- unlike every other per-user business table above. Per the spec this
-- was built for: never shared with uplines, team members, or other
-- mentors automatically. Keep it that way even if this table is ever
-- reused outside the beta. One row per calendar month - revenue/
-- expenses/goal are entered as whole-month totals, not tied to PV or
-- any single business, so converting PV into dollars never happens
-- here automatically.
-- ============================================================
create table if not exists user_financials (
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  month date not null,
  revenue numeric not null default 0,
  expenses numeric not null default 0,
  income_goal numeric not null default 0,
  profitable_streams int not null default 0,
  updated_at timestamptz not null default now(),
  primary key (user_id, month)
);

alter table user_financials enable row level security;

drop policy if exists "select_own" on user_financials;
create policy "select_own" on user_financials for select using (user_id = auth.uid());

drop policy if exists "insert_own" on user_financials;
create policy "insert_own" on user_financials for insert with check (user_id = auth.uid());

drop policy if exists "update_own" on user_financials;
create policy "update_own" on user_financials for update using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists "delete_own" on user_financials;
create policy "delete_own" on user_financials for delete using (user_id = auth.uid());

-- ============================================================
-- Private beta redesign (visual pass): one-time, optional data update,
-- not run automatically by this file. profiles.theme_color defaults to
-- 'amber' for literally everyone (see the column default far above), so
-- there's no way to tell "never touched it" apart from "deliberately
-- re-picked amber" - this just nudges Adam's own row from the universal
-- default to the existing 'gold' preset (lib/constants.ts THEME_COLORS)
-- as a one-time starting point. Run it once if wanted; after that, My
-- Profile's own App Color picker is the only thing that ever touches
-- this column again - nothing here keeps re-applying it.
-- ============================================================
-- update profiles set theme_color = 'gold'
-- where theme_color = 'amber'
--   and id = (select id from auth.users where lower(email) = 'adamangle@icloud.com');
