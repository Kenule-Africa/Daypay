"use client";

import {
  BadgeCheck,
  Bell,
  ChevronRight,
  Clock,
  FileText,
  KeyRound,
  Landmark,
  LifeBuoy,
  LogOut,
  Scale,
  ScanFace,
  ShieldCheck,
  SlidersHorizontal,
  UserRound,
} from "lucide-react";
import Link from "next/link";
import { useAccount } from "@/components/account/account-context";
import { Avatar } from "@/components/account/avatar";
import { PageHeader } from "@/components/account/page-header";
import { useSignOut } from "@/components/account/use-sign-out";
import { CopyValue } from "@/components/ui/copy-value";
import { Notice } from "@/components/ui/notice";
import { Spinner } from "@/components/ui/spinner";
import { fullName } from "@/lib/account";
import type { AccountStatus } from "@/lib/contracts";
import { KYC_PATH } from "@/lib/kyc";
import { REGULATORY_DISCLOSURE_PATH, REGULATORY_DISCLOSURE_TITLE } from "@/lib/regulatory-disclosure";
import { cn } from "@/lib/utils";

/** A short identity status for the header and the verification row. */
function identity(status: AccountStatus): { label: string; className: string; icon: typeof BadgeCheck } {
  switch (status) {
    case "kyc_approved":
      return { label: "Verified", className: "bg-positive-soft text-positive", icon: BadgeCheck };
    case "kyc_pending":
      return { label: "In review", className: "bg-caution-soft text-caution", icon: Clock };
    case "kyc_rejected":
      return { label: "Action needed", className: "bg-danger-soft text-danger", icon: ScanFace };
    case "restricted":
    case "suspended":
    case "closed":
      return { label: "Restricted", className: "bg-danger-soft text-danger", icon: ScanFace };
    default:
      return { label: "Not verified", className: "bg-paper-2 text-ink-600", icon: ScanFace };
  }
}

type Row = { href: string; label: string; icon: typeof Bell; value?: string };

export function ProfileHub() {
  const { profile } = useAccount();
  const { signOut, pending, error } = useSignOut();
  const status = identity(profile.account_status);
  const StatusIcon = status.icon;

  const groups: { title: string; rows: Row[] }[] = [
    {
      title: "Account",
      rows: [
        { href: "/app/profile/details", label: "Personal information", icon: UserRound },
        { href: KYC_PATH, label: "Verify Your Identity", icon: ScanFace, value: status.label },
        { href: "/app/beneficiaries", label: "Bank accounts", icon: Landmark },
      ],
    },
    {
      title: "Settings",
      rows: [
        { href: "/app/security", label: "Security", icon: ShieldCheck },
        { href: "/app/profile/transaction-pin", label: "Transaction PIN", icon: KeyRound },
        { href: "/app/preferences", label: "Preferences", icon: SlidersHorizontal },
        { href: "/app/preferences#notifications", label: "Notification settings", icon: Bell },
      ],
    },
    {
      title: "Help",
      rows: [
        { href: "/app/support", label: "Customer support", icon: LifeBuoy },
      ],
    },
    {
      title: "Legal",
      rows: [
        { href: "/legal", label: "Legal documents", icon: FileText },
        { href: REGULATORY_DISCLOSURE_PATH, label: REGULATORY_DISCLOSURE_TITLE, icon: Scale },
      ],
    },
  ];

  return (
    <>
      <PageHeader title="Profile" back={{ href: "/app" }} />
      <div className="mx-auto grid max-w-2xl grid-cols-1 gap-5">
        <section aria-label="Your account" className="flex flex-col items-center pt-1 text-center sm:flex-row sm:gap-5 sm:text-left">
          <Avatar profile={profile} className="size-16 text-xl ring-4 ring-surface sm:size-[4.5rem]" />
          <div className="mt-3 w-full min-w-0 sm:mt-0 sm:w-auto">
            <h2 className="truncate font-display text-xl font-semibold tracking-tight text-ink-950 sm:text-2xl">{fullName(profile)}</h2>
            <p className="mt-0.5 flex min-w-0 items-center justify-center gap-0.5 text-sm text-ink-500 sm:justify-start">
              <span className="truncate">@{profile.username}</span>
              {profile.username && <CopyValue value={profile.username} label="username" className="-my-2 size-9" />}
            </p>
            <span className={cn("mt-2.5 inline-flex items-center gap-1.5 rounded-full px-2.5 py-1 text-xs font-semibold", status.className)}>
              <StatusIcon aria-hidden className="size-3.5" />
              {status.label}
            </span>
          </div>
        </section>

        {groups.map(group => (
          <section key={group.title} aria-labelledby={`profile-${group.title}`}>
            <h2 id={`profile-${group.title}`} className="mb-2 px-1 text-xs font-semibold uppercase tracking-[0.12em] text-ink-400">
              {group.title}
            </h2>
            <ul className="overflow-hidden rounded-feature bg-surface shadow-soft">
              {group.rows.map(({ href, label, icon: Icon, value }) => (
                <li key={href}>
                  <Link href={href} className="group flex min-h-14 items-center gap-3.5 px-4 py-3 transition-colors hover:bg-paper sm:px-5">
                    <span className="inline-flex size-9 shrink-0 items-center justify-center rounded-full bg-paper text-ink-600 transition-colors group-hover:bg-brand-50 group-hover:text-brand-600">
                      <Icon aria-hidden className="size-[1.1rem]" />
                    </span>
                    <span className="min-w-0 flex-1 truncate text-sm font-medium text-ink-900">{label}</span>
                    {value && <span className="min-w-0 max-w-[45%] truncate text-sm text-ink-500">{value}</span>}
                    <ChevronRight aria-hidden className="size-4 shrink-0 text-ink-300 transition-transform group-hover:translate-x-0.5" />
                  </Link>
                </li>
              ))}
            </ul>
          </section>
        ))}

        {error && <Notice tone="error">{error}</Notice>}
        <button
          type="button"
          onClick={signOut}
          disabled={pending}
          className="flex min-h-14 items-center justify-center gap-2 rounded-feature bg-surface text-sm font-semibold text-danger shadow-soft transition-colors hover:bg-danger-soft disabled:opacity-60"
        >
          {pending ? <Spinner /> : <LogOut aria-hidden className="size-[1.1rem]" />} Sign out
        </button>
      </div>
    </>
  );
}
