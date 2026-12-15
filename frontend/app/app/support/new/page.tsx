import type { Metadata } from "next";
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
      <PageHeader title="New support case" description="Support will never ask for your password, PIN or confirmation codes." back={{ href: "/app/support", label: "Support" }} />
      <NewSupportCase reference={prefilled} />
    </>
  );
}
