"use client";

import { useEffect, useState } from "react";
import Link from "next/link";
import { Briefcase, Settings, Plus, X, Star, ChevronUp, ChevronDown } from "lucide-react";
import { useAuth } from "@/components/AuthGate";
import { supabase } from "@/lib/supabaseClient";
import { BUSINESS_CATALOG, type BusinessKey, type BusinessDefinition } from "@/lib/constants";
import { BUSINESS_ICONS } from "@/components/beta/businessIcons";
import { getMonthStart } from "@/lib/dates";

type UserBusinessRow = {
  id: string;
  business_key: BusinessKey;
  display_order: number;
  is_primary: boolean;
};

// Private beta only (components/AuthGate.tsx: isBetaHomepage). Shared
// between the Home beta page (a short preview, showManage hidden) and
// /business (the full management experience) so "My Businesses" is one
// real feature instead of two copies that can drift apart.
export default function BusinessGrid({
  limit,
  showManage = true,
}: {
  limit?: number;
  showManage?: boolean;
}) {
  const { user, ownerId } = useAuth();
  const [rows, setRows] = useState<UserBusinessRow[] | null>(null);
  const [managing, setManaging] = useState(false);
  // Only Amway has a real data model behind it today - this is the one
  // live per-business statistic the catalog can honestly show (everyone
  // else stays "Coming soon" rather than a fabricated number). "Active"
  // mirrors the Candidate Roadmap's own definition (current_step >= 1,
  // not launched, not filtered out).
  const [activeCandidateCount, setActiveCandidateCount] = useState<number | null>(null);

  async function load() {
    const { data, error } = await supabase
      .from("user_businesses")
      .select("id,business_key,display_order,is_primary")
      .eq("user_id", user.id)
      .order("display_order", { ascending: true });

    if (error) {
      setRows([]);
      return;
    }

    // First-ever visit: nothing selected yet. Amway is the one business
    // that already has real functionality behind it, so it's the only
    // one seeded automatically - everything else is opt-in via Manage,
    // never auto-added.
    if ((data ?? []).length === 0) {
      const { data: seeded } = await supabase
        .from("user_businesses")
        .insert({ user_id: user.id, business_key: "amway", display_order: 0, is_primary: true })
        .select("id,business_key,display_order,is_primary")
        .single();
      setRows(seeded ? [seeded as UserBusinessRow] : []);
      return;
    }

    setRows(data as UserBusinessRow[]);
  }

  // Same subscribe-and-sync shape as the disabled block in
  // components/CallRatingPanel.tsx - load() reaches out to an external
  // system (Supabase) and sets state from the result.
  /* eslint-disable react-hooks/set-state-in-effect */
  useEffect(() => {
    load();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [user.id]);
  /* eslint-enable react-hooks/set-state-in-effect */

  useEffect(() => {
    supabase
      .from("candidates")
      .select("id", { count: "exact", head: true })
      .eq("user_id", ownerId)
      .eq("launched", false)
      .eq("filtered_out", false)
      .gte("current_step", 1)
      .then(({ count, error }) => {
        setActiveCandidateCount(error ? null : (count ?? 0));
      });
  }, [ownerId]);

  if (rows === null) {
    return <div className="beta-card h-24 animate-pulse" />;
  }

  const visible = typeof limit === "number" ? rows.slice(0, limit) : rows;

  return (
    <div className="space-y-2.5">
      <div className="flex items-center justify-between">
        <p className="beta-section-title flex items-center gap-1.5">
          <Briefcase className="h-4 w-4" aria-hidden />
          My Businesses
        </p>
        {showManage && (
          <button className="chip-btn flex items-center gap-1" onClick={() => setManaging(true)}>
            <Settings className="h-3.5 w-3.5" aria-hidden />
            Manage
          </button>
        )}
      </div>

      {visible.length === 0 ? (
        <Link href="/business" className="beta-card block text-center text-sm text-beta-text-muted">
          No businesses added yet — tap to add one.
        </Link>
      ) : visible.length === 1 ? (
        (() => {
          const def = BUSINESS_CATALOG.find((b) => b.key === visible[0].business_key);
          return def ? (
            <SingleBusinessCard row={visible[0]} def={def} activeCandidateCount={activeCandidateCount} />
          ) : null;
        })()
      ) : (
        <div className="grid grid-cols-2 gap-3">
          {visible.map((row) => {
            const def = BUSINESS_CATALOG.find((b) => b.key === row.business_key);
            if (!def) return null;
            const Icon = BUSINESS_ICONS[def.key];
            return (
              <Link
                key={row.id}
                href={`/business/${def.key}`}
                className="beta-card flex flex-col gap-2 !p-3 transition active:scale-[0.98]"
              >
                <div className="flex items-center justify-between">
                  <span
                    className="flex h-9 w-9 items-center justify-center rounded-full"
                    style={{ background: `${def.accent}22`, color: def.accent }}
                  >
                    <Icon className="h-4.5 w-4.5" aria-hidden />
                  </span>
                  {row.is_primary && <Star className="h-3.5 w-3.5 shrink-0 text-champagne" fill="currentColor" aria-hidden />}
                </div>
                <div>
                  <p className="text-sm font-semibold text-beta-text">{def.label}</p>
                  <p className="text-[11px]" style={{ color: def.builtOut ? def.accent : undefined }}>
                    {def.key === "amway" && activeCandidateCount !== null
                      ? `${activeCandidateCount} active candidate${activeCandidateCount === 1 ? "" : "s"}`
                      : def.builtOut
                        ? "Open dashboard"
                        : "Coming soon"}
                  </p>
                </div>
              </Link>
            );
          })}
        </div>
      )}

      <div className="flex items-center justify-between">
        {visible.length === 1 ? (
          <button
            type="button"
            onClick={() => setManaging(true)}
            className="flex items-center gap-1.5 text-xs font-medium text-champagne"
          >
            <Plus className="h-3.5 w-3.5" aria-hidden />
            Add a Business
          </button>
        ) : (
          <span />
        )}
        {typeof limit === "number" && rows.length > limit && (
          <Link href="/business" className="text-xs font-medium text-champagne">
            View all {rows.length} businesses →
          </Link>
        )}
      </div>

      {managing && (
        <ManageBusinessesSheet
          rows={rows}
          userId={user.id}
          onClose={() => setManaging(false)}
          onChange={(next) => setRows(next)}
        />
      )}
    </div>
  );
}

// One business, full width - room for real numbers instead of the
// cramped 2-col tile. Amway is the only business with any data model
// behind it today, so it's the only one that gets real metrics here;
// every other business stays an honest "Coming soon" even when it's
// the account's only one, never borrowing Amway's candidates/PV/launches.
function SingleBusinessCard({
  row,
  def,
  activeCandidateCount,
}: {
  row: UserBusinessRow;
  def: BusinessDefinition;
  activeCandidateCount: number | null;
}) {
  const { ownerId } = useAuth();
  const Icon = BUSINESS_ICONS[def.key];
  const [pv, setPv] = useState<number | null>(null);
  const [launches, setLaunches] = useState<number | null>(null);

  useEffect(() => {
    if (def.key !== "amway") return;
    const monthStart = getMonthStart();
    let cancelled = false;
    Promise.all([
      supabase.from("monthly_pv").select("pv").eq("user_id", ownerId).eq("period_start", monthStart).maybeSingle(),
      supabase
        .from("pipeline_periods")
        .select("launches")
        .eq("user_id", ownerId)
        .eq("period_type", "monthly")
        .eq("period_start", monthStart)
        .maybeSingle(),
    ]).then(([{ data: pvRow }, { data: periodRow }]) => {
      if (cancelled) return;
      setPv((pvRow as { pv: number } | null)?.pv ?? 0);
      setLaunches((periodRow as { launches: number } | null)?.launches ?? 0);
    });
    return () => {
      cancelled = true;
    };
  }, [def.key, ownerId]);

  return (
    <Link href={`/business/${def.key}`} className="beta-card-elevated flex flex-col gap-3 !p-4 transition active:scale-[0.98]">
      <div className="flex items-center gap-3">
        <span
          className="flex h-11 w-11 shrink-0 items-center justify-center rounded-full"
          style={{ background: `${def.accent}22`, color: def.accent }}
        >
          <Icon className="h-5 w-5" aria-hidden />
        </span>
        <div className="min-w-0 flex-1">
          <p className="text-base font-bold text-beta-text">{def.label}</p>
          <p className="text-xs text-beta-text-muted">{def.key === "amway" ? "Open dashboard" : "Coming soon"}</p>
        </div>
        {row.is_primary && <Star className="h-4 w-4 shrink-0 text-champagne" fill="currentColor" aria-hidden />}
      </div>
      {def.key === "amway" ? (
        <div className="grid grid-cols-3 gap-2.5">
          <MiniStat label="Active candidates" value={activeCandidateCount === null ? "—" : String(activeCandidateCount)} />
          <MiniStat label="PV this month" value={pv === null ? "—" : String(pv)} />
          <MiniStat label="Launches" value={launches === null ? "—" : String(launches)} />
        </div>
      ) : (
        <p className="text-sm text-beta-text-muted">This business&apos;s dashboard is coming soon — tap to see what&apos;s planned.</p>
      )}
    </Link>
  );
}

function MiniStat({ label, value }: { label: string; value: string }) {
  return (
    <div className="rounded-lg bg-beta-elevated px-2 py-2.5 text-center">
      <p className="text-[9px] uppercase tracking-wide text-beta-text-muted">{label}</p>
      <p className="text-sm font-bold text-beta-text">{value}</p>
    </div>
  );
}

function ManageBusinessesSheet({
  rows,
  userId,
  onClose,
  onChange,
}: {
  rows: UserBusinessRow[];
  userId: string;
  onClose: () => void;
  onChange: (rows: UserBusinessRow[]) => void;
}) {
  const [saving, setSaving] = useState<string | null>(null);
  const selectedKeys = new Set(rows.map((r) => r.business_key));

  async function addBusiness(key: BusinessKey) {
    setSaving(key);
    const { data, error } = await supabase
      .from("user_businesses")
      .insert({ user_id: userId, business_key: key, display_order: rows.length })
      .select("id,business_key,display_order,is_primary")
      .single();
    setSaving(null);
    if (!error && data) onChange([...rows, data as UserBusinessRow]);
  }

  async function removeBusiness(row: UserBusinessRow) {
    // Only ever deletes this one preference row - the business's own
    // data (candidates, pipeline periods, etc. for Amway) is untouched,
    // so removing it from the homepage can never lose anything.
    setSaving(row.id);
    const { error } = await supabase.from("user_businesses").delete().eq("id", row.id);
    setSaving(null);
    if (!error) onChange(rows.filter((r) => r.id !== row.id));
  }

  async function setPrimary(row: UserBusinessRow) {
    setSaving(row.id);
    await supabase.from("user_businesses").update({ is_primary: false }).eq("user_id", userId);
    const { error } = await supabase.from("user_businesses").update({ is_primary: true }).eq("id", row.id);
    setSaving(null);
    if (!error) onChange(rows.map((r) => ({ ...r, is_primary: r.id === row.id })));
  }

  function move(index: number, delta: number) {
    const target = index + delta;
    if (target < 0 || target >= rows.length) return;
    const next = rows.slice();
    [next[index], next[target]] = [next[target], next[index]];
    onChange(next);
    // Same "rewrite every display_order to its new index" approach as
    // Team Story's testimonial reorder - one update per row, safe to
    // re-run, no separate ordering table needed.
    next.forEach((r, i) => {
      supabase.from("user_businesses").update({ display_order: i }).eq("id", r.id);
    });
  }

  return (
    <div
      className="fixed inset-0 z-50 flex items-end justify-center bg-black/70 p-4 sm:items-center"
      style={{ paddingBottom: "calc(1rem + env(safe-area-inset-bottom))" }}
      onClick={onClose}
    >
      <div
        className="max-h-[85vh] w-full max-w-md space-y-3 overflow-y-auto rounded-[20px] bg-beta-elevated p-4"
        onClick={(e) => e.stopPropagation()}
      >
        <div className="flex items-center justify-between">
          <p className="beta-section-title">Manage Businesses</p>
          <button className="btn-icon !h-7 !w-7 text-sm" onClick={onClose} aria-label="Close">
            <X className="h-3.5 w-3.5" aria-hidden />
          </button>
        </div>

        <div className="space-y-1.5">
          {rows.map((row, i) => {
            const def = BUSINESS_CATALOG.find((b) => b.key === row.business_key);
            if (!def) return null;
            return (
              <div key={row.id} className="flex items-center gap-2 rounded-lg bg-beta-card px-2.5 py-2">
                <span className="h-2 w-2 shrink-0 rounded-full" style={{ background: def.accent }} />
                <span className="min-w-0 flex-1 text-sm text-beta-text">{def.label}</span>
                <button
                  className="btn-icon !h-7 !w-7 text-xs"
                  onClick={() => move(i, -1)}
                  disabled={i === 0}
                  aria-label={`Move ${def.label} up`}
                >
                  <ChevronUp className="h-3.5 w-3.5" aria-hidden />
                </button>
                <button
                  className="btn-icon !h-7 !w-7 text-xs"
                  onClick={() => move(i, 1)}
                  disabled={i === rows.length - 1}
                  aria-label={`Move ${def.label} down`}
                >
                  <ChevronDown className="h-3.5 w-3.5" aria-hidden />
                </button>
                <button
                  className={`btn-icon !h-7 !w-7 text-xs ${row.is_primary ? "text-champagne" : ""}`}
                  onClick={() => setPrimary(row)}
                  disabled={saving === row.id}
                  aria-label={row.is_primary ? `${def.label} is your primary business` : `Make ${def.label} primary`}
                >
                  <Star className="h-3.5 w-3.5" aria-hidden fill={row.is_primary ? "currentColor" : "none"} />
                </button>
                <button
                  className="btn-icon !h-7 !w-7 text-xs text-red-400"
                  onClick={() => removeBusiness(row)}
                  disabled={saving === row.id}
                  aria-label={`Remove ${def.label}`}
                >
                  <X className="h-3.5 w-3.5" aria-hidden />
                </button>
              </div>
            );
          })}
        </div>

        <p className="beta-section-title pt-1">Add a Business</p>
        <div className="grid grid-cols-2 gap-1.5">
          {BUSINESS_CATALOG.filter((b) => !selectedKeys.has(b.key)).map((b) => {
            const Icon = BUSINESS_ICONS[b.key];
            return (
              <button
                key={b.key}
                className="flex items-center gap-1.5 rounded-lg bg-beta-card px-2.5 py-2 text-left text-xs font-medium text-beta-text disabled:opacity-50"
                onClick={() => addBusiness(b.key)}
                disabled={saving === b.key}
              >
                <Icon className="h-3.5 w-3.5 shrink-0" style={{ color: b.accent }} aria-hidden />
                <span className="min-w-0 flex-1">{b.label}</span>
                <Plus className="ml-auto h-3 w-3 shrink-0 text-beta-text-muted" aria-hidden />
              </button>
            );
          })}
        </div>
      </div>
    </div>
  );
}
