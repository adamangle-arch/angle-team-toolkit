import {
  Briefcase,
  FlaskConical,
  ShieldCheck,
  HeartPulse,
  Syringe,
  TrendingUp,
  Megaphone,
  Bot,
  Rocket,
  Laptop,
  type LucideIcon,
} from "lucide-react";
import type { BusinessKey } from "@/lib/constants";

// One icon per BUSINESS_CATALOG entry (lib/constants.ts) - shared by
// BusinessGrid, the business detail page, and the Academy page's
// Business Academies row, so a business's icon can never drift between
// the three places it shows up.
export const BUSINESS_ICONS: Record<BusinessKey, LucideIcon> = {
  amway: Briefcase,
  sovernt_bio: FlaskConical,
  life_insurance: ShieldCheck,
  vital_health: HeartPulse,
  peptide_co: Syringe,
  trading_education: TrendingUp,
  local_advertising: Megaphone,
  ai_automation: Bot,
  digital_marketing: Rocket,
  freelancing: Laptop,
};
