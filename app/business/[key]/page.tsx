"use client";

import { use, useEffect, useState } from "react";
import Link from "next/link";
import {
  GitBranch,
  Contact,
  BarChart3,
  Wallet,
  Target,
  LineChart,
  Users,
  GraduationCap,
  Activity,
  Library,
  CalendarDays,
  Eye,
  EyeOff,
  PenLine,
  UserPlus,
  CalendarPlus,
  type LucideIcon,
} from "lucide-react";
import PageHeader from "@/components/PageHeader";
import { useAuth } from "@/components/AuthGate";
import { supabase } from "@/lib/supabaseClient";
import { getMonthStart, getMonthStartOffset, formatShortMonthLabel } from "@/lib/dates";
import { BUSINESS_CATALOG } from "@/lib/constants";
import { BUSINESS_ICONS } from "@/components/beta/businessIcons";

const AMWAY_LINKS: { href: string; label: string; detail: string; icon: LucideIcon }[] = [
  { href: "/pipeline", label: "Pipeline Tracker & Candidate Roadmap", detail: "Every candidate, every step.", icon: GitBranch },
  { href: "/contacts", label: "Contacts", detail: "Your full contact list.", icon: Contact },
  { href: "/volume", label: "PV, Ditto & Core 300", detail: "Volume tracking.", icon: BarChart3 },
  { href: "/team", label: "Sponsorship Structure", detail: "Your team, upline and downline.", icon: Users },
  { href: "/budget", label: "Budget", detail: "Your Session 1 budget worksheet.", icon: Wallet },
  { href: "/goals", label: "Goals", detail: "Daily, weekly and monthly targets.", icon: Target },
  { href: "/insights", label: "Analytics", detail: "Trends across your whole business.", icon: LineChart },
];

// Every section a built-out business dashboard is meant to have, per
// the coming-soon state for anything not built out yet. Amway doesn't
// render these placeholders at all - it links straight to the real,
// existing pages above instead.
const COMING_SOON_SECTIONS: { label: string; detail: string; icon: LucideIcon }[] = [
  { label: "Training", detail: "Video courses and skill-building content for this business.", icon: GraduationCap },
  { label: "Activity Tracker", detail: "Log the daily activities that move this business forward.", icon: Activity },
  { label: "Goals", detail: "Set targets specific to this business.", icon: Target },
  { label: "Resources", detail: "Guides, scripts and reference material.", icon: Library },
  { label: "Upcoming Events", detail: "Trainings and meetings for this business.", icon: CalendarDays },
  { label: "Analytics", detail: "Business-specific numbers and trends.", icon: LineChart },
];

const MONTHS_BACK = 6;

type MonthFinancial = { month: string; revenue: number; expenses: number };

function currency(n: number): string {
  return n.toLocaleString(undefined, { style: "currency", currency: "USD", maximumFractionDigits: 0 });
}

// A small hand-rolled SVG bar chart (no new charting dependency) - two
// bars per month (revenue/expenses), scaled to the largest value across
// the whole trailing window so months are comparable to each other.
function TrendChart({ months }: { months: MonthFinancial[] }) {
  const max = Math.max(1, ...months.map((m) => Math.max(m.revenue, m.expenses)));
  const barW = 10;
  const gap = 6;
  const groupW = barW * 2 + 2;
  const chartH = 72;
  const width = months.length * (groupW + gap);

  return (
    <div className="space-y-1.5">
      <svg width="100%" viewBox={`0 0 ${width} ${chartH + 16}`} preserveAspectRatio="xMidYMax meet">
        {months.map((m, i) => {
          const x = i * (groupW + gap);
          const revH = (m.revenue / max) * chartH;
          const expH = (m.expenses / max) * chartH;
          return (
            <g key={m.month}>
              <rect x={x} y={chartH - revH} width={barW} height={revH} rx={2} fill="var(--color-champagne)" />
              <rect x={x + barW + 2} y={chartH - expH} width={barW} height={expH} rx={2} fill="rgb(248 113 113 / 0.55)" />
              <text x={x + groupW / 2} y={chartH + 12} textAnchor="middle" fontSize="8" fill="rgb(163 177 198)">
                {formatShortMonthLabel(m.month)}
              </text>
            </g>
          );
        })}
      </svg>
      <div className="flex items-center gap-4 text-[11px] text-beta-text-muted">
        <span className="flex items-center gap-1">
          <span className="h-2 w-2 rounded-full bg-champagne" /> Revenue
        </span>
        <span className="flex items-center gap-1">
          <span className="h-2 w-2 rounded-full bg-red-400/60" /> Expenses
        </span>
      </div>
    </div>
  );
}

