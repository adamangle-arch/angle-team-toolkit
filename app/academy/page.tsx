"use client";

import Link from "next/link";
import { GraduationCap, Library, Gamepad2, type LucideIcon } from "lucide-react";
import PageHeader from "@/components/PageHeader";

// Private beta only - reached from the beta BottomNav's "Academy" tab
// (components/BottomNav.tsx). A first-pass index into the existing
// education features, not a rebuild of any of them - every link below
// goes to the same page every account has always used.
const LINKS: { href: string; label: string; detail: string; icon: LucideIcon }[] = [
  {
    href: "/onboarding",
    label: "Business Classrooms",
    detail: "The 5-session onboarding path, resources and homework.",
    icon: GraduationCap,
  },
  {
    href: "/library",
    label: "Audio & Book Library",
    detail: "Every optional reading, audio and video resource.",
    icon: Library,
  },
  {
    href: "/games",
    label: "Games & Challenges",
    detail: "Skill-building games, unlocked by your Core Run streak.",
    icon: Gamepad2,
  },
];

export default function AcademyPage() {
  return (
    <>
      <PageHeader
        title={
          <span className="flex items-center gap-1.5">
            <GraduationCap className="h-5 w-5" aria-hidden />
            Academy
          </span>
        }
        subtitle="Business classrooms, skill development and personal growth."
      />
      <main className="page-main space-y-1.5">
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
