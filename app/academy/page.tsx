"use client";

import Link from "next/link";
import {
  GraduationCap,
  Library,
  Gamepad2,
  CalendarDays,
  Play,
  ChevronRight,
  Bot,
  Megaphone,
  Handshake,
  UserPlus,
  CalendarCheck,
  Gem,
  PenTool,
  Code,
  Clapperboard,
  Store,
  ShoppingBag,
  Rocket,
  Laptop,
  Flag,
  MessageCircle,
  Dumbbell,
  Clock,
  PiggyBank,
  Heart,
  Users,
  Activity,
  Target,
  Mic,
  type LucideIcon,
} from "lucide-react";
import PageHeader from "@/components/PageHeader";
import { useAuth } from "@/components/AuthGate";
import { BUSINESS_CATALOG, ONBOARDING_SESSIONS } from "@/lib/constants";
import { BUSINESS_ICONS } from "@/components/beta/businessIcons";

type CategoryTile = { label: string; icon: LucideIcon; href?: string; comingSoon?: boolean };

// Neither of these rows has a real course backend yet (Phase 2 of the
// platform spec, not built in this pass) - every tile here is
// deliberately a "Coming soon" placeholder rather than invented course
// content, except Amway in BUSINESS_TILES below, which already has a
// real course (the 5-session onboarding classroom).
const INCOME_SKILLS: CategoryTile[] = [
  { label: "AI and Automation", icon: Bot },
  { label: "Social Media Marketing", icon: Megaphone },
  { label: "Sales Mastery", icon: Handshake },
  { label: "Lead Generation", icon: UserPlus },
  { label: "Appointment Setting", icon: CalendarCheck },
  { label: "High-Ticket Sales", icon: Gem },
  { label: "Copywriting", icon: PenTool },
  { label: "Website Development", icon: Code },
  { label: "Video Editing", icon: Clapperboard },
  { label: "Local Advertising", icon: Store },
  { label: "E-commerce", icon: ShoppingBag },
  { label: "Digital Marketing", icon: Rocket },
  { label: "Freelancing", icon: Laptop },
];

const PERSONAL_DEVELOPMENT: CategoryTile[] = [
  { label: "Leadership", icon: Flag },
  { label: "Communication", icon: MessageCircle },
  { label: "Discipline", icon: Dumbbell },
  { label: "Time Management", icon: Clock },
  { label: "Financial Literacy", icon: PiggyBank },
  { label: "Faith", icon: Heart },
  { label: "Marriage and Relationships", icon: Users },
  { label: "Health and Fitness", icon: Activity },
  { label: "Goal Setting", icon: Target },
  { label: "Public Speaking", icon: Mic },
];

const TRAINING_LIBRARY_LINKS: { href: string; label: string; icon: LucideIcon }[] = [
  { href: "/library", label: "Audio & Book Library, Success Stories, Recommended Resources", icon: Library },
  { href: "/calendar", label: "Zoom Trainings, Masterclasses & Conferences", icon: CalendarDays },
  { href: "/games", label: "Games & Challenges", icon: Gamepad2 },
];

function CategoryRow({ title, tiles }: { title: string; tiles: CategoryTile[] }) {
  return (
    <div className="space-y-2">
      <p className="text-base font-bold text-white">{title}</p>
      <div className="no-scrollbar flex gap-3 overflow-x-auto pb-1">
        {tiles.map((tile) => {
          const comingSoon = tile.comingSoon ?? true;
          const content = (
            <>
              <span className="flex h-10 w-10 shrink-0 items-center justify-center rounded-full bg-amber/15 text-amber-light">
                <tile.icon className="h-5 w-5" aria-hidden />
              </span>
              <p className="line-clamp-2 text-xs font-medium text-white">{tile.label}</p>
              {comingSoon && <span className="pill !text-[10px]">Coming soon</span>}
            </>
          );
          const className = `card flex w-28 shrink-0 flex-col items-center gap-2 !p-3 text-center ${
            comingSoon ? "opacity-80" : "transition active:scale-[0.98]"
          }`;
          return tile.href ? (
            <Link key={tile.label} href={tile.href} className={className}>
              {content}
            </Link>
          ) : (
            <div key={tile.label} className={className}>
              {content}
            </div>
          );
        })}
      </div>
    </div>
  );
}

