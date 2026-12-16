"use client";

import {
  Activity,
  BadgeCheck,
  Bell,
  BellRing,
  BookOpenCheck,
  CircleDollarSign,
  ClipboardCheck,
  FileSearch,
  Gauge,
  KeyRound,
  Landmark,
  LifeBuoy,
  LogOut,
  Mail,
  Menu,
  OctagonPause,
  Scale,
  ServerCog,
  Settings,
  ShieldAlert,
  ShieldCheck,
  Users,
  X,
} from "lucide-react";
import Link from "next/link";
import { usePathname } from "next/navigation";
import * as React from "react";
import { NotificationBell } from "@/components/admin/notification-centre";
import { StepUpProvider } from "@/components/admin/step-up";
import { BrandLogo } from "@/components/brand/logo";
import { Button } from "@/components/ui/button";
import { Notice } from "@/components/ui/notice";
import { AppLoader } from "@/components/brand/app-loader";
import { Spinner } from "@/components/ui/spinner";
import { adminRequest, leaveConsole, type AdminMe } from "@/lib/admin-api";
import { cn } from "@/lib/utils";

const AdminContext = React.createContext<AdminMe | null>(null);

export function useAdmin(): AdminMe {
  const me = React.useContext(AdminContext);
  if (!me) throw new Error("useAdmin outside the console");
  return me;
}

export function useCan(...permissions: string[]): boolean {
  const me = useAdmin();
  return permissions.some(p => me.permissions.includes(p));
}

// Each section appears only for administrators holding one of its
// permissions; the API enforces the same permissions independently.
const navigation = [
  { href: "/admin", label: "Overview", icon: Gauge, any: ["DASHBOARD_VIEW"] },
  { href: "/admin/inbox", label: "Notifications", icon: Bell, any: ["DASHBOARD_VIEW"] },
  { href: "/admin/approvals", label: "Approvals", icon: ClipboardCheck, any: ["DASHBOARD_VIEW"] },
  { href: "/admin/customers", label: "Customers", icon: Users, any: ["CUSTOMER_VIEW"] },
  { href: "/admin/kyc", label: "Identity review", icon: BadgeCheck, any: ["KYC_REVIEW_VIEW"] },
  { href: "/admin/transactions", label: "Transactions", icon: Activity, any: ["TRANSACTION_VIEW"] },
  { href: "/admin/operations", label: "Deposits & payouts", icon: Landmark, any: ["TRANSACTION_VIEW"] },
  { href: "/admin/ledger", label: "Ledger", icon: BookOpenCheck, any: ["LEDGER_VIEW"] },
  { href: "/admin/reconciliation", label: "Reconciliation", icon: Scale, any: ["RECONCILIATION_OPERATE", "LEDGER_VIEW"] },
  { href: "/admin/treasury", label: "Treasury & revenue", icon: CircleDollarSign, any: ["TREASURY_VIEW", "REVENUE_VIEW"] },
  { href: "/admin/providers", label: "Providers & jobs", icon: ServerCog, any: ["PROVIDER_OPERATIONS_VIEW"] },
  { href: "/admin/notifications", label: "Email delivery", icon: Mail, any: ["NOTIFICATION_VIEW"] },
  { href: "/admin/support", label: "Support", icon: LifeBuoy, any: ["SUPPORT_CASE_VIEW"] },
  { href: "/admin/risk-cases", label: "Risk cases", icon: ShieldAlert, any: ["RISK_CASE_VIEW"] },
  { href: "/admin/administrators", label: "Administrators", icon: KeyRound, any: ["ADMIN_DIRECTORY_VIEW"] },
  { href: "/admin/access-reviews", label: "Access reviews", icon: ClipboardCheck, any: ["ADMIN_DIRECTORY_VIEW"] },
  { href: "/admin/audit", label: "Audit log", icon: FileSearch, any: ["AUDIT_VIEW"] },
  { href: "/admin/emergency", label: "Emergency controls", icon: OctagonPause, any: ["EMERGENCY_SUSPEND", "EMERGENCY_RESTORE", "CONFIGURATION_VIEW"] },
  { href: "/admin/alert-settings", label: "Alert settings", icon: BellRing, any: ["DASHBOARD_VIEW"] },
  { href: "/admin/settings", label: "Your security", icon: Settings, any: [] as string[] },
];

