"use client";

import Link from "next/link";
import {
  Users,
  Trophy,
  Sparkles,
  Heart,
  Megaphone,
  Medal,
  Lightbulb,
  Bell,
  type LucideIcon,
} from "lucide-react";
import PageHeader from "@/components/PageHeader";

// Private beta only - reached from the beta BottomNav's "Team" tab
// (components/BottomNav.tsx, labeled "Team" but routed here rather than
// to the existing /team page - that page is the pre-existing admin
// Members/Teams breakdown, a different, narrower thing, and stays
// exactly as it is for every account). A first-pass index into the
// existing community features, not a rebuild of any of them.
const LINKS: { href: string; label: string; detail: string; icon: LucideIcon }[] = [
  { href: "/stories", label: "Community", detail: "Team Stories and who's active right now.", icon: Sparkles },
  { href: "/leaderboard", label: "Leaderboards", detail: "Every stage, every period, ranked.", icon: Trophy },
  { href: "/team-story", label: "Team Story", detail: "Testimonials and the story of this team.", icon: Heart },
  { href: "/team", label: "Team Structure", detail: "Members, teams and sponsorship.", icon: Users },
  { href: "/badges", label: "Badges", detail: "Every badge, earned and upcoming.", icon: Medal },
  { href: "/ideas", label: "Ideas & Questions", detail: "Suggest something or ask a question.", icon: Lightbulb },
  { href: "/notifications", label: "Notifications", detail: "Everything sent to you.", icon: Bell },
];

export default function CommunityPage() {
  return (
    <>
      <PageHeader
        title={
          <span className="flex items-center gap-1.5">
            <Users className="h-5 w-5" aria-hidden />
            Team
          </span>
        }
        subtitle="Community, recognition and mentorship."
      />
      <main className="page-main space-y-1.5">
        <div className="card flex items-center gap-2 !py-2.5 text-xs text-slate-400">
          <Megaphone className="h-3.5 w-3.5 shrink-0 text-amber-light" aria-hidden />
          Challenges show up here and on your Home Community Spotlight as they&apos;re created.
        </div>
        {LINKS.map((link) => (
          <Link key={link.href} href={link.href} className="card flex items-center gap-3 !py-3 transition active:scale-[0.98]">
            <link.icon className="h-4 w-4 shrink-0 text-amber-light" aria-hidden />
            <div className="min-w-0">
              <p className="truncate text-sm font-semibold text-white">{link.label}</p>
              <p className="truncate text-xs text-slate-400">{link.detail}</p>
            </div>
          </Link>
        ))}
      </main>
    </>
  );
}
