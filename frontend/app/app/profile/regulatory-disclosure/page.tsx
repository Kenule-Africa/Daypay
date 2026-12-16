import type { Metadata } from "next";
import { PageHeader } from "@/components/account/page-header";
import { REGULATORY_DISCLOSURE, REGULATORY_DISCLOSURE_PATH, REGULATORY_DISCLOSURE_TITLE } from "@/lib/regulatory-disclosure";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: REGULATORY_DISCLOSURE_TITLE };

export default async function RegulatoryDisclosurePage() {
  await requireCustomer(REGULATORY_DISCLOSURE_PATH);
  return (
    <>
      <PageHeader title={REGULATORY_DISCLOSURE_TITLE} back={{ href: "/app/profile", label: "Profile" }} />
      <article className="mx-auto grid max-w-2xl grid-cols-1 gap-4 rounded-feature bg-surface p-5 text-sm leading-relaxed text-ink-700 shadow-soft sm:p-7 sm:text-[0.9375rem]">
        {REGULATORY_DISCLOSURE.map(paragraph => (
          <p key={paragraph}>{paragraph}</p>
        ))}
      </article>
    </>
  );
}
