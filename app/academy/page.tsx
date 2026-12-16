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

type CourseTile = {
  label: string;
  icon: LucideIcon;
  href?: string;
  comingSoon?: boolean;
  from: string;
  to: string;
  cover?: string;
};

// Real course-cover photography, supplied by adamangle@icloud.com -
// keyed by a stable course key (a business's key, or an income-skill/
// personal-development tile's label) rather than inlined per-tile below,
// so swapping a cover later (or wiring this up to the Academy content-
// management admin interface planned for a future phase) is a one-line
// change here, not a restructure of the course lists themselves. Every
// course without an entry here keeps its gradient-plus-icon placeholder
// cover instead of a fabricated photo.
const COURSE_COVERS: Record<string, string> = {
  amway: "/beta/academy/featured-classroom.jpg",
  sovernt_bio: "/beta/academy/business-sovernt-bio.jpg",
  life_insurance: "/beta/academy/business-life-insurance.jpg",
  vital_health: "/beta/academy/business-vital-health.jpg",
  "Sales Mastery": "/beta/academy/skill-sales-mastery.jpg",
  "AI and Automation": "/beta/academy/skill-ai-automation.jpg",
  "Video Editing": "/beta/academy/skill-video-editing.jpg",
  "Health and Fitness": "/beta/academy/dev-health-fitness.jpg",
  "Public Speaking": "/beta/academy/dev-public-speaking.jpg",
};

// A rotating set of gradient pairs so every subject gets its own visual
// identity even with no licensed photography to drop in yet (the user
// chose to supply real course-cover images later rather than have
// original AI-illustrated art or plain placeholders generated here -
// these gradients are the placeholder "cover" until real photos arrive,
// structured so a photo can drop straight in as a background-image on
// CourseCover below without restructuring anything).
const PALETTE: { from: string; to: string }[] = [
  { from: "#818cf8", to: "#312e81" },
  { from: "#f472b6", to: "#831843" },
  { from: "#2dd4bf", to: "#134e4a" },
  { from: "#fb923c", to: "#7c2d12" },
  { from: "#38bdf8", to: "#0c4a6e" },
  { from: "#a78bfa", to: "#4c1d95" },
  { from: "#84cc16", to: "#365314" },
  { from: "#f59e0b", to: "#78350f" },
  { from: "#22d3ee", to: "#164e63" },
  { from: "#fb7185", to: "#881337" },
  { from: "#34d399", to: "#064e3b" },
  { from: "#60a5fa", to: "#1e3a8a" },
  { from: "#e879f9", to: "#701a75" },
];

