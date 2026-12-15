"use client";

import { ArrowLeftRight, CandlestickChart, Headset, LogOut, UserRound, WalletMinimal } from "lucide-react";
import Link from "next/link";
import { usePathname } from "next/navigation";
import * as React from "react";
import { useAccount } from "@/components/account/account-context";
import { Avatar } from "@/components/account/avatar";
import { useTrackNavigation } from "@/components/account/back-button";
import { NotificationBell } from "@/components/account/notifications";
import { NotificationToasts } from "@/components/account/notification-toasts";
import { useSignOut } from "@/components/account/use-sign-out";
import { BrandLogo } from "@/components/brand/logo";
import { Notice } from "@/components/ui/notice";
import { Spinner } from "@/components/ui/spinner";
import { fullName } from "@/lib/account";
import { cn } from "@/lib/utils";

// Four destinations on every device. Every other screen belongs to one of them, so it stays
// highlighted while the customer is inside it. Notifications live in the header bell.
const navigation = [
  {
    href: "/app",
    label: "Wallet",
    icon: WalletMinimal,
    also: ["/app/wallets", "/app/deposits", "/app/withdraw", "/app/withdrawals", "/app/activity", "/app/setup"],
  },
  {
    href: "/app/payments",
    label: "Payments",
    icon: ArrowLeftRight,
    also: [
      "/app/add-money",
      "/app/convert",
      "/app/cash-out",
      "/app/pay-anyone",
      "/app/beneficiaries",
      "/app/requests",
      "/app/receive",
      "/app/scan",
      "/app/orders",
    ],
  },
  { href: "/app/trade", label: "Trade", icon: CandlestickChart },
  {
    href: "/app/profile",
    label: "Profile",
    icon: UserRound,
    also: ["/app/preferences", "/app/verification", "/app/security", "/app/support"],
  },
];

// The screens the phone tab bar stays on. Every other screen is a step inside one of them, with
// its own back control in the shared header (PageHeader).
const TAB_ROOTS = new Set(navigation.map(item => item.href));

const within = (pathname: string, base: string) => pathname === base || pathname.startsWith(`${base}/`);

function isActive(pathname: string, item: { href: string; also?: string[] }) {
  const own = item.href === "/app" ? pathname === "/app" : within(pathname, item.href);
  return own || (item.also ?? []).some(base => within(pathname, base));
}

