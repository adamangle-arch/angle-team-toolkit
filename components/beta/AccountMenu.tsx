"use client";

import { useState } from "react";
import Link from "next/link";
import { User, Settings, Palette, Bell, LogOut } from "lucide-react";
import { useAuth } from "@/components/AuthGate";

const MENU_LINKS: { href: string; label: string; icon: typeof User }[] = [
  { href: "/profile", label: "My Profile", icon: User },
  { href: "/profile#account-settings", label: "Settings", icon: Settings },
  { href: "/profile#app-color", label: "Theme", icon: Palette },
  { href: "/notifications", label: "Notifications", icon: Bell },
];

// Private beta only - replaces the permanent My Profile/Sign Out buttons
// in the header with a single tap target, per the redesign spec. Settings
// and Theme deep-link into existing sections of the one real My Profile
// page (app/profile/page.tsx's "My Time Zone"/"App Color" cards each got
// an anchor id for this) rather than pointing at pages that don't exist.
export default function AccountMenu() {
  const { photoUrl, firstName, signOut } = useAuth();
  const [open, setOpen] = useState(false);

  return (
    <div className="relative shrink-0">
      <button
        type="button"
        onClick={() => setOpen((v) => !v)}
        aria-label="Account menu"
        aria-expanded={open}
        className="block h-9 w-9 shrink-0 overflow-hidden rounded-full ring-2 ring-amber transition active:scale-95"
      >
        {photoUrl ? (
          // eslint-disable-next-line @next/next/no-img-element
          <img src={photoUrl} alt="" className="h-full w-full object-cover" />
        ) : (
          <div className="flex h-full w-full items-center justify-center bg-navy text-xs font-bold text-white">
            {(firstName ?? "?").slice(0, 1).toUpperCase()}
          </div>
        )}
      </button>

      {open && (
        <>
          <div className="fixed inset-0 z-40" onClick={() => setOpen(false)} />
          <div className="absolute right-0 top-11 z-50 w-52 space-y-0.5 rounded-2xl border border-white/10 bg-navy-lighter p-1.5 shadow-xl">
            {MENU_LINKS.map((item) => (
              <Link
                key={item.href}
                href={item.href}
                onClick={() => setOpen(false)}
                className="flex items-center gap-2.5 rounded-xl px-3 py-2.5 text-sm font-medium text-white transition active:bg-white/5"
              >
                <item.icon className="h-4 w-4 shrink-0 text-amber-light" aria-hidden />
                {item.label}
              </Link>
            ))}
            <button
              type="button"
              onClick={() => {
                setOpen(false);
                signOut();
              }}
              className="flex w-full items-center gap-2.5 rounded-xl px-3 py-2.5 text-sm font-medium text-red-400 transition active:bg-white/5"
            >
              <LogOut className="h-4 w-4 shrink-0" aria-hidden />
              Sign Out
            </button>
          </div>
        </>
      )}
    </div>
  );
}
