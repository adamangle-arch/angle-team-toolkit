"use client";

import Link from "next/link";
import { usePathname } from "next/navigation";
import {
  Home as HomeIcon,
  Diamond,
  Calendar as CalendarIcon,
  GraduationCap,
  Briefcase,
  Users as UsersIcon,
  type LucideIcon,
} from "lucide-react";
import { useAuth } from "./AuthGate";
import { minSessionFor } from "@/lib/onboarding-gate";

// Home is the landing screen (AuthGate sends first-open-of-the-session
// traffic straight here) and doubles as the hub for everything not on
// this bar (see app/home/page.tsx) - it owns the house icon, the
// unread-notifications badge, and the Core Run status dot (all three
// below). Pipeline, Core Run, and Leaderboard lost their own tabs once
// Home started leading with big cards for exactly those three - a
// second, smaller entry point to the same pages would've been
// redundant, so this bar is down to the three things that don't already
// have a home-page presence. Today keeps its own icon since it's still
// a normal tab, just no longer the entry point.
const NAV_ITEMS: { href: string; label: string; icon: LucideIcon }[] = [
  { href: "/home", label: "Home", icon: HomeIcon },
  { href: "/dashboard", label: "Today", icon: Diamond },
  { href: "/calendar", label: "Calendar", icon: CalendarIcon },
];

// Private beta only (see useAuth().isBetaHomepage) - the Phase 3 nav from
// the multi-business platform spec. "Team" links to /community rather
// than the existing /team page on purpose: /team is the pre-existing
// admin Members/Teams breakdown (a different, narrower thing) and stays
// exactly as it is for every account; /community is a new hub page so
// the two never collide.
const BETA_NAV_ITEMS: { href: string; label: string; icon: LucideIcon }[] = [
  { href: "/home", label: "Home", icon: HomeIcon },
  { href: "/academy", label: "Academy", icon: GraduationCap },
  { href: "/business", label: "Business", icon: Briefcase },
  { href: "/community", label: "Team", icon: UsersIcon },
  { href: "/calendar", label: "Calendar", icon: CalendarIcon },
];

// Everything reached through the Home hub, rather than its own bar tab -
// visiting any of these should still highlight Home as the active tab.
// Includes the three hero-card pages (Pipeline, Core Run, Leaderboard)
// on top of the grid tiles, now that none of them has its own tab.
const HOME_HUB_ROUTES = [
  "/goals",
  "/budget",
  "/contacts",
  "/volume",
  "/team",
  "/assistant",
  "/onboarding",
  "/library",
  "/games",
  "/badges",
  "/events",
  "/insights",
  "/stories",
  "/notifications",
  "/ideas",
  "/pipeline",
  "/streak",
  "/leaderboard",
  "/team-story",
];

// Beta-only equivalent of HOME_HUB_ROUTES above, split across the four
// non-Home beta tabs instead of all living under Home. A first pass at
// bucketing, not a final information architecture - see the Academy/
// Business/Community hub pages themselves for the full routing.
const BETA_ACADEMY_HUB_ROUTES = ["/onboarding", "/library", "/games", "/academy"];
const BETA_BUSINESS_HUB_ROUTES = ["/pipeline", "/contacts", "/volume", "/budget", "/goals", "/business"];
const BETA_COMMUNITY_HUB_ROUTES = [
  "/team",
  "/leaderboard",
  "/stories",
  "/team-story",
  "/badges",
  "/our-team",
  "/notifications",
  "/ideas",
  "/community",
];
const BETA_CALENDAR_HUB_ROUTES = ["/calendar", "/events"];
const BETA_HOME_HUB_ROUTES = ["/streak", "/assistant", "/insights"];

// Core Run's little status dot - done (green)/at-risk (red, pulses)/
// off-day (blue) are worth a glance from anywhere in the app; the
// ordinary "haven't logged today yet, still plenty of time" state isn't,
// so 'pending' (and null, before the first fetch resolves) renders
// nothing rather than a dot that's lit almost every morning. Lives on
// the Home tab now that Core Run doesn't have its own.
const CORE_RUN_DOT_STYLE: Record<string, string> = {
  done: "bg-emerald-400",
  off_day: "bg-sky-400",
  at_risk: "bg-red-500 animate-pulse",
};