export function AccountShell({ children, unread }: { children: React.ReactNode; unread: number | null }) {
  const pathname = usePathname();
  const { profile } = useAccount();
  const { signOut, pending, error } = useSignOut();
  useTrackNavigation();
  const home = pathname === "/app";
  const tabs = TAB_ROOTS.has(pathname);

  // A page restored from the back/forward cache must be re-validated by the
  // server, so a signed-out or revoked session never shows private content.
  React.useEffect(() => {
    const onShow = (event: PageTransitionEvent) => {
      if (event.persisted) window.location.reload();
    };
    window.addEventListener("pageshow", onShow);
    return () => window.removeEventListener("pageshow", onShow);
  }, []);

  return (
    <div className="min-h-dvh lg:pl-[16.5rem] print:pl-0">
      {/* Desktop navigation */}
      <aside className="fixed inset-y-0 left-0 z-30 hidden w-[16.5rem] flex-col bg-surface px-4 pb-4 pt-6 shadow-[1px_0_0_rgb(18_16_25/0.05)] lg:flex print:hidden">
        <div className="flex items-center justify-between gap-2 pl-2">
          <Link href="/app" aria-label="DeyPay wallet" className="inline-flex rounded-lg">
            <BrandLogo className="h-7" label="" />
          </Link>
          <NotificationBell initial={unread} />
        </div>
        <nav aria-label="Account" className="mt-10">
          <ul className="grid grid-cols-1 gap-1">
            {navigation.map(({ href, label, icon: Icon, also }) => {
              const active = isActive(pathname, { href, also });
              return (
                <li key={href}>
                  <Link
                    href={href}
                    aria-current={active ? "page" : undefined}
                    className={cn(
                      "group flex h-11 items-center gap-3 rounded-control px-3 text-sm font-medium transition-colors duration-200",
                      active ? "bg-brand-50 text-brand-700" : "text-ink-600 hover:bg-paper hover:text-ink-900",
                    )}
                  >
                    <Icon
                      aria-hidden
                      strokeWidth={active ? 2.2 : 1.9}
                      className={cn("size-[1.2rem]", active ? "text-brand-600" : "text-ink-400 group-hover:text-ink-700")}
                    />
                    {label}
                  </Link>
                </li>
              );
            })}
          </ul>
        </nav>
        <div className="mt-auto">
          {error && (
            <Notice tone="error" className="mb-3 text-[0.8125rem]">
              {error}
            </Notice>
          )}
          <div className="flex items-center gap-3 rounded-panel bg-paper p-2.5">
            <Link href="/app/profile" className="flex min-w-0 flex-1 items-center gap-3 rounded-control" aria-label="Your profile">
              <Avatar profile={profile} className="size-10 text-sm" />
              <span className="min-w-0">
                <span className="block truncate text-sm font-semibold text-ink-900">{fullName(profile)}</span>
                <span className="block truncate text-xs text-ink-500">{`@${profile.username}`}</span>
              </span>
            </Link>
            <button
              type="button"
              onClick={signOut}
              disabled={pending}
              aria-label="Sign out"
              className="inline-flex size-9 shrink-0 items-center justify-center rounded-[0.6rem] text-ink-500 transition-colors hover:bg-paper-3 hover:text-ink-900 disabled:opacity-60"
            >
              {pending ? <Spinner /> : <LogOut aria-hidden className="size-[1.05rem]" />}
            </button>
          </div>
        </div>
      </aside>

      {/* Phone top bar: the wallet home only. Every other screen shows the shared back-and-title header. */}
      {home && (
        <header data-home-bar className="sticky top-0 z-30 flex items-center justify-between gap-3 bg-paper/85 px-4 pb-2.5 pt-[max(0.75rem,env(safe-area-inset-top))] backdrop-blur-xl lg:hidden print:hidden">
          <Link href="/app/profile" aria-label="Your profile" className="flex min-w-0 items-center gap-2.5 rounded-full pr-2">
            <Avatar profile={profile} className="size-9 shrink-0 text-xs" />
            <span className="truncate text-[0.9375rem] font-semibold text-ink-900">Hi, {profile.username}</span>
          </Link>
          <div className="flex shrink-0 items-center">
            <NotificationBell initial={unread} />
            <Link
              href="/app/support"
              aria-label="Support"
              className="inline-flex size-10 items-center justify-center rounded-full text-ink-700 transition-colors hover:bg-paper-2"
            >
              <Headset aria-hidden className="size-5" />
            </Link>
          </div>
        </header>
      )}

      <main
        id="main"
        className={cn(
          "mx-auto w-full max-w-app px-4 sm:px-6 lg:px-8 lg:pb-14",
          home ? "pt-3 lg:pt-10" : "pt-0 lg:pt-2",
          tabs ? "pb-[calc(6.5rem+env(safe-area-inset-bottom))]" : "pb-[calc(2.5rem+env(safe-area-inset-bottom))]",
        )}
      >
        {children}
      </main>

      <NotificationToasts />

      {/* Phone tab bar: on the four destinations; steps inside them use the header's back control. */}
      {tabs && (
        <nav
          aria-label="Account"
          className="fixed inset-x-0 bottom-0 z-30 bg-surface/92 pb-[env(safe-area-inset-bottom)] shadow-[0_-1px_0_rgb(18_16_25/0.06),0_-12px_30px_-20px_rgb(18_16_25/0.25)] backdrop-blur-xl lg:hidden print:hidden"
        >
          <ul className="mx-auto grid max-w-md grid-cols-4 px-2">
            {navigation.map(({ href, label, icon: Icon, also }) => {
              const active = isActive(pathname, { href, also });
              return (
                <li key={href}>
                  <Link
                    href={href}
                    aria-current={active ? "page" : undefined}
                    className={cn(
                      "flex min-h-16 flex-col items-center justify-center gap-1 whitespace-nowrap text-[0.6875rem] font-medium transition-colors duration-200",
                      active ? "text-brand-600" : "text-ink-500 hover:text-ink-800",
                    )}
                  >
                    <span
                      className={cn(
                        "inline-flex h-8 w-14 items-center justify-center rounded-full transition-colors duration-300",
                        active && "bg-brand-50",
                      )}
                    >
                      <Icon aria-hidden strokeWidth={active ? 2.2 : 1.9} className="size-[1.3rem]" />
                    </span>
                    {label}
                  </Link>
                </li>
              );
            })}
          </ul>
        </nav>
      )}
    </div>
  );
}
