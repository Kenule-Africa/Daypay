import type { Metadata } from "next";
import { PageHeader } from "@/components/account/page-header";
import { QrScanner } from "@/components/account/qr-scanner";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Scan a QR code" };

export default async function ScanPage() {
  await requireCustomer("/app/scan");
  return (
    <>
      <PageHeader
        eyebrow="Payments"
        title="Scan a QR code"
        description="Scan a DeyPay payment request or a customer's DeyPay code. Wallet addresses are recognised as external and never paid from a scan."
      />
      <QrScanner />
    </>
  );
}
