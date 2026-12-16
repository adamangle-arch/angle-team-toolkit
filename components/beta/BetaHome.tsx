"use client";

import { useEffect, useState } from "react";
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
} from "lucide-react";
import { useAuth } from "@/components/AuthGate";
import { supabase } from "@/lib/supabaseClient";
import { getToday } from "@/lib/dates";
import BusinessGrid from "@/components/beta/BusinessGrid";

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
  const { user, refreshCoreRunStatus, unreadNotificationCount } = useAuth();
  const [firstName, setFirstName] = useState<string | null>(null);
  const [photoUrl, setPhotoUrl] = useState<string | null>(null);
  const [streak, setStreak] = useState(0);
  const [today, setToday] = useState<StreakToday>({ read: false, listen: false, story_share: false, daily_update: false });
  const [events, setEvents] = useState<UpcomingEvent[]>([]);
  const [financials, setFinancials] = useState<Financials | null>(null);
  const [showFinancials, setShowFinancials] = useState(false);
  const [spotlight, setSpotlight] = useState<Spotlight | null>(null);
  const [savingItem, setSavingItem] = useState<string | null>(null);

  useEffect(() => {
    let cancelled = false;
    const day = getToday();
    const monthDate = monthStart();
    const weekAgo = new Date(Date.now() - 7 * 86400000).toISOString();

    async function load() {
      const [
        { data: profileRow },
        { data: streakCount },
        { data: streakRow },
        { data: eventRows },
        { data: financialRow },
        { data: badgeRows },
        { data: memberRows },
        { data: challengeRows },
        { count: storyCount },
      ] = await Promise.all([
        supabase.from("profiles").select("first_name,photo_url").eq("id", user.id).maybeSingle(),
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
      ]);

      if (cancelled) return;
      setFirstName((profileRow as { first_name: string | null } | null)?.first_name ?? null);
      setPhotoUrl((profileRow as { photo_url: string | null } | null)?.photo_url ?? null);
      setStreak(typeof streakCount === "number" ? streakCount : 0);
      if (streakRow) setToday(streakRow as StreakToday);
      setEvents((eventRows as UpcomingEvent[]) ?? []);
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
    }

    load();
    return () => {
      cancelled = true;
    };
  }, [user.id]);

  // app/streak/page.tsx deliberately moved away from a bare manual
  // toggle years ago - read/listen/story_share are meant to come from
  // real detail (an amount, a count), not an empty checkbox, so a
  // from-scratch streak day still means something. A homepage quick-tap
  // can't collect that detail without turning into its own form, so each
  // tap here writes the smallest truthful detail that matches the row's
  // own label exactly (15 min of reading, one audio, one activity) -
  // never more than the row claims, and always undone cleanly by
  // tapping again. Richer detail (what you read, more than one audio)
  // still only happens on the real Streak page.
  const QUICK_DETAIL: Record<"read" | "listen" | "story_share", Record<string, unknown>> = {
    read: { read_minutes: 15, read_amount: "15 min" },
    listen: { listen_count: 1 },
    story_share: { story_shares: 1 },
  };

  async function toggleToday(field: "read" | "listen" | "story_share") {
    setSavingItem(field);
    const turningOn = !today[field];
    const next = { ...today, [field]: turningOn };
    setToday(next);
    const detail = QUICK_DETAIL[field];
    const zeroedDetail = Object.fromEntries(Object.keys(detail).map((k) => [k, typeof detail[k] === "string" ? "" : 0]));
    const { error } = await supabase.from("streak_days").upsert(
      {
        user_id: user.id,
        day: getToday(),
        [field]: turningOn,
        ...(turningOn ? detail : zeroedDetail),
      },
      { onConflict: "user_id,day" }
    );
    setSavingItem(null);
    if (error) {
      setToday(today);
      return;
    }
    refreshCoreRunStatus();
  }

  const doneCount = [today.read, today.listen, today.story_share, today.daily_update].filter(Boolean).length;
  const pct = Math.round((doneCount / 4) * 100);
  const circumference = 2 * Math.PI * 26;

  return (
    <>
      <header className="app-header flex items-center justify-between gap-3">
        <div className="flex min-w-0 items-center gap-2.5">
          {photoUrl ? (
            // eslint-disable-next-line @next/next/no-img-element
            <img src={photoUrl} alt="" className="h-10 w-10 shrink-0 rounded-full object-cover" />
          ) : (
            <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-full bg-white/10 text-sm font-bold text-white">
              {(firstName ?? "?").slice(0, 1).toUpperCase()}
            </div>
          )}
          <div className="min-w-0">
            <p className="truncate text-sm font-bold text-white">
              {greeting()}{firstName ? `, ${firstName}` : ""}
            </p>
            {streak > 0 && (
              <p className="flex items-center gap-1 text-[11px] font-medium text-amber-light">
                <Flame className="h-3 w-3" aria-hidden />
                {streak}-day Core Run streak
              </p>
            )}
          </div>
        </div>
        <Link href="/notifications" className="btn-icon relative shrink-0" aria-label="Notifications">
          <Bell className="h-4.5 w-4.5" aria-hidden />
          {unreadNotificationCount > 0 && (
            <span className="absolute -right-1 -top-1 flex h-4 min-w-[16px] items-center justify-center rounded-full bg-red-500 px-1 text-[9px] font-bold leading-none text-paper">
              {unreadNotificationCount > 9 ? "9+" : unreadNotificationCount}
            </span>
          )}
        </Link>
      </header>

      <main className="page-main">
        {/* Today's Core Run */}
        <div className="card space-y-3">
          <div className="flex items-center justify-between">
            <p className="section-title">Today&apos;s Core Run</p>
            <Link href="/streak" className="text-xs font-medium text-amber-light">
              Full history →
            </Link>
          </div>
          <div className="flex items-center gap-4">
            <svg width="64" height="64" viewBox="0 0 64 64" className="shrink-0 -rotate-90">
              <circle cx="32" cy="32" r="26" fill="none" stroke="rgb(255 255 255 / 0.08)" strokeWidth="6" />
              <circle
                cx="32"
                cy="32"
                r="26"
                fill="none"
                stroke="var(--color-amber)"
                strokeWidth="6"
                strokeLinecap="round"
                strokeDasharray={circumference}
                strokeDashoffset={circumference * (1 - pct / 100)}
                style={{ transition: "stroke-dashoffset 0.3s ease" }}
              />
              <text x="32" y="37" textAnchor="middle" fill="white" fontSize="16" fontWeight="700" transform="rotate(90 32 32)">
                {pct}%
              </text>
            </svg>
            <div className="min-w-0 flex-1 space-y-1.5">
              <CoreRunRow
                icon={BookOpen}
                label="Read for 15 minutes"
                done={today.read}
                saving={savingItem === "read"}
                onToggle={() => toggleToday("read")}
              />
              <CoreRunRow
                icon={Headphones}
                label="Listen to an educational audio"
                done={today.listen}
                saving={savingItem === "listen"}
                onToggle={() => toggleToday("listen")}
              />
              <CoreRunRow
                icon={Activity}
                label="Business-building activity"
                done={today.story_share}
                saving={savingItem === "story_share"}
                onToggle={() => toggleToday("story_share")}
              />
              <Link href="/streak" className="flex items-center gap-2 text-xs">
                <span
                  className={`flex h-4 w-4 shrink-0 items-center justify-center rounded-full border ${
                    today.daily_update ? "border-amber bg-amber" : "border-slate-600"
                  }`}
                >
                  {today.daily_update && <Check className="h-2.5 w-2.5 text-ink" aria-hidden />}
                </span>
                <Send className="h-3 w-3 shrink-0 text-slate-500" aria-hidden />
                <span className={today.daily_update ? "text-slate-400 line-through" : "text-white"}>
                  Submit daily update
                </span>
                <ChevronRight className="ml-auto h-3 w-3 shrink-0 text-slate-600" aria-hidden />
              </Link>
            </div>
          </div>
        </div>

        {/* My Businesses */}
        <BusinessGrid limit={4} />

        {/* Up Next */}
        <div className="card space-y-2">
          <div className="flex items-center justify-between">
            <p className="section-title flex items-center gap-1.5">
              <CalendarDays className="h-4 w-4" aria-hidden />
              Up Next
            </p>
            <Link href="/calendar" className="text-xs font-medium text-amber-light">
              Calendar →
            </Link>
          </div>
          {events.length === 0 ? (
            <p className="text-sm text-slate-400">Nothing on your calendar yet.</p>
          ) : (
            <div className="space-y-1.5">
              {events.map((e) => (
                <UpNextRow key={e.id} event={e} />
              ))}
            </div>
          )}
        </div>

        {/* AI Business Coach */}
        <Link
          href="/assistant"
          className="card flex items-center gap-3 !p-4 transition active:scale-[0.98]"
          style={{
            background: "linear-gradient(135deg, rgb(var(--amber-rgb) / 0.14), rgb(var(--surface-rgb) / 0.04))",
          }}
        >
          <span className="flex h-11 w-11 shrink-0 items-center justify-center rounded-full bg-amber/20 text-amber-light">
            <Bot className="h-5 w-5" aria-hidden />
          </span>
          <div className="min-w-0 flex-1">
            <p className="text-sm font-semibold text-white">AI Business Coach</p>
            <p className="truncate text-xs text-slate-400">Ask anything — coaching tuned to your business is coming soon.</p>
          </div>
          <ChevronRight className="h-4 w-4 shrink-0 text-slate-500" aria-hidden />
        </Link>

        {/* Personal Financial Dashboard */}
        <div className="card space-y-3">
          <div className="flex items-center justify-between">
            <p className="section-title flex items-center gap-1.5">
              <Wallet className="h-4 w-4" aria-hidden />
              Financial Overview
            </p>
            <button className="btn-icon !h-7 !w-7" onClick={() => setShowFinancials((v) => !v)} aria-label={showFinancials ? "Hide figures" : "Show figures"}>
              {showFinancials ? <EyeOff className="h-3.5 w-3.5" aria-hidden /> : <Eye className="h-3.5 w-3.5" aria-hidden />}
            </button>
          </div>
          {!showFinancials ? (
            <p className="text-sm text-slate-400">Figures hidden — only you can see them, even once shown.</p>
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

        {/* Community Spotlight */}
        {spotlight && (
          <div className="card space-y-2.5">
            <p className="section-title flex items-center gap-1.5">
              <Sparkles className="h-4 w-4" aria-hidden />
              Community Spotlight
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
                  <p className="text-slate-400">Nothing new to report yet — check back soon.</p>
                )}
            </div>
          </div>
        )}
      </main>
    </>
  );
}