// Beta-only: which hub routes count as "still on this tab" for each beta
// nav item, same idea as homeHubActive below but one bucket per tab
// instead of everything funneling into Home.
const BETA_HUB_ROUTES_BY_HREF: Record<string, string[]> = {
  "/home": BETA_HOME_HUB_ROUTES,
  "/academy": BETA_ACADEMY_HUB_ROUTES,
  "/business": BETA_BUSINESS_HUB_ROUTES,
  "/community": BETA_COMMUNITY_HUB_ROUTES,
  "/calendar": BETA_CALENDAR_HUB_ROUTES,
};

export default function BottomNav() {
  const pathname = usePathname();
  const { unlockedThrough, unreadNotificationCount, coreRunStatus, isBetaHomepage } = useAuth();
  const homeHubActive = HOME_HUB_ROUTES.some((r) => pathname?.startsWith(r));
  const navItems = isBetaHomepage ? BETA_NAV_ITEMS : NAV_ITEMS;
  const visibleItems = navItems.filter((item) => unlockedThrough >= minSessionFor(item.href));
  const coreRunDotClass = coreRunStatus ? CORE_RUN_DOT_STYLE[coreRunStatus] : undefined;

  return (
    <nav
      className="fixed inset-x-0 bottom-0 z-30 mx-auto w-full max-w-md"
      style={{
        background: "rgba(10,15,30,0.55)",
        backdropFilter: "blur(24px) saturate(180%)",
        WebkitBackdropFilter: "blur(24px) saturate(180%)",
        borderTop: "1px solid rgba(255,255,255,0.08)",
      }}
    >
      <div
        className="no-scrollbar flex items-center gap-1 overflow-x-auto px-1.5 py-1.5"
        style={{ paddingBottom: "calc(env(safe-area-inset-bottom) + 0.375rem)" }}
      >
        {visibleItems.map((item) => {
          const active = isBetaHomepage
            ? Boolean(pathname?.startsWith(item.href)) ||
              (BETA_HUB_ROUTES_BY_HREF[item.href] ?? []).some((r) => pathname?.startsWith(r))
            : Boolean(pathname?.startsWith(item.href)) || (item.href === "/home" && homeHubActive);
          return (
            <Link
              key={item.href}
              href={item.href}
              className={`flex min-w-[60px] flex-1 flex-col items-center gap-0.5 rounded-2xl py-2 text-[11px] font-medium transition-all duration-150 ${
                active ? (isBetaHomepage ? "text-champagne" : "text-amber-light") : "text-slate-400"
              }`}
              style={
                active
                  ? isBetaHomepage
                    // Fixed champagne gold regardless of the account's own
                    // theme choice - brand-consistent, like CompassMark -
                    // flatter than the glow below, matching the redesign
                    // mockups: a plain gold tint behind the active tab, no
                    // drop shadow.
                    ? { background: "rgb(230 190 101 / 0.14)" }
                    : { background: "rgba(245,158,11,0.14)", boxShadow: "0 0 16px -2px rgba(245,158,11,0.4)" }
                  : undefined
              }
            >
              <span className="relative flex h-5 w-5 items-center justify-center">
                <item.icon className="h-5 w-5" strokeWidth={2} aria-hidden />
                {item.href === "/home" && coreRunDotClass && (
                  <span
                    className={`absolute -bottom-0.5 -right-1 h-2.5 w-2.5 rounded-full border border-navy ${coreRunDotClass}`}
                    aria-label={`Core Run status: ${coreRunStatus?.replace("_", " ")}`}
                  />
                )}
                {item.href === "/home" && unreadNotificationCount > 0 && (
                  <span
                    className="absolute -right-2.5 -top-1.5 flex h-4 min-w-[16px] items-center justify-center rounded-full bg-red-500 px-1 text-[9px] font-bold leading-none text-paper"
                    aria-label={`${unreadNotificationCount} unread notification${unreadNotificationCount === 1 ? "" : "s"}`}
                  >
                    {unreadNotificationCount > 9 ? "9+" : unreadNotificationCount}
                  </span>
                )}
              </span>
              <span>{item.label}</span>
            </Link>
          );
        })}
      </div>
    </nav>
  );
}
