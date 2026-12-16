"use client";

import { ArrowLeftRight, Globe, Headset, LogOut, UserRound, WalletMinimal } from "lucide-react";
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
import { UnicornIcon } from "@/components/icons/unicorn";
import { Notice } from "@/components/ui/notice";
import { Spinner } from "@/components/ui/spinner";
import { fullName } from "@/lib/account";
import { cn } from "@/lib/utils";

// Four destinations in the phone's floating bar, with Trade as its own round
// button beside it; the desktop sidebar lists all five. Every other screen
// belongs to one of them, so it stays highlighted while the customer is
// inside it. Notifications and support live in the headers (DEC-057).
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
  { href: "/app/global", label: "Global", icon: Globe },
  {
    href: "/app/profile",
    label: "Profile",
    icon: UserRound,
    also: ["/app/preferences", "/app/verification", "/app/security", "/app/support", "/app/notifications"],
  },
];

const trade = { href: "/app/trade", label: "Trade", icon: UnicornIcon };

// The screens the phone bar stays on. Every other screen is a step inside one of them, with
// its own back control in the shared header (PageHeader).
const TAB_ROOTS = new Set([...navigation.map(item => item.href), trade.href]);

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
        <div className="flex items-center pl-2">
          <Link href="/app" aria-label="DeyPay wallet" className="inline-flex rounded-lg">
            <BrandLogo className="h-7" label="" />
          </Link>
        </div>
        <nav aria-label="Account" className="mt-10">
          <ul className="grid grid-cols-1 gap-1">
            {[...navigation, trade].map(({ href, label, icon: Icon, ...item }) => {
              const active = isActive(pathname, { href, also: "also" in item ? item.also : undefined });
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

      {/* The wallet home's greeting bar, on every width. Every other screen shows the shared back-and-title header. */}
      {home && (
        <header data-home-bar className="sticky top-0 z-30 mx-auto flex w-full max-w-app items-center justify-between gap-3 bg-paper/85 px-4 pb-2.5 pt-[max(0.75rem,env(safe-area-inset-top))] backdrop-blur-xl sm:px-6 lg:px-8 lg:pt-6 print:hidden">
          <Link href="/app/profile" aria-label="Your profile" className="flex min-w-0 items-center gap-2.5 rounded-full pr-2">
            <Avatar profile={profile} className="size-9 shrink-0 text-xs" />
            <span className="truncate text-[0.9375rem] font-semibold text-ink-900">Hi, {profile.username}</span>
          </Link>
          <HeaderUtilities unread={unread} />
        </header>
      )}

      <main
        id="main"
        className={cn(
          "mx-auto w-full max-w-app px-4 sm:px-6 lg:px-8 lg:pb-14",
          home ? "pt-3 lg:pt-4" : "pt-0 lg:pt-2",
          tabs ? "pb-[calc(7rem+env(safe-area-inset-bottom))]" : "pb-[calc(2.5rem+env(safe-area-inset-bottom))]",
        )}
      >
        {children}
      </main>

      <NotificationToasts />

      {/* Phone bar: a floating pill of four destinations and the round Trade button. */}
      {tabs && <PhoneBar pathname={pathname} />}
    </div>
  );
}

/** Notifications and support, at the right of every header. */
export function HeaderUtilities({ unread = null, className }: { unread?: number | null; className?: string }) {
  return (
    <div className={cn("flex shrink-0 items-center", className)}>
      <NotificationBell initial={unread} />
      <Link
        href="/app/support"
        aria-label="Support"
        className="inline-flex size-10 items-center justify-center rounded-full text-ink-700 transition-colors hover:bg-paper-2"
      >
        <Headset aria-hidden className="size-5" />
      </Link>
    </div>
  );
}

/**
 * The phone's floating navigation: the active destination widens to show
 * its label on a contrasting pill, the others show their icon only (each
 * keeps its accessible name). Trade sits apart in DeyPay purple. Fits 320px
 * and clears the home indicator (DEC-057).
 */
function PhoneBar({ pathname }: { pathname: string }) {
  const tradeActive = isActive(pathname, trade);
  return (
    <nav
      aria-label="Account"
      data-phone-bar
      className="pointer-events-none fixed inset-x-0 bottom-0 z-30 flex justify-center px-2.5 pb-[max(0.75rem,env(safe-area-inset-bottom))] sm:px-3 lg:hidden print:hidden"
    >
      <div className="pointer-events-auto flex w-full max-w-[25rem] items-center gap-1.5 sm:gap-2">
        <ul className="flex h-[3.25rem] min-w-0 flex-1 items-center gap-0.5 rounded-full bg-surface/95 p-1 shadow-[0_12px_36px_-14px_rgb(18_16_25/0.35),0_2px_6px_-2px_rgb(18_16_25/0.08)] backdrop-blur-xl min-[360px]:h-[3.5rem] min-[360px]:p-1.5">
          {navigation.map(({ href, label, icon: Icon, also }) => {
            const active = isActive(pathname, { href, also });
            return (
              <li key={href} className={cn("flex min-w-0 justify-center", active ? "flex-1 min-[360px]:flex-[2.6]" : "w-[2.625rem] flex-none min-[360px]:flex-1")}>
                <Link
                  href={href}
                  aria-label={label}
                  aria-current={active ? "page" : undefined}
                  className={cn(
                    "flex h-11 min-w-0 items-center justify-center gap-1 rounded-full transition-[background-color,color] duration-300 ease-out-expo",
                    active ? "w-full bg-paper-2 px-1.5 text-ink-950 min-[360px]:px-2.5" : "w-[2.625rem] text-ink-700 hover:text-ink-950",
                  )}
                >
                  <Icon aria-hidden className="size-[1.15rem] shrink-0" strokeWidth={active ? 2.1 : 1.9} />
                  {active && <span className="truncate text-xs font-semibold min-[360px]:text-[0.8125rem]">{label}</span>}
                </Link>
              </li>
            );
          })}
        </ul>
        <Link
          href={trade.href}
          aria-label="Trade"
          aria-current={tradeActive ? "page" : undefined}
          className={cn(
            "inline-flex size-[3.25rem] shrink-0 items-center justify-center rounded-full bg-brand-500 text-white shadow-glow transition-transform duration-200 active:scale-95 min-[360px]:size-[3.5rem]",
            tradeActive && "bg-brand-700",
          )}
        >
          <UnicornIcon className="size-6 min-[360px]:size-7" />
        </Link>
      </div>
    </nav>
  );
}
