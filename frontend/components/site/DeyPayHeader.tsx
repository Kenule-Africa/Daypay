"use client";

import { useEffect, useRef, useState } from "react";
import Link from "next/link";
import { ArrowRight, Menu, X } from "lucide-react";
import DeyPayLogo from "./DeyPayLogo";
import s from "./deypay.module.css";

// Absolute anchors, so the header also works on the legal pages.
const links = [
  { href: "/#product", label: "Product" },
  { href: "/#global", label: "Across Africa" },
  { href: "/#markets", label: "Markets" },
  { href: "/#gift-cards", label: "Gift cards" },
  { href: "/#journey", label: "How it works" },
];

/** `signedIn` only picks the call to action; /app validates the session itself. */
export default function DeyPayHeader({ signedIn = false }: { signedIn?: boolean }) {
  const [open, setOpen] = useState(false);
  const [scrolled, setScrolled] = useState(false);
  const trigger = useRef<HTMLButtonElement>(null);

  useEffect(() => {
    const onScroll = () => setScrolled(window.scrollY > 8);
    onScroll();
    window.addEventListener("scroll", onScroll, { passive: true });
    return () => window.removeEventListener("scroll", onScroll);
  }, []);

  useEffect(() => {
    if (!open) return;
    const onKey = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        setOpen(false);
        trigger.current?.focus();
      }
    };
    const desktop = window.matchMedia("(min-width: 1024px)");
    const onResize = () => desktop.matches && setOpen(false);
    window.addEventListener("keydown", onKey);
    desktop.addEventListener("change", onResize);
    return () => {
      window.removeEventListener("keydown", onKey);
      desktop.removeEventListener("change", onResize);
    };
  }, [open]);

  return (
    <header
      className={`sticky top-0 z-50 border-b transition-[background-color,border-color] duration-300 ${
        scrolled || open ? "border-(--dp-line) bg-white/90 backdrop-blur-md" : "border-transparent bg-white"
      }`}
    >
      <div className="mx-auto flex h-16 max-w-[76rem] items-center justify-between gap-4 px-5 sm:px-8">
        <div className="flex items-center gap-3">
          <Link href="/" aria-label="DeyPay home" className="block rounded-md">
            <DeyPayLogo className="w-[112px] sm:w-[124px]" priority />
          </Link>
        </div>

        <nav aria-label="DeyPay" className="hidden items-center gap-7 lg:flex">
          {links.map((link) => (
            <a
              key={link.href}
              href={link.href}
              className={`${s.link} text-[13.5px] whitespace-nowrap text-(--dp-ink-600) transition-colors hover:text-(--dp-ink)`}
            >
              {link.label}
            </a>
          ))}
        </nav>

        <div className="flex items-center gap-2">
          {signedIn ? (
            <Link
              href="/app"
              className={`${s.btn} inline-flex h-10 items-center gap-1.5 rounded-full bg-(--dp-ink) px-4 text-[13px] font-semibold whitespace-nowrap text-white hover:bg-(--dp-plum) sm:px-5`}
            >
              Open DeyPay
              <ArrowRight aria-hidden="true" className="hidden size-3.5 sm:block" />
            </Link>
          ) : (
            <>
              <Link
                href="/login"
                className={`${s.link} hidden px-2 text-[13.5px] font-medium whitespace-nowrap text-(--dp-ink-600) transition-colors hover:text-(--dp-ink) sm:block`}
              >
                Sign in
              </Link>
              <Link
                href="/register"
                className={`${s.btn} inline-flex h-10 items-center gap-1.5 rounded-full bg-(--dp-ink) px-4 text-[13px] font-semibold whitespace-nowrap text-white hover:bg-(--dp-plum) sm:px-5`}
              >
                Get started
                <ArrowRight aria-hidden="true" className="hidden size-3.5 sm:block" />
              </Link>
            </>
          )}
          <button
            ref={trigger}
            type="button"
            aria-expanded={open}
            aria-controls="deypay-mobile-nav"
            aria-label={open ? "Close menu" : "Open menu"}
            onClick={() => setOpen((value) => !value)}
            className="flex size-10 items-center justify-center rounded-full text-(--dp-ink) transition-colors hover:bg-(--dp-paper) lg:hidden"
          >
            {open ? <X className="size-5" /> : <Menu className="size-5" />}
          </button>
        </div>
      </div>

      {open && (
        <nav id="deypay-mobile-nav" aria-label="DeyPay mobile" className="border-t border-(--dp-line) bg-white lg:hidden">
          <ul className="mx-auto max-w-[76rem] px-5 py-3 sm:px-8">
            {links.map((link) => (
              <li key={link.href}>
                <a
                  href={link.href}
                  onClick={() => setOpen(false)}
                  className="flex items-center justify-between py-3.5 text-[17px] font-medium text-(--dp-ink)"
                >
                  {link.label}
                  <ArrowRight aria-hidden="true" className="size-4 text-(--dp-ink-400)" />
                </a>
              </li>
            ))}
            <li className="mt-2 border-t border-(--dp-line) pt-2">
              <Link
                href={signedIn ? "/app" : "/login"}
                className="flex items-center justify-between py-3.5 text-[15px] font-medium text-(--dp-ink-600)"
              >
                {signedIn ? "Open DeyPay" : "Sign in"}
                <ArrowRight aria-hidden="true" className="size-4 text-(--dp-ink-400)" />
              </Link>
            </li>
          </ul>
        </nav>
      )}
    </header>
  );
}
