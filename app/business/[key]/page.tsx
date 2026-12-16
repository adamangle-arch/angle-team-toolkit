"use client";

import { use } from "react";
import Link from "next/link";
import {
  Briefcase,
  FlaskConical,
  ShieldCheck,
  HeartPulse,
  Syringe,
  TrendingUp,
  Megaphone,
  Bot,
  Rocket,
  Laptop,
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
  type LucideIcon,
} from "lucide-react";
import PageHeader from "@/components/PageHeader";
import { BUSINESS_CATALOG, type BusinessKey } from "@/lib/constants";

const BUSINESS_ICONS: Record<BusinessKey, LucideIcon> = {
  amway: Briefcase,
  sovernt_bio: FlaskConical,
  life_insurance: ShieldCheck,
  vital_health: HeartPulse,
  peptide_co: Syringe,
  trading_education: TrendingUp,
  local_advertising: Megaphone,
  ai_automation: Bot,
  digital_marketing: Rocket,
  freelancing: Laptop,
};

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

export default function BusinessDetailPage({ params }: { params: Promise<{ key: string }> }) {
  const { key } = use(params);
  const def = BUSINESS_CATALOG.find((b) => b.key === key);

  if (!def) {
    return (
      <>
        <PageHeader title="Business" />
        <main className="page-main">
          <p className="card text-sm text-slate-400">That business doesn&apos;t exist.</p>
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
          <div className="space-y-1.5">
            {AMWAY_LINKS.map((link) => (
              <Link
                key={link.href}
                href={link.href}
                className="card flex items-center gap-3 !py-3 transition active:scale-[0.98]"
              >
                <link.icon className="h-4 w-4 shrink-0" style={{ color: def.accent }} aria-hidden />
                <div className="min-w-0">
                  <p className="truncate text-sm font-semibold text-white">{link.label}</p>
                  <p className="truncate text-xs text-slate-400">{link.detail}</p>
                </div>
              </Link>
            ))}
          </div>
        ) : (
          <div className="space-y-2">
            {COMING_SOON_SECTIONS.map((section) => (
              <div key={section.label} className="card flex items-center gap-3 !py-3 opacity-80">
                <section.icon className="h-4 w-4 shrink-0 text-slate-500" aria-hidden />
                <div className="min-w-0 flex-1">
                  <p className="truncate text-sm font-semibold text-white">{section.label}</p>
                  <p className="truncate text-xs text-slate-400">{section.detail}</p>
                </div>
                <span className="pill shrink-0">Coming soon</span>
              </div>
            ))}
          </div>
        )}
      </main>
    </>
  );
}
