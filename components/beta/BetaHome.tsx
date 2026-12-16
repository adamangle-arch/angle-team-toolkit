"use client";

import { useEffect, useRef, useState } from "react";
import Link from "next/link";
import {
  Bell,
  Flame,
  BookOpen,
  Headphones,
  Activity,
  Send,
  Check,
  CalendarDays,
  Bot,
  Wallet,
  Eye,
  EyeOff,
  Trophy,
  UserPlus,
  Sparkles,
  Megaphone,
  ChevronRight,
  PenLine,
  Compass,
  Play,
  CalendarPlus,
} from "lucide-react";
import { useAuth } from "@/components/AuthGate";
import { supabase } from "@/lib/supabaseClient";
import { getToday } from "@/lib/dates";
import { ONBOARDING_SESSIONS } from "@/lib/constants";
import BusinessGrid from "@/components/beta/BusinessGrid";
import AccountMenu from "@/components/beta/AccountMenu";
import CompassMark from "@/components/beta/CompassMark";
import BetaWelcomeOverlay from "@/components/beta/BetaWelcomeOverlay";

type StreakToday = {
  read: boolean;
  listen: boolean;
  story_share: boolean;
  daily_update: boolean;
};

type UpcomingEvent = { id: string; title: string; event_at: string; event_type: string; duration_minutes: number };

type Financials = {
  revenue: number;
  expenses: number;
  income_goal: number;
  profitable_streams: number;
};

type Spotlight = {
  recentBadges: { user_id: string; badge_key: string; name: string }[];
  newMembers: { id: string; name: string }[];
  challenges: { id: string; title: string; starts_on: string; ends_on: string }[];
  storyCountThisWeek: number;
};

type OldestCandidate = { id: string; name: string; connected_date: string };

type TeamStory = { user_id: string; name: string; media_url: string; media_type: "photo" | "video" };

type NextMove = { title: string; detail: string; href: string; isCoreRun: boolean };

// Deterministic, no AI call - "Your Next Move" picks the single most
// time-sensitive or valuable real thing to do, in a fixed priority
// order, from data this page already has. A soon-to-start meeting beats
// an unfinished Core Run item beats a stalled candidate beats continuing
// training, because each of those is progressively less time-boxed.
function computeNextMove({
  events,
  today,
  oldestCandidate,
  onboardingComplete,
  unlockedThrough,
}: {
  events: UpcomingEvent[];
  today: StreakToday;
  oldestCandidate: OldestCandidate | null;
  onboardingComplete: boolean;
  unlockedThrough: number;
}): NextMove {
  const now = Date.now();
  const soonEvent = events.find((e) => {
    const msUntil = new Date(e.event_at).getTime() - now;
    return msUntil >= 0 && msUntil <= 2 * 3600000;
  });
  if (soonEvent) {
    const minsUntil = Math.round((new Date(soonEvent.event_at).getTime() - now) / 60000);
    return {
      title: `Prepare for ${soonEvent.title}`,
      detail: minsUntil < 60 ? `Starting in ${minsUntil} min` : `Starting in ${Math.round(minsUntil / 60)}h`,
      href: "/calendar",
      isCoreRun: false,
    };
  }
  if (!today.read || !today.listen || !today.story_share || !today.daily_update) {
    const detail = !today.read
      ? "Read for 15 minutes"
      : !today.listen
        ? "Listen to an educational audio"
        : !today.story_share
          ? "Log a business-building activity"
          : "Submit your daily update";
    return { title: "Complete today's Core Run", detail, href: "/streak", isCoreRun: true };
  }
  if (oldestCandidate) {
    const daysSince = Math.floor((now - new Date(`${oldestCandidate.connected_date}T00:00:00`).getTime()) / 86400000);
    if (daysSince >= 3) {
      return { title: `Follow up with ${oldestCandidate.name}`, detail: `Connected ${daysSince} days ago`, href: "/pipeline", isCoreRun: false };
    }
  }
  if (!onboardingComplete) {
    const session = ONBOARDING_SESSIONS[Math.min(Math.max(unlockedThrough, 1), ONBOARDING_SESSIONS.length) - 1];
    return { title: "Continue your training", detail: session?.title ?? "Business Classroom", href: "/onboarding", isCoreRun: false };
  }
  return { title: "You're all caught up", detail: "Today's Core Run is already done - nice work.", href: "/streak", isCoreRun: false };
}

