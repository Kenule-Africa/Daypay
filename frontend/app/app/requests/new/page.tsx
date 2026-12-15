import type { Metadata } from "next";
import Link from "next/link";
import { PageHeader } from "@/components/account/page-header";
import { NewPaymentRequest } from "@/components/account/payment-requests";
import { Notice } from "@/components/ui/notice";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Request money" };

export default async function NewRequestPage() {
  const profile = await requireCustomer("/app/requests/new");
  return (
    <>
      <PageHeader title="Request money" description="Create a link any DeyPay user can pay once." back={{ href: "/app/payments", label: "Payments" }} />
      {profile.username ? (
        <NewPaymentRequest assets={["USDC", "USDT"]} />
      ) : (
        <Notice tone="info" title="Choose a username first">
          Payers see your DeyPay username on the request. Add one in your{" "}
          <Link href="/app/profile" className="font-medium underline">
            profile
          </Link>
          .
        </Notice>
      )}
    </>
  );
}