const DESKTOP = "(min-width: 1024px)";
const subscribeDesktop = (change: () => void) => {
  const query = window.matchMedia(DESKTOP);
  query.addEventListener("change", change);
  return () => query.removeEventListener("change", change);
};
/** One bell is mounted (and polls) at a time: in the phone header or above desktop content. */
function useDesktop(): boolean | null {
  return React.useSyncExternalStore<boolean | null>(subscribeDesktop, () => window.matchMedia(DESKTOP).matches, () => null);
}

const within = (pathname: string, href: string) =>
  href === "/admin" ? pathname === "/admin" : pathname === href || pathname.startsWith(`${href}/`);

function Nav({ me, pathname, onNavigate }: { me: AdminMe; pathname: string; onNavigate?: () => void }) {
  const items = navigation.filter(item => item.any.length === 0 || item.any.some(p => me.permissions.includes(p)));
  return (
    <nav aria-label="Administration">
      <ul className="grid gap-0.5">
        {items.map(({ href, label, icon: Icon }) => {
          const active = within(pathname, href);
          return (
            <li key={href}>
              <Link
                href={href}
                onClick={onNavigate}
                aria-current={active ? "page" : undefined}
                className={cn(
                  "flex items-center gap-3 rounded-control px-3 py-2.5 text-[0.9375rem] transition-colors",
                  active ? "bg-white/[0.09] text-white" : "text-ink-300 hover:bg-white/[0.05] hover:text-white",
                )}
              >
                <Icon aria-hidden className={cn("size-[1.1rem]", active ? "text-brand-300" : "text-ink-400")} />
                {label}
              </Link>
            </li>
          );
        })}
      </ul>
    </nav>
  );
}

function Identity({ me, onSignOut, pending }: { me: AdminMe; onSignOut: () => void; pending: boolean }) {
  return (
    <div className="flex items-center gap-3 rounded-panel bg-white/[0.05] p-3">
      <span className="inline-flex size-9 shrink-0 items-center justify-center rounded-full bg-brand-500/25 text-brand-200">
        <ShieldCheck aria-hidden className="size-[1.1rem]" />
      </span>
      <div className="min-w-0 flex-1">
        <p className="truncate text-sm font-medium text-white">{me.display_name}</p>
        <p className="truncate text-xs text-ink-400">{me.roles.map(r => r.replace(/_/g, " ").toLowerCase()).join(", ")}</p>
      </div>
      <button
        type="button"
        onClick={onSignOut}
        disabled={pending}
        aria-label="Sign out"
        className="inline-flex size-9 items-center justify-center rounded-[0.6rem] text-ink-300 transition-colors hover:bg-white/10 hover:text-white disabled:opacity-60"
      >
        {pending ? <Spinner /> : <LogOut aria-hidden className="size-[1.1rem]" />}
      </button>
    </div>
  );
}

type Loaded = { state: "loading" } | { state: "unavailable"; message: string } | { state: "ready"; me: AdminMe };

/**
 * The console loads the signed-in administrator from the API on every visit
 * (401 returns to sign-in). Navigation reflects the administrator's own
 * permissions; every action is authorized again by the API.
 */