export default function AcademyPage() {
  const { unlockedThrough, onboardingComplete } = useAuth();
  const amwayDef = BUSINESS_CATALOG.find((b) => b.key === "amway")!;
  const AmwayIcon = BUSINESS_ICONS.amway;
  const sessionIndex = Math.min(Math.max(unlockedThrough, 1), ONBOARDING_SESSIONS.length) - 1;
  const currentSession = ONBOARDING_SESSIONS[sessionIndex];
  const sessionsDone = Math.min(Math.max(unlockedThrough - 1, 0), ONBOARDING_SESSIONS.length);
  const heroPct = Math.round((sessionsDone / ONBOARDING_SESSIONS.length) * 100);

  const businessTiles: CategoryTile[] = BUSINESS_CATALOG.map((b) => ({
    label: b.label,
    icon: BUSINESS_ICONS[b.key],
    href: `/business/${b.key}`,
    comingSoon: !b.builtOut,
  }));

  return (
    <>
      <PageHeader
        title={
          <span className="flex items-center gap-1.5">
            <GraduationCap className="h-5 w-5" aria-hidden />
            Academy
          </span>
        }
      />
      <main className="page-main">
        {/* Continue Learning - the one real course today is the Amway
            onboarding classroom; everything else in the two scrollable
            rows below is a clearly-labeled Coming Soon placeholder, not
            invented course content. */}
        <Link
          href="/onboarding"
          className="card block space-y-2 !p-4 transition active:scale-[0.98]"
          style={{
            background: `linear-gradient(135deg, ${amwayDef.accent}26, rgb(var(--surface-rgb) / 0.04))`,
            borderColor: `${amwayDef.accent}40`,
          }}
        >
          <div className="flex items-center gap-3">
            <span
              className="flex h-14 w-14 shrink-0 items-center justify-center rounded-2xl"
              style={{ background: `${amwayDef.accent}26`, color: amwayDef.accent }}
            >
              {onboardingComplete ? <AmwayIcon className="h-6 w-6" aria-hidden /> : <Play className="h-6 w-6" aria-hidden fill="currentColor" />}
            </span>
            <div className="min-w-0 flex-1">
              <p className="text-xs font-bold uppercase tracking-wide text-amber-light">
                {onboardingComplete ? "Completed" : "Continue learning"}
              </p>
              <p className="truncate text-lg font-bold text-white">Amway Business Classroom</p>
              <p className="truncate text-xs text-slate-400">
                {onboardingComplete ? "All 5 sessions complete - revisit any session anytime." : currentSession?.title}
              </p>
            </div>
          </div>
          {!onboardingComplete && (
            <div className="space-y-1">
              <div className="h-1.5 overflow-hidden rounded-full bg-white/10">
                <div className="h-full rounded-full bg-amber" style={{ width: `${heroPct}%` }} />
              </div>
              <p className="text-right text-xs text-slate-400">{heroPct}%</p>
            </div>
          )}
        </Link>

        <CategoryRow title="Business academies" tiles={businessTiles} />
        <CategoryRow title="Income-producing skills" tiles={INCOME_SKILLS} />
        <CategoryRow title="Personal development" tiles={PERSONAL_DEVELOPMENT} />

        <div className="space-y-1.5">
          <p className="section-title">Training Library</p>
          {TRAINING_LIBRARY_LINKS.map((link) => (
            <Link key={link.href} href={link.href} className="card flex items-center gap-3 !py-3 transition active:scale-[0.98]">
              <link.icon className="h-4 w-4 shrink-0 text-amber-light" aria-hidden />
              <span className="min-w-0 flex-1 truncate text-sm font-medium text-white">{link.label}</span>
              <ChevronRight className="h-4 w-4 shrink-0 text-slate-500" aria-hidden />
            </Link>
          ))}
        </div>
      </main>
    </>
  );
}
