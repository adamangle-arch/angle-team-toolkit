"use client";

import Link from "next/link";
import { Search } from "lucide-react";
import { useAuth } from "./AuthGate";
import AccountMenu from "./beta/AccountMenu";

// Private beta only - the redesign spec explicitly calls out the
// permanent My Profile/Sign Out buttons and the oversized gradient
// search button as clutter to remove, plus asks for Angle Team branding
// and a trimmed header everywhere. Branching here (one component every
// page already calls) rather than forking PageHeader into two components
// keeps every page's header in sync automatically as this evolves,
// without touching anything a non-beta account sees - the branch below
// renders in place of a Boolean prop, not a separate code path pages
// have to opt into.
function BetaPageHeader({ title }: { title: React.ReactNode }) {
  return (
    <header className="app-header space-y-2.5">
      <div className="flex items-center justify-between gap-2">
        <div className="flex min-w-0 items-center gap-2">
          {/* eslint-disable-next-line @next/next/no-img-element */}
          <img src="/icon-192.png" alt="" className="h-7 w-7 shrink-0 rounded-lg" />
          <span className="truncate text-sm font-bold text-white">Angle Team</span>
        </div>
        <div className="flex shrink-0 items-center gap-2">
          <Link href="/search" aria-label="Search" className="btn-icon !h-9 !w-9">
            <Search className="h-4.5 w-4.5" aria-hidden />
          </Link>
          <AccountMenu />
        </div>
      </div>
      <h1 className="truncate text-2xl font-extrabold text-white">{title}</h1>
    </header>
  );
}

export default function PageHeader({
  title,
  subtitle,
}: {
  title: React.ReactNode;
  subtitle?: string;
}) {
  const { user, signOut, isBetaHomepage } = useAuth();

  if (isBetaHomepage) {
    return <BetaPageHeader title={title} />;
  }

  return (
    <header className="app-header flex items-center justify-between gap-2">
      <div>
        <h1 className="app-title">{title}</h1>
        {subtitle ? <p className="app-subtitle">{subtitle}</p> : null}
      </div>
      <div className="flex shrink-0 items-center gap-1.5">
        <Link
          href="/search"
          aria-label="Search"
          className="flex h-10 w-10 shrink-0 items-center justify-center rounded-full text-xl leading-none transition duration-150 active:scale-95"
          style={{
            background: "linear-gradient(135deg, var(--color-amber-light), var(--color-amber))",
            boxShadow: "0 6px 18px -6px rgb(var(--amber-rgb) / 0.65)",
          }}
        >
          <Search className="h-6 w-6 text-ink" strokeWidth={2.25} aria-hidden />
        </Link>
        <Link href="/profile" className="chip-btn">
          My Profile
        </Link>
        <button className="chip-btn" onClick={() => signOut()} title={user.email ?? undefined}>
          Sign Out
        </button>
      </div>
    </header>
  );
}
