"use client";

import { useEffect } from "react";
import CompassMark from "@/components/beta/CompassMark";

// Shown once per device (localStorage, not server state - purely a
// presentational first-impression, never something that needs to sync
// across devices or be read back later) the first time the beta
// homepage loads. Doubles as the "initial loading" moment the compass
// identity pivot asked for, rather than a second separate splash -
// tapping anywhere dismisses it immediately, and it also auto-dismisses
// so it's never sticky if a tap doesn't register.
export default function BetaWelcomeOverlay({ onDismiss }: { onDismiss: () => void }) {
  useEffect(() => {
    const t = setTimeout(onDismiss, 2200);
    return () => clearTimeout(t);
  }, [onDismiss]);

  return (
    <div
      className="fixed inset-0 z-50 flex flex-col items-center justify-center gap-6 bg-beta-bg"
      onClick={onDismiss}
      role="button"
      aria-label="Continue"
    >
      <div className="animate-compass-settle">
        <CompassMark size={132} />
      </div>
      <div className="space-y-1.5 text-center">
        <p className="text-2xl font-semibold tracking-[0.06em] text-beta-text">Angle Team</p>
        <p className="text-sm font-medium text-champagne">Find Your Direction</p>
      </div>
    </div>
  );
}