function StatCell({ label, value }: { label: string; value: string }) {
  return (
    <div className="rounded-lg bg-beta-elevated px-2 py-2.5 text-center">
      <p className="text-[10px] uppercase tracking-wide text-beta-text-muted">{label}</p>
      <p className="text-base font-bold text-beta-text">{value}</p>
    </div>
  );
}

function GoalProgress({ label, actual, target }: { label: string; actual: number; target: number }) {
  const pct = target > 0 ? Math.min(100, Math.round((actual / target) * 100)) : 0;
  return (
    <div className="space-y-1">
      <div className="flex items-center justify-between text-xs text-beta-text-muted">
        <span>{label}</span>
        <span>
          {actual} / {target}
        </span>
      </div>
      <div className="h-1.5 overflow-hidden rounded-full bg-white/10">
        <div className="h-full rounded-full bg-champagne" style={{ width: `${pct}%` }} />
      </div>
    </div>
  );
}

function QuickAction({ icon: Icon, label, href }: { icon: LucideIcon; label: string; href: string }) {
  return (
    <Link href={href} className="flex flex-col items-center gap-1.5 rounded-2xl py-2.5 text-center transition active:scale-[0.96] active:bg-white/5">
      <span className="flex h-11 w-11 shrink-0 items-center justify-center rounded-full bg-champagne/12 text-champagne">
        <Icon className="h-4.5 w-4.5" aria-hidden />
      </span>
      <span className="text-xs font-medium text-beta-text">{label}</span>
    </Link>
  );
}