function CoreRunRow({
  icon: Icon,
  label,
  done,
  saving,
  onToggle,
}: {
  icon: typeof BookOpen;
  label: string;
  done: boolean;
  saving: boolean;
  onToggle: () => void;
}) {
  return (
    <button className="flex w-full items-center gap-2 text-xs" onClick={onToggle} disabled={saving}>
      <span
        className={`flex h-4 w-4 shrink-0 items-center justify-center rounded-full border ${
          done ? "border-amber bg-amber" : "border-slate-600"
        }`}
      >
        {done && <Check className="h-2.5 w-2.5 text-ink" aria-hidden />}
      </span>
      <Icon className="h-3 w-3 shrink-0 text-slate-500" aria-hidden />
      <span className={done ? "text-slate-400 line-through" : "text-white"}>{label}</span>
    </button>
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
    <div className="flex items-center gap-3 rounded-lg bg-navy px-2.5 py-2">
      <div className="min-w-0 flex-1">
        <p className="truncate text-sm font-medium text-white">{event.title}</p>
        <p className="text-xs text-slate-400">
          {date.toLocaleString(undefined, { weekday: "short", month: "short", day: "numeric", hour: "numeric", minute: "2-digit" })}
        </p>
      </div>
      <span className="pill shrink-0">{countdown}</span>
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
        <div className="rounded-lg bg-navy px-2 py-2.5">
          <p className="text-[10px] uppercase tracking-wide text-slate-500">Revenue</p>
          <p className="text-base font-bold text-white">{currency(financials.revenue)}</p>
        </div>
        <div className="rounded-lg bg-navy px-2 py-2.5">
          <p className="text-[10px] uppercase tracking-wide text-slate-500">Expenses</p>
          <p className="text-base font-bold text-white">{currency(financials.expenses)}</p>
        </div>
        <div className="rounded-lg bg-navy px-2 py-2.5">
          <p className="text-[10px] uppercase tracking-wide text-slate-500">Net Income</p>
          <p className={`text-base font-bold ${net >= 0 ? "text-emerald-400" : "text-red-400"}`}>{currency(net)}</p>
        </div>
        <div className="rounded-lg bg-navy px-2 py-2.5">
          <p className="text-[10px] uppercase tracking-wide text-slate-500">Income Streams</p>
          <p className="text-base font-bold text-white">{financials.profitable_streams}</p>
        </div>
      </div>
      {financials.income_goal > 0 && (
        <div className="space-y-1">
          <div className="flex items-center justify-between text-xs text-slate-400">
            <span>Toward {currency(financials.income_goal)} goal</span>
            <span>{progress}%</span>
          </div>
          <div className="h-1.5 overflow-hidden rounded-full bg-white/10">
            <div className="h-full rounded-full bg-amber" style={{ width: `${progress}%` }} />
          </div>
        </div>
      )}
      <button
        type="button"
        onClick={() => setEditing(true)}
        className="block w-full text-center text-xs font-medium text-amber-light"
      >
        Update this month&apos;s figures →
      </button>
    </div>
  );
}

function SpotlightRow({ icon: Icon, text, href }: { icon: typeof Trophy; text: string; href: string }) {
  return (
    <Link href={href} className="flex items-center gap-2 text-slate-200">
      <Icon className="h-3.5 w-3.5 shrink-0 text-amber-light" aria-hidden />
      <span className="truncate">{text}</span>
    </Link>
  );
}