export function ConsoleShell({ children }: { children: React.ReactNode }) {
  const pathname = usePathname();
  const [loaded, setLoaded] = React.useState<Loaded>({ state: "loading" });
  const [menu, setMenu] = React.useState(false);
  const [signingOut, setSigningOut] = React.useState(false);
  const desktop = useDesktop();

  React.useEffect(() => {
    let live = true;
    adminRequest<AdminMe>("/api/v1/admin/me").then(result => {
      if (!live) return;
      if (result.ok) setLoaded({ state: "ready", me: result.data });
      else if (result.status !== 401) setLoaded({ state: "unavailable", message: result.message });
    });
    const onShow = (event: PageTransitionEvent) => event.persisted && window.location.reload();
    window.addEventListener("pageshow", onShow);
    return () => {
      live = false;
      window.removeEventListener("pageshow", onShow);
    };
  }, []);

  async function signOut() {
    setSigningOut(true);
    await adminRequest("/api/v1/admin/auth/sign-out", { method: "POST", auth: true });
    leaveConsole("signed_out");
  }

  if (loaded.state === "loading") {
    return <AppLoader label="Checking your session" />;
  }
  if (loaded.state === "unavailable") {
    return (
      <main className="mx-auto flex min-h-dvh max-w-form flex-col justify-center gap-4 px-5">
        <Notice tone="error" title="The console is unavailable">
          {loaded.message}
        </Notice>
        <Button variant="quiet" onClick={() => window.location.reload()}>
          Try again
        </Button>
      </main>
    );
  }
  const { me } = loaded;
  return (
    <AdminContext.Provider value={me}>
      <StepUpProvider>
        <div className="min-h-dvh lg:pl-[17.5rem]">
          <aside className="fixed inset-y-3 left-3 z-30 hidden w-64 flex-col rounded-hero bg-ink-950 p-4 text-paper shadow-pop lg:flex">
            <Link href="/admin" className="flex items-center gap-2 px-2 py-1" aria-label="Administration overview">
              <BrandLogo surface="dark" className="h-6" label="" />
              <span className="rounded-full bg-white/10 px-2 py-0.5 text-[0.6875rem] font-semibold uppercase tracking-wider text-brand-200">
                Admin
              </span>
            </Link>
            <div className="mt-6 min-h-0 flex-1 overflow-y-auto pr-1">
              <Nav me={me} pathname={pathname} />
            </div>
            <div className="mt-4">
              <Identity me={me} onSignOut={signOut} pending={signingOut} />
            </div>
          </aside>

          <header className="sticky top-0 z-30 flex items-center justify-between bg-paper/90 px-4 pb-3 pt-[max(0.75rem,env(safe-area-inset-top))] backdrop-blur-xl lg:hidden">
            <Link href="/admin" className="flex items-center gap-2" aria-label="Administration overview">
              <BrandLogo className="h-6" label="" />
              <span className="rounded-full bg-ink-900 px-2 py-0.5 text-[0.6875rem] font-semibold uppercase tracking-wider text-paper">
                Admin
              </span>
            </Link>
            <div className="flex items-center gap-1">
              {desktop === false && <NotificationBell />}
              <Button variant="quiet" size="icon" aria-label={menu ? "Close menu" : "Open menu"} aria-expanded={menu} onClick={() => setMenu(v => !v)}>
                {menu ? <X aria-hidden /> : <Menu aria-hidden />}
              </Button>
            </div>
          </header>
          {menu && (
            <div className="fixed inset-x-0 bottom-0 top-[3.75rem] z-30 overflow-y-auto bg-ink-950 p-4 text-paper lg:hidden">
              <Nav me={me} pathname={pathname} onNavigate={() => setMenu(false)} />
              <div className="mt-4">
                <Identity me={me} onSignOut={signOut} pending={signingOut} />
              </div>
            </div>
          )}

          <main id="main" className="mx-auto w-full max-w-site px-4 pb-20 pt-4 sm:px-6 lg:px-10 lg:pt-4">
            <div className="mb-2 hidden min-h-10 justify-end lg:flex">{desktop === true && <NotificationBell />}</div>
            {children}
          </main>
        </div>
      </StepUpProvider>
    </AdminContext.Provider>
  );
}

export function AdminPage({
  title,
  description,
  actions,
  children,
}: {
  title: string;
  description?: React.ReactNode;
  actions?: React.ReactNode;
  children: React.ReactNode;
}) {
  return (
    <div className="animate-rise">
      <header className="mb-6 flex flex-wrap items-end justify-between gap-4 lg:mb-8">
        <div className="min-w-0">
          <h1 className="font-display text-2xl font-semibold leading-tight text-ink-950 sm:text-3xl">{title}</h1>
          {description && <p className="mt-2 max-w-3xl text-[0.9375rem] leading-relaxed text-ink-500">{description}</p>}
        </div>
        {actions}
      </header>
      <div className="grid gap-6">{children}</div>
    </div>
  );
}

export function Panel({
  title,
  description,
  children,
  className,
}: {
  title?: string;
  description?: React.ReactNode;
  children: React.ReactNode;
  className?: string;
}) {
  return (
    <section className={cn("min-w-0 rounded-feature bg-surface p-4 shadow-soft sm:p-6", className)}>
      {title && <h2 className="font-display text-lg font-semibold text-ink-900">{title}</h2>}
      {description && <p className="mt-1 text-sm leading-relaxed text-ink-500">{description}</p>}
      <div className={cn(title && "mt-4")}>{children}</div>
    </section>
  );
}
