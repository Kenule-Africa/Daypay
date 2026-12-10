import { ArrowLeft } from "lucide-react";
import type { Metadata } from "next";
import Link from "next/link";
import { PageHeader } from "@/components/account/page-header";
import { NewSupportCase } from "@/components/account/support";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "New support case" };

export default async function NewSupportCasePage({
  searchParams,
}: {
  searchParams: Promise<{ reference?: string | string[] }>;
}) {
  await requireCustomer("/app/support/new");
  const { reference } = await searchParams;
  const prefilled = typeof reference === "string" && /^[A-Za-z0-9_-]{1,64}$/.test(reference) ? reference : undefined;
  return (
    <>
      <Link
        href="/app/support"
        className="mb-6 inline-flex items-center gap-1.5 text-sm font-medium text-ink-600 transition-colors hover:text-ink-900"
      >
        <ArrowLeft aria-hidden className="size-4" /> All cases
      </Link>
      <PageHeader
        eyebrow="Support"
        title="Open a support case"
        description="Tell us what happened. A case is a conversation with DeyPay support: it never changes a balance or a payment by itself."
      />
      <NewSupportCase reference={prefilled} />
    </>
  );
}