// The real Amway dashboard - monthly financial performance, pipeline
// KPIs and goal progress, all pulled from data the account already has
// (user_financials, pipeline_periods, monthly_pv, candidates, goals).
// Never fabricated: a section with no real data behind it (e.g. no
// goals set yet) shows an honest empty state, not a placeholder number.
function AmwayDashboard() {
  const { user, ownerId } = useAuth();
  const [showFinancials, setShowFinancials] = useState(false);
  const [months, setMonths] = useState<MonthFinancial[] | null>(null);
  const [activeCandidateCount, setActiveCandidateCount] = useState<number | null>(null);
  const [pv, setPv] = useState<number | null>(null);
  const [period, setPeriod] = useState<{ yeses: number; qi1: number; launches: number } | null>(null);
  const [goalTargets, setGoalTargets] = useState<{ yeses: number | null; qi1s: number | null }>({ yeses: null, qi1s: null });

  useEffect(() => {
    let cancelled = false;
    const monthStart = getMonthStart();
    const earliestMonth = getMonthStartOffset(MONTHS_BACK - 1);

    async function load() {
      const [
        { data: financialRows },
        { count: candidateCount },
        { data: pvRow },
        { data: periodRow },
        { data: goalRows },
      ] = await Promise.all([
        supabase
          .from("user_financials")
          .select("month,revenue,expenses")
          .eq("user_id", user.id)
          .gte("month", earliestMonth)
          .order("month", { ascending: true }),
        supabase
          .from("candidates")
          .select("id", { count: "exact", head: true })
          .eq("user_id", ownerId)
          .eq("launched", false)
          .eq("filtered_out", false)
          .gte("current_step", 1),
        supabase.from("monthly_pv").select("pv").eq("user_id", ownerId).eq("period_start", monthStart).maybeSingle(),
        supabase
          .from("pipeline_periods")
          .select("yeses,qi1,launches")
          .eq("user_id", ownerId)
          .eq("period_type", "monthly")
          .eq("period_start", monthStart)
          .maybeSingle(),
        supabase.from("goals").select("metric,target").eq("user_id", user.id).eq("period", "monthly"),
      ]);

      if (cancelled) return;

      const byMonth = new Map<string, MonthFinancial>();
      for (const row of (financialRows as { month: string; revenue: number; expenses: number }[]) ?? []) {
        byMonth.set(row.month, { month: row.month, revenue: row.revenue, expenses: row.expenses });
      }
      const filled: MonthFinancial[] = [];
      for (let i = MONTHS_BACK - 1; i >= 0; i--) {
        const m = getMonthStartOffset(i);
        filled.push(byMonth.get(m) ?? { month: m, revenue: 0, expenses: 0 });
      }
      setMonths(filled);

      setActiveCandidateCount(candidateCount ?? 0);
      setPv((pvRow as { pv: number } | null)?.pv ?? 0);
      const p = periodRow as { yeses: number; qi1: number; launches: number } | null;
      setPeriod({ yeses: p?.yeses ?? 0, qi1: p?.qi1 ?? 0, launches: p?.launches ?? 0 });

      const goals = (goalRows as { metric: string; target: number }[]) ?? [];
      setGoalTargets({
        yeses: goals.find((g) => g.metric === "yeses")?.target ?? null,
        qi1s: goals.find((g) => g.metric === "qi1s")?.target ?? null,
      });
    }

    load();
    return () => {
      cancelled = true;
    };
  }, [user.id, ownerId]);

  const current = months?.[months.length - 1];
  const net = current ? current.revenue - current.expenses : 0;
  const hasAnyFinancials = (months ?? []).some((m) => m.revenue > 0 || m.expenses > 0);
  const hasAnyGoal = goalTargets.yeses !== null || goalTargets.qi1s !== null;

  return (
    <div className="space-y-4">
      {/* Monthly Performance Overview */}
      <div className="beta-card-elevated space-y-3">
        <div className="flex items-center justify-between">
          <p className="beta-section-title flex items-center gap-1.5">
            <Wallet className="h-4 w-4" aria-hidden />
            Monthly Performance
          </p>
          <button
            className="btn-icon !h-7 !w-7"
            onClick={() => setShowFinancials((v) => !v)}
            aria-label={showFinancials ? "Hide figures" : "Show figures"}
          >
            {showFinancials ? <EyeOff className="h-3.5 w-3.5" aria-hidden /> : <Eye className="h-3.5 w-3.5" aria-hidden />}
          </button>
        </div>
        {!showFinancials ? (
          <p className="text-sm text-beta-text-muted">Figures hidden — only you can see them, even once shown.</p>
        ) : !months ? (
          <div className="h-24 animate-pulse rounded-lg bg-beta-elevated" />
        ) : !hasAnyFinancials ? (
          <p className="text-sm text-beta-text-muted">
            No figures logged yet —{" "}
            <Link href="/home" className="font-medium text-champagne">
              log this month&apos;s from Home →
            </Link>
          </p>
        ) : (
          <>
            <div className="grid grid-cols-3 gap-3">
              <StatCell label="Revenue" value={currency(current?.revenue ?? 0)} />
              <StatCell label="Expenses" value={currency(current?.expenses ?? 0)} />
              <StatCell label="Net Profit" value={currency(net)} />
            </div>
            <TrendChart months={months} />
          </>
        )}
      </div>

      {/* Business-specific KPIs - never gated behind the financial
          privacy toggle above; these are activity counts, not dollar
          figures. */}
      <div className="space-y-2">
        <p className="beta-section-title">This Month</p>
        <div className="grid grid-cols-3 gap-3">
          <StatCell label="Active Candidates" value={activeCandidateCount === null ? "—" : String(activeCandidateCount)} />
          <StatCell label="PV" value={pv === null ? "—" : String(pv)} />
          <StatCell label="Launches" value={period === null ? "—" : String(period.launches)} />
        </div>
      </div>

      {/* Progress toward monthly goals - only shows a goal that's
          actually been set on My Goals, never a fabricated target. */}
      <div className="beta-card space-y-2.5">
        <p className="beta-section-title flex items-center gap-1.5">
          <Target className="h-4 w-4" aria-hidden />
          Monthly Goals
        </p>
        {!hasAnyGoal ? (
          <Link href="/goals" className="text-sm text-beta-text-muted">
            No monthly goals set yet — <span className="font-medium text-champagne">set one on My Goals →</span>
          </Link>
        ) : (
          <div className="space-y-2.5">
            {goalTargets.yeses !== null && <GoalProgress label="Yeses" actual={period?.yeses ?? 0} target={goalTargets.yeses} />}
            {goalTargets.qi1s !== null && <GoalProgress label="QI1s" actual={period?.qi1 ?? 0} target={goalTargets.qi1s} />}
          </div>
        )}
      </div>

      {/* Quick Actions */}
      <div className="grid grid-cols-3 gap-2.5">
        <QuickAction icon={PenLine} label="Log activity" href="/streak" />
        <QuickAction icon={UserPlus} label="Add candidate" href="/pipeline" />
        <QuickAction icon={CalendarPlus} label="Schedule" href="/calendar" />
      </div>

      {/* More tools */}
      <div className="space-y-1.5">
        <p className="beta-section-title">More Tools</p>
        {AMWAY_LINKS.map((link) => (
          <Link key={link.href} href={link.href} className="beta-card flex items-center gap-3 !py-3 transition active:scale-[0.98]">
            <link.icon className="h-4 w-4 shrink-0 text-champagne" aria-hidden />
            <div className="min-w-0">
              <p className="truncate text-sm font-semibold text-beta-text">{link.label}</p>
              <p className="truncate text-xs text-beta-text-muted">{link.detail}</p>
            </div>
          </Link>
        ))}
      </div>
    </div>
  );
}

