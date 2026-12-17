"use client";

import Link from "next/link";
import {
  Briefcase,
  GitBranch,
  Contact,
  BarChart3,
  Wallet,
  Target,
  LineChart,
  type LucideIcon,
} from "lucide-react";
import PageHeader from "@/components/PageHeader";
import BusinessGrid from "@/components/beta/BusinessGrid";

// Private beta only - reached from the beta BottomNav's "Business" tab
// (components/BottomNav.tsx). Non-beta accounts never get a link here;
// the page still works if visited directly, but nothing in the app
// points a regular account at it.
const QUICK_LINKS: { href: string; label: string; icon: LucideIcon }[] = [
  { href: "/pipeline", label: "Pipeline & Candidates", icon: GitBranch },
  { href: "/contacts", label: "Contacts", icon: Contact },
  { href: "/volume", label: "PV, Ditto & Core 300", icon: BarChart3 },
  { href: "/budget", label: "Budget", icon: Wallet },
  { href: "/goals", label: "Goals", icon: Target },
  { href: "/insights", label: "Analytics", icon: LineChart },
];

export default function BusinessPage() {
  return (
    <>
      <PageHeader
        title={
          <span className="flex items-center gap-1.5">
            <Briefcase className="h-5 w-5" aria-hidden />
            Business
          </span>
        }
        subtitle="Every business you're building, in one place."
      />
      <main className="page-main">
        <BusinessGrid showManage />

        <div className="space-y-2">
          <p className="beta-section-title">Amway Quick Links</p>
          <div className="space-y-1.5">
            {QUICK_LINKS.map((link) => (
              <Link
                key={link.href}
                href={link.href}
                className="beta-card flex items-center gap-3 !py-3 transition active:scale-[0.98]"
              >
                <link.icon className="h-4 w-4 shrink-0 text-champagne" aria-hidden />
                <span className="text-sm font-medium text-beta-text">{link.label}</span>
              </Link>
            ))}
          </div>
        </div>
      </main>
    </>
  );
}
