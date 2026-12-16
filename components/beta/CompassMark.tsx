// The Angle Team compass brand mark (private beta identity pivot) - one
// SVG, two variants. "mark" is the bare ring+needle for use on an
// existing dark surface (the beta header, the loading screen, the
// welcome screen); "tile" wraps it in the same rounded-square navy tile
// shape as the production icon-192.png/icon-512.png/apple-touch-icon.png
// (see public/beta/ for those rendered as real PNGs, kept separate and
// unreferenced until launch - this component is the single source of
// truth both were drawn from, so the two can never visually drift).
// Fixed gold/navy fill regardless of the active color theme - a brand
// mark, unlike the app's own themeable accent color.
export default function CompassMark({
  size = 28,
  variant = "mark",
  className,
}: {
  size?: number;
  variant?: "mark" | "tile";
  className?: string;
}) {
  const gradId = variant === "tile" ? "compass-gold-tile" : "compass-gold-mark";
  const bgId = "compass-bg-tile";

  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 200 200"
      className={className}
      role="img"
      aria-label="Angle Team"
    >
      <defs>
        <linearGradient id={gradId} x1="0" y1="0" x2="0" y2="200" gradientUnits="userSpaceOnUse">
          <stop offset="0" stopColor="#f6e2a8" />
          <stop offset="0.55" stopColor="#d4af37" />
          <stop offset="1" stopColor="#9a6b12" />
        </linearGradient>
        {variant === "tile" && (
          <linearGradient id={bgId} x1="0" y1="0" x2="200" y2="200" gradientUnits="userSpaceOnUse">
            <stop offset="0" stopColor="#0d1426" />
            <stop offset="1" stopColor="#080f1f" />
          </linearGradient>
        )}
      </defs>

      {variant === "tile" && <rect x="0" y="0" width="200" height="200" rx="44" fill={`url(#${bgId})`} />}

      <circle cx="100" cy="100" r="62" fill="none" stroke={`url(#${gradId})`} strokeWidth="7" />
      <g stroke={`url(#${gradId})`} strokeWidth="4" strokeLinecap="round">
        <line x1="100" y1="30" x2="100" y2="40" />
        <line x1="100" y1="160" x2="100" y2="170" />
        <line x1="30" y1="100" x2="40" y2="100" />
        <line x1="160" y1="100" x2="170" y2="100" />
      </g>
      <path d="M100 56 L116 100 L100 100 Z" fill={`url(#${gradId})`} />
      <path d="M100 56 L84 100 L100 100 Z" fill={`url(#${gradId})`} opacity="0.5" />
      <path d="M100 144 L116 100 L100 100 Z" fill="none" stroke={`url(#${gradId})`} strokeWidth="3" strokeLinejoin="round" />
      <path d="M100 144 L84 100 L100 100 Z" fill="none" stroke={`url(#${gradId})`} strokeWidth="3" strokeLinejoin="round" />
      <circle cx="100" cy="100" r="6" fill={`url(#${gradId})`} />
    </svg>
  );
}