function greeting(): string {
  const hour = new Date().getHours();
  if (hour < 5) return "Burning the midnight oil";
  if (hour < 12) return "Good morning";
  if (hour < 17) return "Good afternoon";
  return "Good evening";
}

function monthStart(): string {
  const d = new Date();
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-01`;
}

function currency(n: number): string {
  return n.toLocaleString(undefined, { style: "currency", currency: "USD", maximumFractionDigits: 0 });
}

// Private beta only (gated by components/AuthGate.tsx's isBetaHomepage,
// checked in app/home/page.tsx before this ever renders) - the
// redesigned homepage from the multi-business platform spec. Every
// non-beta account keeps seeing the original app/home/page.tsx JSX
// completely unchanged; this file touches none of it.
export default function BetaHome() {
  const { user, ownerId, unreadNotificationCount, levelProgress, firstName, onboardingComplete, unlockedThrough } = useAuth();
  const [streak, setStreak] = useState(0);
  const [today, setToday] = useState<StreakToday>({ read: false, listen: false, story_share: false, daily_update: false });
  const [events, setEvents] = useState<UpcomingEvent[]>([]);
  const [financials, setFinancials] = useState<Financials | null>(null);
  const [showFinancials, setShowFinancials] = useState(false);
  const [spotlight, setSpotlight] = useState<Spotlight | null>(null);
  const [oldestCandidate, setOldestCandidate] = useState<OldestCandidate | null>(null);
  const [stories, setStories] = useState<TeamStory[]>([]);
  const [showWelcome, setShowWelcome] = useState(false);
  const [dataLoaded, setDataLoaded] = useState(false);
  const [justCompleted, setJustCompleted] = useState(false);

  // Reads localStorage (an external system, same shape
  // components/CallRatingPanel.tsx already disables this rule for) once
  // on mount to decide whether this device has seen the welcome screen.
  /* eslint-disable react-hooks/set-state-in-effect */
  useEffect(() => {
    try {
      if (!localStorage.getItem("atk_beta_welcome_seen_v1")) setShowWelcome(true);
    } catch {
      // Private-browsing/blocked storage - just skip the one-time welcome
      // screen rather than show it on every single visit.
    }
  }, []);
  /* eslint-enable react-hooks/set-state-in-effect */

  function dismissWelcome() {
    setShowWelcome(false);
    try {
      localStorage.setItem("atk_beta_welcome_seen_v1", "1");
    } catch {
      // Nothing to persist to - it'll just show again next visit, same
      // as any other localStorage-blocked convenience in this app.
    }
  }

  useEffect(() => {
    let cancelled = false;
    const day = getToday();
    const monthDate = monthStart();
    const weekAgo = new Date(Date.now() - 7 * 86400000).toISOString();

    async function load() {
      const [
        { data: streakCount },
        { data: streakRow },
        { data: eventRows },
        { data: financialRow },
        { data: badgeRows },
        { data: memberRows },
        { data: challengeRows },
        { count: storyCount },
        { data: candidateRow },
        { data: storyRows },
      ] = await Promise.all([
        supabase.rpc("get_current_streak", { p_user_id: user.id }),
        supabase.from("streak_days").select("read,listen,story_share,daily_update").eq("user_id", user.id).eq("day", day).maybeSingle(),
        supabase
          .from("calendar_events")
          .select("id,title,event_at,event_type,duration_minutes")
          .eq("user_id", user.id)
          .gte("event_at", new Date().toISOString())
          .order("event_at", { ascending: true })
          .limit(4),
        supabase.from("user_financials").select("revenue,expenses,income_goal,profitable_streams").eq("user_id", user.id).eq("month", monthDate).maybeSingle(),
        supabase.from("user_badges").select("user_id,badge_key").order("earned_at", { ascending: false }).limit(5),
        supabase.from("profiles").select("id,first_name,last_name").neq("id", user.id).order("created_at", { ascending: false }).limit(3),
        supabase.from("team_challenges").select("id,title,starts_on,ends_on").gte("ends_on", day).order("starts_on", { ascending: true }).limit(2),
        supabase.from("story_posts").select("id", { count: "exact", head: true }).gte("created_at", weekAgo),
        // Oldest still-active candidate (connected longest ago without
        // advancing) - "Your Next Move" below's real, non-fabricated
        // stand-in for "needs a follow-up" (no follow-up-date column
        // exists on candidates to query directly).
        supabase
          .from("candidates")
          .select("id,name,connected_date")
          .eq("user_id", ownerId)
          .eq("launched", false)
          .eq("filtered_out", false)
          .gte("current_step", 1)
          .order("connected_date", { ascending: true })
          .limit(1)
          .maybeSingle(),
        // Real team stories from the last 24h (same RPC app/stories/page.tsx
        // itself uses) - deduped to one (the most recent) per person below,
        // for a horizontal "who's active" row. Never fabricated: if nobody
        // has posted, the row below just doesn't render.
        supabase.rpc("get_active_stories"),
      ]);

      if (cancelled) return;
      setStreak(typeof streakCount === "number" ? streakCount : 0);
      if (streakRow) setToday(streakRow as StreakToday);
      setEvents((eventRows as UpcomingEvent[]) ?? []);
      setOldestCandidate((candidateRow as OldestCandidate | null) ?? null);
      setFinancials((financialRow as Financials | null) ?? { revenue: 0, expenses: 0, income_goal: 0, profitable_streams: 0 });
      setSpotlight({
        recentBadges: ((badgeRows as { user_id: string; badge_key: string }[]) ?? []).map((b) => ({
          ...b,
          name: b.badge_key.replace(/_/g, " "),
        })),
        newMembers: ((memberRows as { id: string; first_name: string | null; last_name: string | null }[]) ?? []).map((m) => ({
          id: m.id,
          name: [m.first_name, m.last_name].filter(Boolean).join(" ") || "A new member",
        })),
        challenges: (challengeRows as Spotlight["challenges"]) ?? [],
        storyCountThisWeek: storyCount ?? 0,
      });
      const seen = new Set<string>();
      const dedupedStories: TeamStory[] = [];
      for (const row of (storyRows as {
        user_id: string;
        first_name: string | null;
        last_name: string | null;
        media_url: string;
        media_type: "photo" | "video";
      }[]) ?? []) {
        if (seen.has(row.user_id)) continue;
        seen.add(row.user_id);
        dedupedStories.push({
          user_id: row.user_id,
          name: [row.first_name, row.last_name].filter(Boolean).join(" ") || "Team member",
          media_url: row.media_url,
          media_type: row.media_type,
        });
      }
      setStories(dedupedStories);
      setDataLoaded(true);
    }

    load();
    return () => {
      cancelled = true;
    };
  }, [user.id, ownerId]);

  const doneCount = [today.read, today.listen, today.story_share, today.daily_update].filter(Boolean).length;
  const pct = Math.round((doneCount / 4) * 100);
  const circumference = 2 * Math.PI * 40;

  // A subtle one-time flourish the moment today's Core Run goes from
  // incomplete to fully done - never on first load (prevDoneCount starts
  // at null specifically so an already-complete streak_days row on mount
  // doesn't "celebrate" something that happened earlier today, before
  // this page was even open).
  const prevDoneCount = useRef<number | null>(null);
  useEffect(() => {
    const justFinished = prevDoneCount.current !== null && prevDoneCount.current < 4 && doneCount === 4;
    prevDoneCount.current = doneCount;
    if (justFinished) {
      setJustCompleted(true);
      const t = setTimeout(() => setJustCompleted(false), 1800);
      return () => clearTimeout(t);
    }
  }, [doneCount]);
  // Falls back to a fresh level-1 bar while components/AuthGate.tsx's own
  // badges fetch is still in flight (first render only) - never fabricated
  // data, just what level 1 with 0 XP actually looks like.
  const lvl = levelProgress ?? { level: 1, points: 0, currentLevelPoints: 0, nextLevelPoints: 100, progress: 0 };
  const nextMove = computeNextMove({ events, today, oldestCandidate, onboardingComplete, unlockedThrough });

  return (
    <>
      {showWelcome && <BetaWelcomeOverlay onDismiss={dismissWelcome} />}
      <header className="app-header space-y-2.5">
        <div className="flex items-center justify-between gap-2">
          <div className="flex min-w-0 items-center gap-2">
            <CompassMark size={40} />
            <span className="truncate text-[15px] font-semibold tracking-[0.04em] text-beta-text">
              Angle Team
            </span>
          </div>
          <div className="flex shrink-0 items-center gap-2">
            <Link href="/notifications" className="btn-icon relative !h-9 !w-9" aria-label="Notifications">
              <Bell className="h-4.5 w-4.5" aria-hidden />
              {unreadNotificationCount > 0 && (
                <span className="absolute -right-1 -top-1 flex h-4 min-w-[16px] items-center justify-center rounded-full bg-red-500 px-1 text-[9px] font-bold leading-none text-paper">
                  {unreadNotificationCount > 9 ? "9+" : unreadNotificationCount}
                </span>
              )}
            </Link>
            <AccountMenu />
          </div>
        </div>
        <h1 className="truncate text-2xl font-extrabold text-beta-text">
          {greeting()}
          {firstName ? `, ${firstName}` : ""}.
        </h1>
      </header>

      <main className="page-main">
        {/* Focus card: Your Next Move + Core Run merged into one container
            (not two repetitive cards) - the ring is always the visual
            anchor, and the headline is either the Core Run item itself
            (when that IS the next move) or whatever else is more urgent,
            with Core Run then shown compactly underneath instead of a
            second full-size card. */}
        {!dataLoaded ? (
          <div className="beta-card-elevated flex items-center gap-4" aria-hidden>
            <span className="h-24 w-24 shrink-0 animate-pulse rounded-full bg-beta-card" />
            <span className="min-w-0 flex-1 space-y-2">
              <span className="block h-2.5 w-24 animate-pulse rounded bg-beta-card" />
              <span className="block h-3.5 w-40 animate-pulse rounded bg-beta-card" />
            </span>
          </div>
        ) : (
          <div className="beta-card-elevated relative overflow-hidden">
            {justCompleted && (
              <div className="absolute inset-0 z-10 flex items-center justify-center bg-beta-elevated/90 animate-core-run-celebrate-fade">
                <div className="flex items-center gap-2 text-champagne-light animate-core-run-celebrate-pop">
                  <Sparkles className="h-6 w-6" aria-hidden />
                  <span className="text-base font-bold">Core Run complete</span>
                </div>
              </div>
            )}
            <div className="flex items-center gap-4">
              <Link href="/streak" className="relative shrink-0" aria-label="Today's Core Run">
                <svg width="96" height="96" viewBox="0 0 96 96" className="-rotate-90">
                  <circle cx="48" cy="48" r="40" fill="none" stroke="rgb(255 255 255 / 0.08)" strokeWidth="7" />
                  <circle
                    cx="48"
                    cy="48"
                    r="40"
                    fill="none"
                    stroke="var(--color-champagne)"
                    strokeWidth="7"
                    strokeLinecap="round"
                    strokeDasharray={circumference}
                    strokeDashoffset={circumference * (1 - pct / 100)}
                    style={{ transition: "stroke-dashoffset 0.4s ease" }}
                  />
                </svg>
                <span className="absolute inset-0 flex flex-col items-center justify-center">
                  <span className="text-lg font-extrabold text-beta-text">{pct}%</span>
                  <span className="text-[9px] font-medium uppercase tracking-wide text-beta-text-muted">Core Run</span>
                </span>
              </Link>
              <Link href={nextMove.href} className="min-w-0 flex-1">
                <span className="flex items-center gap-1.5 text-[11px] font-bold uppercase tracking-wide text-champagne">
                  <Compass className="h-3.5 w-3.5" aria-hidden />
                  Your Next Move
                </span>
                <span className="mt-0.5 block truncate text-base font-bold text-beta-text">{nextMove.title}</span>
                <span className="block truncate text-sm text-beta-text-muted">{nextMove.detail}</span>
              </Link>
              <ChevronRight className="h-5 w-5 shrink-0 self-start text-beta-text-muted" aria-hidden />
            </div>

            {nextMove.isCoreRun ? (
              <div className="mt-4 space-y-1.5 border-t border-white/5 pt-3">
                {/* Each row opens the real Streak page to log/edit - a
                    homepage checkbox that silently wrote "done" without
                    the real detail (what was read, what was listened to)
                    behind it would be exactly the fabricated activity this
                    redesign spec says never to allow, so these are honest
                    read-only reflections of today's real streak_days row,
                    not independent toggles. */}
                <CoreRunRow icon={BookOpen} label="Read for 15 minutes" done={today.read} />
                <CoreRunRow icon={Headphones} label="Listen to an educational audio" done={today.listen} />
                <CoreRunRow icon={Activity} label="Business-building activity" done={today.story_share} />
                <CoreRunRow icon={Send} label="Submit daily update" done={today.daily_update} />
              </div>
            ) : (
              <Link href="/streak" className="mt-4 flex items-center justify-between border-t border-white/5 pt-3 text-xs">
                <span className="text-beta-text-muted">Core Run: {doneCount} of 4 done today</span>
                <span className="font-medium text-champagne">View →</span>
              </Link>
            )}
          </div>
        )}

        {/* Personal Progress */}
        <div className="grid grid-cols-2 gap-3">
          <div className="beta-card flex items-center gap-3 !p-3.5">
            <span
              className="flex h-10 w-10 shrink-0 items-center justify-center rounded-full"
              style={{ background: streak > 0 ? "rgb(var(--champagne-rgb) / 0.16)" : "rgb(255 255 255 / 0.06)" }}
            >
              <Flame className={`h-5 w-5 ${streak > 0 ? "text-champagne" : "text-beta-text-muted"}`} aria-hidden />
            </span>
            <div className="min-w-0">
              <p className="truncate text-sm font-bold text-beta-text">
                {streak > 0 ? `${streak}-day streak` : "Start your streak today"}
              </p>
              {streak >= 7 && <p className="truncate text-[11px] font-medium text-champagne">You&apos;re on a roll</p>}
            </div>
          </div>
          <div className="beta-card space-y-1.5 !p-3.5">
            <p className="truncate text-sm font-bold text-beta-text">
              Level {lvl.level}{" "}
              <span className="font-normal text-beta-text-muted">
                • {lvl.points}{lvl.nextLevelPoints !== null ? ` / ${lvl.nextLevelPoints}` : ""} XP
              </span>
            </p>
            <div className="h-1.5 overflow-hidden rounded-full bg-white/10">
              <div
                className="h-full rounded-full bg-champagne transition-all duration-500"
                style={{ width: `${Math.round(lvl.progress * 100)}%` }}
              />
            </div>
          </div>
        </div>

        {/* Team Stories */}
        {stories.length > 0 && (
          <div className="space-y-2">
            <p className="beta-section-title">Team Stories</p>
            <div className="no-scrollbar flex gap-3 overflow-x-auto pb-1">
              {stories.map((s) => (
                <Link key={s.user_id} href="/stories" className="flex w-16 shrink-0 flex-col items-center gap-1.5 text-center">
                  <span
                    className="flex h-14 w-14 shrink-0 items-center justify-center rounded-full p-[2px]"
                    style={{ background: "linear-gradient(135deg, var(--color-champagne-light), var(--color-champagne-dark))" }}
                  >
                    <span className="h-full w-full overflow-hidden rounded-full border-2 border-beta-bg bg-beta-card">
                      {s.media_type === "photo" ? (
                        // eslint-disable-next-line @next/next/no-img-element
                        <img src={s.media_url} alt="" className="h-full w-full object-cover" />
                      ) : (
                        <span className="flex h-full w-full items-center justify-center text-beta-text-muted">
                          <Play className="h-4 w-4" aria-hidden fill="currentColor" />
                        </span>
                      )}
                    </span>
                  </span>
                  <span className="line-clamp-1 w-full text-[10px] font-medium text-beta-text-muted">{s.name.split(" ")[0]}</span>
                </Link>
              ))}
            </div>
          </div>
        )}

        {/* Quick Actions */}
        <div className="grid grid-cols-3 gap-2.5">
          <QuickAction icon={PenLine} label="Log activity" href="/streak" />
          <QuickAction icon={UserPlus} label="Add contact" href="/contacts" />
          <QuickAction icon={Sparkles} label="AI coach" href="/assistant" />
        </div>

        {/* My Businesses */}
        <BusinessGrid limit={4} showManage={false} />

        {/* Up Next */}
        <div className="beta-card space-y-2">
          <div className="flex items-center justify-between">
            <p className="beta-section-title flex items-center gap-1.5">
              <CalendarDays className="h-4 w-4" aria-hidden />
              Up Next
            </p>
            <Link href="/calendar" className="text-xs font-medium text-champagne">
              Calendar →
            </Link>
          </div>
          {events.length === 0 ? (
            <div className="flex items-center justify-between gap-3">
              <p className="text-sm text-beta-text-muted">Plan your next move.</p>
              <Link href="/calendar" className="beta-pill flex shrink-0 items-center gap-1 font-semibold">
                <CalendarPlus className="h-3 w-3" aria-hidden />
                Schedule
              </Link>
            </div>
          ) : (
            <div className="space-y-1.5">
              {events.map((e) => (
                <UpNextRow key={e.id} event={e} />
              ))}
            </div>
          )}
        </div>

        {/* AI Business Coach */}
        <Link href="/assistant" className="beta-card-elevated flex items-center gap-3 transition active:scale-[0.98]">
          <span className="flex h-11 w-11 shrink-0 items-center justify-center rounded-full bg-champagne/20 text-champagne">
            <Bot className="h-5 w-5" aria-hidden />
          </span>
          <div className="min-w-0 flex-1">
            <p className="text-sm font-semibold text-beta-text">AI Business Coach</p>
            <p className="truncate text-xs text-beta-text-muted">Ask anything — coaching tuned to your business is coming soon.</p>
          </div>
          <ChevronRight className="h-4 w-4 shrink-0 text-beta-text-muted" aria-hidden />
        </Link>

        {/* Personal Financial Dashboard */}
        <div className="beta-card space-y-3">
          <div className="flex items-center justify-between">
            <p className="beta-section-title flex items-center gap-1.5">
              <Wallet className="h-4 w-4" aria-hidden />
              Financial Overview
            </p>
            <button className="btn-icon !h-7 !w-7" onClick={() => setShowFinancials((v) => !v)} aria-label={showFinancials ? "Hide figures" : "Show figures"}>
              {showFinancials ? <EyeOff className="h-3.5 w-3.5" aria-hidden /> : <Eye className="h-3.5 w-3.5" aria-hidden />}
            </button>
          </div>
          {!showFinancials ? (
            <p className="text-sm text-beta-text-muted">Figures hidden — only you can see them, even once shown.</p>
          ) : (
            <FinancialSummary
              financials={financials ?? { revenue: 0, expenses: 0, income_goal: 0, profitable_streams: 0 }}
              onSave={async (patch) => {
                const merged = { ...(financials ?? { revenue: 0, expenses: 0, income_goal: 0, profitable_streams: 0 }), ...patch };
                setFinancials(merged);
                await supabase
                  .from("user_financials")
                  .upsert({ user_id: user.id, month: monthStart(), ...merged }, { onConflict: "user_id,month" });
              }}
            />
          )}
        </div>

        {/* Community Wins */}
        {spotlight && (
          <div className="beta-card space-y-2.5">
            <p className="beta-section-title flex items-center gap-1.5">
              <Sparkles className="h-4 w-4" aria-hidden />
              Community Wins
            </p>
            <div className="space-y-2 text-sm">
              {spotlight.recentBadges.length > 0 && (
                <SpotlightRow icon={Trophy} text={`${spotlight.recentBadges.length} badge${spotlight.recentBadges.length === 1 ? "" : "s"} earned recently`} href="/badges" />
              )}
              {spotlight.newMembers.length > 0 && (
                <SpotlightRow icon={UserPlus} text={`${spotlight.newMembers[0].name} just joined the team`} href="/team" />
              )}
              {spotlight.storyCountThisWeek > 0 && (
                <SpotlightRow icon={Sparkles} text={`${spotlight.storyCountThisWeek} team stories shared this week`} href="/stories" />
              )}
              {spotlight.challenges.length > 0 && (
                <SpotlightRow icon={Megaphone} text={`Challenge: ${spotlight.challenges[0].title}`} href="/leaderboard" />
              )}
              {spotlight.recentBadges.length === 0 &&
                spotlight.newMembers.length === 0 &&
                spotlight.storyCountThisWeek === 0 &&
                spotlight.challenges.length === 0 && (
                  <p className="text-beta-text-muted">Nothing new to report yet — check back soon.</p>
                )}
            </div>
          </div>
        )}
      </main>
    </>
  );
}

function QuickAction({ icon: Icon, label, href }: { icon: typeof PenLine; label: string; href: string }) {
  return (
    <Link href={href} className="flex flex-col items-center gap-1.5 rounded-2xl py-2.5 text-center transition active:scale-[0.96] active:bg-white/5">
      <span className="flex h-11 w-11 shrink-0 items-center justify-center rounded-full bg-champagne/12 text-champagne">
        <Icon className="h-4.5 w-4.5" aria-hidden />
      </span>
      <span className="text-xs font-medium text-beta-text">{label}</span>
    </Link>
  );
}

function CoreRunRow({ icon: Icon, label, done }: { icon: typeof BookOpen; label: string; done: boolean }) {
  return (
    <Link href="/streak" className="flex w-full items-center gap-2 text-xs">
      <span
        className={`flex h-4 w-4 shrink-0 items-center justify-center rounded-full border ${
          done ? "border-champagne bg-champagne" : "border-white/15"
        }`}
      >
        {done && <Check className="h-2.5 w-2.5 text-beta-bg" aria-hidden />}
      </span>
      <Icon className="h-3 w-3 shrink-0 text-beta-text-muted" aria-hidden />
      <span className={done ? "text-beta-text-muted line-through" : "text-beta-text"}>{label}</span>
      <ChevronRight className="ml-auto h-3 w-3 shrink-0 text-beta-text-muted" aria-hidden />
    </Link>
  );
}

function countdownLabel(eventAt: string): string {
  const msUntil = new Date(eventAt).getTime() - Date.now();
  const hoursUntil = Math.round(msUntil / 3600000);
  return hoursUntil < 1 ? "starting soon" : hoursUntil < 24 ? `in ${hoursUntil}h` : `in ${Math.round(hoursUntil / 24)}d`;
}

function UpNextRow({ event }: { event: UpcomingEvent }) {
  const date = new Date(event.event_at);
  const countdown = countdownLabel(event.event_at);

  return (
    <div className="flex items-center gap-3 rounded-lg bg-beta-elevated px-2.5 py-2">
      <div className="min-w-0 flex-1">
        <p className="truncate text-sm font-medium text-beta-text">{event.title}</p>
        <p className="text-xs text-beta-text-muted">
          {date.toLocaleString(undefined, { weekday: "short", month: "short", day: "numeric", hour: "numeric", minute: "2-digit" })}
        </p>
      </div>
      <span className="beta-pill shrink-0">{countdown}</span>
    </div>
  );
}

function FinancialSummary({
  financials,
  onSave,
}: {
  financials: Financials;
  onSave: (patch: Partial<Financials>) => void | Promise<void>;
}) {
  const [editing, setEditing] = useState(false);
  const [draft, setDraft] = useState(financials);

  // Subscribes the draft to the real figures from outside (a fresh load,
  // another save) whenever it isn't being actively edited - same
  // subscribe-and-sync shape components/CallRatingPanel.tsx disables
  // this rule for.
  /* eslint-disable react-hooks/set-state-in-effect */
  useEffect(() => {
    if (!editing) setDraft(financials);
  }, [financials, editing]);
  /* eslint-enable react-hooks/set-state-in-effect */

  const net = financials.revenue - financials.expenses;
  const progress = financials.income_goal > 0 ? Math.min(100, Math.round((net / financials.income_goal) * 100)) : 0;

  if (editing) {
    const field = (key: keyof Financials, label: string) => (
      <label className="space-y-1">
        <span className="text-[10px] uppercase tracking-wide text-slate-500">{label}</span>
        <input
          type="number"
          inputMode="decimal"
          className="input w-full"
          value={draft[key]}
          onChange={(e) => setDraft((d) => ({ ...d, [key]: Number(e.target.value) || 0 }))}
        />
      </label>
    );
    return (
      <div className="space-y-3">
        <div className="grid grid-cols-2 gap-3">
          {field("revenue", "Revenue")}
          {field("expenses", "Expenses")}
          {field("income_goal", "Income Goal")}
          {field("profitable_streams", "Income Streams")}
        </div>
        <div className="flex gap-2">
          <button
            type="button"
            className="btn-primary flex-1 text-sm"
            onClick={async () => {
              await onSave(draft);
              setEditing(false);
            }}
          >
            Save
          </button>
          <button type="button" className="btn-secondary flex-1 text-sm" onClick={() => setEditing(false)}>
            Cancel
          </button>
        </div>
      </div>
    );
  }

  return (
    <div className="space-y-3">
      <div className="grid grid-cols-2 gap-3 text-center">
        <div className="rounded-lg bg-beta-elevated px-2 py-2.5">
          <p className="text-[10px] uppercase tracking-wide text-beta-text-muted">Revenue</p>
          <p className="text-base font-bold text-beta-text">{currency(financials.revenue)}</p>
        </div>
        <div className="rounded-lg bg-beta-elevated px-2 py-2.5">
          <p className="text-[10px] uppercase tracking-wide text-beta-text-muted">Expenses</p>
          <p className="text-base font-bold text-beta-text">{currency(financials.expenses)}</p>
        </div>
        <div className="rounded-lg bg-beta-elevated px-2 py-2.5">
          <p className="text-[10px] uppercase tracking-wide text-beta-text-muted">Net Income</p>
          <p className={`text-base font-bold ${net >= 0 ? "text-beta-success" : "text-beta-error"}`}>{currency(net)}</p>
        </div>
        <div className="rounded-lg bg-beta-elevated px-2 py-2.5">
          <p className="text-[10px] uppercase tracking-wide text-beta-text-muted">Income Streams</p>
          <p className="text-base font-bold text-beta-text">{financials.profitable_streams}</p>
        </div>
      </div>
      {financials.income_goal > 0 && (
        <div className="space-y-1">
          <div className="flex items-center justify-between text-xs text-beta-text-muted">
            <span>Toward {currency(financials.income_goal)} goal</span>
            <span>{progress}%</span>
          </div>
          <div className="h-1.5 overflow-hidden rounded-full bg-white/10">
            <div className="h-full rounded-full bg-champagne" style={{ width: `${progress}%` }} />
          </div>
        </div>
      )}
      <button
        type="button"
        onClick={() => setEditing(true)}
        className="block w-full text-center text-xs font-medium text-champagne"
      >
        Update this month&apos;s figures →
      </button>
    </div>
  );
}

function SpotlightRow({ icon: Icon, text, href }: { icon: typeof Trophy; text: string; href: string }) {
  return (
    <Link href={href} className="flex items-center gap-2 text-beta-text-muted">
      <Icon className="h-3.5 w-3.5 shrink-0 text-champagne" aria-hidden />
      <span className="truncate text-beta-text">{text}</span>
    </Link>
  );
}