// Neither of these rows has a real course backend yet (a future phase of
// the platform spec, not built in this pass) - every tile here is
// deliberately a "Coming soon" placeholder rather than invented course
// content, except Amway in BUSINESS_TILES below, which already has a
// real course (the 5-session onboarding classroom).
const INCOME_SKILLS: { label: string; icon: LucideIcon }[] = [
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

const PERSONAL_DEVELOPMENT: { label: string; icon: LucideIcon }[] = [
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

const TRAINING_LIBRARY_LINKS: { href: string; label: string; detail: string; icon: LucideIcon }[] = [
  { href: "/library", label: "Audio & Book Library", detail: "Success stories & recommended resources", icon: Library },
  { href: "/calendar", label: "Live Trainings", detail: "Zoom trainings, masterclasses & conferences", icon: CalendarDays },
  { href: "/games", label: "Games & Challenges", detail: "Practice skills, earn badges", icon: Gamepad2 },
];

function CourseCover({ tile }: { tile: CourseTile }) {
  const comingSoon = tile.comingSoon ?? true;
  const content = (
    <div
      className="relative flex h-24 w-40 shrink-0 flex-col justify-end overflow-hidden rounded-[18px] p-2.5"
      style={tile.cover ? undefined : { background: `linear-gradient(155deg, ${tile.from}, ${tile.to})` }}
    >
      {tile.cover ? (
        // eslint-disable-next-line @next/next/no-img-element
        <img src={tile.cover} alt="" className="absolute inset-0 h-full w-full object-cover" />
      ) : (
        <tile.icon className="absolute -right-2 -top-2 h-16 w-16 text-white/15" aria-hidden />
      )}
      <div className="absolute inset-0 bg-gradient-to-t from-black/75 via-black/10 to-transparent" />
      {comingSoon && <span className="beta-pill absolute right-2 top-2 !bg-black/40 !text-[9px] !text-white">Coming soon</span>}
      <p className="relative line-clamp-2 text-xs font-bold leading-tight text-white">{tile.label}</p>
    </div>
  );
  return tile.href ? (
    <Link href={tile.href} className="shrink-0 transition active:scale-[0.97]">
      {content}
    </Link>
  ) : (
    <div className="shrink-0">{content}</div>
  );
}

function CourseRow({ title, tiles }: { title: string; tiles: CourseTile[] }) {
  return (
    <div className="space-y-2">
      <p className="beta-section-title">{title}</p>
      <div className="no-scrollbar flex gap-3 overflow-x-auto pb-1">
        {tiles.map((tile) => (
          <CourseCover key={tile.label} tile={tile} />
        ))}
      </div>
    </div>
  );
}

export default function AcademyPage() {
  const { unlockedThrough, onboardingComplete } = useAuth();
  const AmwayIcon = BUSINESS_ICONS.amway;
  const sessionIndex = Math.min(Math.max(unlockedThrough, 1), ONBOARDING_SESSIONS.length) - 1;
  const currentSession = ONBOARDING_SESSIONS[sessionIndex];
  const sessionsDone = Math.min(Math.max(unlockedThrough - 1, 0), ONBOARDING_SESSIONS.length);
  const heroPct = Math.round((sessionsDone / ONBOARDING_SESSIONS.length) * 100);

  // "Prioritize available content" - the one real business (Amway) leads
  // its own row; every other business is genuinely not built out yet, so
  // it moves down into the Coming Soon collection with everything else,
  // instead of sitting in the same "available" row as real content.
  // Excludes Amway even though it's built out - it's already the
  // featured banner above, so repeating it here as a tile too would be
  // exactly the redundant repetition this redesign is trying to remove.
  // Once a second business is built out, it leads this row on its own.
  const availableBusinessTiles: CourseTile[] = BUSINESS_CATALOG.filter((b) => b.builtOut && b.key !== "amway").map((b, i) => ({
    label: b.label,
    icon: BUSINESS_ICONS[b.key],
    href: `/business/${b.key}`,
    comingSoon: false,
    from: PALETTE[i % PALETTE.length].from,
    to: PALETTE[i % PALETTE.length].to,
    cover: COURSE_COVERS[b.key],
  }));

  const comingSoonBusinessTiles: CourseTile[] = BUSINESS_CATALOG.filter((b) => !b.builtOut).map((b, i) => ({
    label: b.label,
    icon: BUSINESS_ICONS[b.key],
    href: `/business/${b.key}`,
    comingSoon: true,
    from: PALETTE[i % PALETTE.length].from,
    to: PALETTE[i % PALETTE.length].to,
    cover: COURSE_COVERS[b.key],
  }));

  const incomeSkillTiles: CourseTile[] = INCOME_SKILLS.map((t, i) => ({
    ...t,
    comingSoon: true,
    from: PALETTE[(i + 3) % PALETTE.length].from,
    to: PALETTE[(i + 3) % PALETTE.length].to,
    cover: COURSE_COVERS[t.label],
  }));

  const personalDevTiles: CourseTile[] = PERSONAL_DEVELOPMENT.map((t, i) => ({
    ...t,
    comingSoon: true,
    from: PALETTE[(i + 7) % PALETTE.length].from,
    to: PALETTE[(i + 7) % PALETTE.length].to,
    cover: COURSE_COVERS[t.label],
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
        {/* Featured training - the one real course today is the Amway
            onboarding classroom; everything else on this page is a
            clearly-labeled Coming Soon placeholder, not invented course
            content. Full-bleed 16:9 photo with a dark gradient so the
            title stays legible over any image. */}
        <Link
          href="/onboarding"
          className="relative block aspect-video w-full overflow-hidden rounded-[20px] transition active:scale-[0.98]"
        >
          {/* eslint-disable-next-line @next/next/no-img-element */}
          <img src={COURSE_COVERS.amway} alt="" className="absolute inset-0 h-full w-full object-cover" />
          <div className="absolute inset-0 bg-gradient-to-t from-black/85 via-black/20 to-transparent" />
          <div className="absolute left-4 right-4 top-3 flex items-center justify-between">
            <span className="beta-pill !bg-black/40 !text-champagne-light">
              {onboardingComplete ? "Completed" : "Featured training"}
            </span>
            <span className="flex h-9 w-9 items-center justify-center rounded-full bg-black/40 text-champagne-light">
              {onboardingComplete ? <AmwayIcon className="h-4 w-4" aria-hidden /> : <Play className="h-4 w-4" aria-hidden fill="currentColor" />}
            </span>
          </div>
          <div className="absolute inset-x-4 bottom-3 space-y-1.5">
            <p className="truncate text-xl font-bold text-white">Amway Business Classroom</p>
            <p className="truncate text-xs text-white/80">
              {onboardingComplete
                ? "All 5 sessions complete — revisit any session anytime."
                : `${currentSession?.title} · Session ${unlockedThrough} of ${ONBOARDING_SESSIONS.length}`}
            </p>
            {!onboardingComplete && (
              <div className="h-1.5 overflow-hidden rounded-full bg-white/20">
                <div className="h-full rounded-full bg-champagne" style={{ width: `${heroPct}%` }} />
              </div>
            )}
          </div>
        </Link>

        {availableBusinessTiles.length > 0 && <CourseRow title="Available now" tiles={availableBusinessTiles} />}

        {/* Real, immediately-accessible resources - promoted above the
            Coming Soon collections rather than buried under them. */}
        <div className="space-y-1.5">
          <p className="beta-section-title">Training Library</p>
          {TRAINING_LIBRARY_LINKS.map((link) => (
            <Link key={link.href} href={link.href} className="beta-card flex items-center gap-3 !py-3 transition active:scale-[0.98]">
              <span className="flex h-9 w-9 shrink-0 items-center justify-center rounded-full bg-champagne/12 text-champagne">
                <link.icon className="h-4 w-4" aria-hidden />
              </span>
              <span className="min-w-0 flex-1">
                <span className="block truncate text-sm font-semibold text-beta-text">{link.label}</span>
                <span className="block truncate text-xs text-beta-text-muted">{link.detail}</span>
              </span>
              <ChevronRight className="h-4 w-4 shrink-0 text-beta-text-muted" aria-hidden />
            </Link>
          ))}
        </div>

        {/* Coming Soon - every subject here is a clearly separate,
            clearly-labeled placeholder collection, kept below all real
            content per "prioritize available content". */}
        <div className="space-y-4 border-t border-white/5 pt-4">
          <div>
            <p className="text-base font-bold text-beta-text">Coming Soon</p>
            <p className="text-xs text-beta-text-muted">New business academies and skill tracks are in development.</p>
          </div>
          {comingSoonBusinessTiles.length > 0 && <CourseRow title="Business academies" tiles={comingSoonBusinessTiles} />}
          <CourseRow title="Income-producing skills" tiles={incomeSkillTiles} />
          <CourseRow title="Personal development" tiles={personalDevTiles} />
        </div>
      </main>
    </>
  );
}
