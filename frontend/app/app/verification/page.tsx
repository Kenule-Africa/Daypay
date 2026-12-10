import type { Metadata } from "next";
import { IdentityVerification } from "@/components/account/identity-verification";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Identity verification" };

type Search = Record<string, string | string[] | undefined>;

export default async function VerificationPage({ searchParams }: { searchParams: Promise<Search> }) {
  await requireCustomer("/app/verification");
  const search = await searchParams;
  // Didit returns the customer here with ?verification=<id>. That is not a
  // result: the page only records the return and keeps checking.
  return <IdentityVerification returned={typeof search.verification === "string"} />;
}
