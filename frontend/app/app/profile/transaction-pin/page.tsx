import type { Metadata } from "next";
import { PageHeader } from "@/components/account/page-header";
import { TransactionPinSettings } from "@/components/account/transaction-pin";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Transaction PIN" };

/** Create, change, or reset the PIN that confirms every payment (DEC-057: its own screen under Profile). */
export default async function TransactionPinPage() {
  await requireCustomer("/app/profile/transaction-pin");
  return (
    <>
      <PageHeader title="Transaction PIN" back={{ href: "/app/profile", label: "Profile" }} />
      <div className="max-w-xl">
        <TransactionPinSettings />
      </div>
    </>
  );
}