export default function BusinessDetailPage({ params }: { params: Promise<{ key: string }> }) {
  const { key } = use(params);
  const def = BUSINESS_CATALOG.find((b) => b.key === key);

  if (!def) {
    return (
      <>
        <PageHeader title="Business" />
        <main className="page-main">
          <p className="beta-card text-sm text-beta-text-muted">That business doesn&apos;t exist.</p>
        </main>
      </>
    );
  }

  const Icon = BUSINESS_ICONS[def.key];

  return (
    <>
      <PageHeader
        title={
          <span className="flex items-center gap-1.5">
            <Icon className="h-5 w-5" style={{ color: def.accent }} aria-hidden />
            {def.label}
          </span>
        }
        subtitle={def.builtOut ? "Full access to everything you've always had." : "Private beta — this module is coming soon."}
      />
      <main className="page-main">
        {def.builtOut ? (
          <AmwayDashboard />
        ) : (
          <div className="space-y-2">
            {COMING_SOON_SECTIONS.map((section) => (
              <div key={section.label} className="beta-card flex items-center gap-3 !py-3 opacity-80">
                <section.icon className="h-4 w-4 shrink-0 text-beta-text-muted" aria-hidden />
                <div className="min-w-0 flex-1">
                  <p className="truncate text-sm font-semibold text-beta-text">{section.label}</p>
                  <p className="truncate text-xs text-beta-text-muted">{section.detail}</p>
                </div>
                <span className="beta-pill shrink-0">Coming soon</span>
              </div>
            ))}
          </div>
        )}
      </main>
    </>
  );
}
