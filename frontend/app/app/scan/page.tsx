import type { Metadata } from "next";
import { PageHeader } from "@/components/account/page-header";
import { QrScanner } from "@/components/account/qr-scanner";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Scan a QR code" };

export default async function ScanPage() {
  await requireCustomer("/app/scan");
  return (
    <>
      <PageHeader title="Scan to pay" description="Wallet addresses are never paid from a scan." back={{ href: "/app/payments", label: "Payments" }} />
      <QrScanner />
    </>
  );
}
