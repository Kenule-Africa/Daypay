import Link from "next/link";
import { REGULATORY_DISCLOSURE, REGULATORY_DISCLOSURE_TITLE } from "@/lib/regulatory-disclosure";
import DeyPayLogo from "./DeyPayLogo";
import s from "./deypay.module.css";

const columns = [
  {
    title: "DeyPay",
    links: [
      { href: "/#product", label: "Product" },
      { href: "/#use-cases", label: "In action" },
      { href: "/#journey", label: "How it works" },
      { href: "/#trust", label: "Trust and control" },
    ],
  },
  {
    title: "Legal",
    links: [
      { href: "/legal", label: "Terms of Service" },
      { href: "/legal", label: "Privacy Notice" },
      { href: "/legal", label: "All legal documents" },
      { href: "/status", label: "Service status" },
    ],
  },
];

export default function DeyPayFooter() {
  return (
    <footer className="border-t border-(--dp-line) bg-white">
      <div className="mx-auto max-w-[76rem] px-5 pt-16 pb-10 sm:px-8">
        <div className="grid gap-12 md:grid-cols-[minmax(0,1.2fr)_minmax(0,2fr)]">
          <div>
            <DeyPayLogo className="w-[132px]" />
            <p className="mt-5 text-[14px] text-(--dp-ink-500)">A Kenule Africa product</p>
          </div>
          <nav aria-label="Footer" className="grid grid-cols-2 gap-10">
            {columns.map((column) => (
              <div key={column.title}>
                <p className="text-[12px] font-semibold tracking-[0.08em] text-(--dp-ink) uppercase">{column.title}</p>
                <ul className="mt-4 grid gap-2.5">
                  {column.links.map((link) => (
                    <li key={link.label}>
                      <Link
                        href={link.href}
                        className={`${s.link} text-[14px] text-(--dp-ink-500) transition-colors hover:text-(--dp-ink)`}
                      >
                        {link.label}
                      </Link>
                    </li>
                  ))}
                </ul>
              </div>
            ))}
          </nav>
        </div>
        <section
          aria-label={REGULATORY_DISCLOSURE_TITLE}
          className="mt-14 grid max-w-[60rem] gap-2 border-t border-(--dp-line) pt-6 text-[11px] leading-[1.6] text-(--dp-ink-500)"
        >
          {REGULATORY_DISCLOSURE.map((paragraph) => (
            <p key={paragraph}>{paragraph}</p>
          ))}
        </section>
        <div className="mt-6 flex flex-col gap-2 border-t border-(--dp-line) pt-6 text-[12px] text-(--dp-ink-500) sm:flex-row sm:justify-between">
          <p>© {new Date().getFullYear()} Kenule Africa Ltd. All rights reserved.</p>
          <p>Money features open after identity verification and the required approvals.</p>
        </div>
      </div>
    </footer>
  );
}
