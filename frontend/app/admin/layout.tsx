import type { Metadata } from "next";

// Prepared for admin.deypay.app (Batch 6 routing); served under /admin until then.
export const metadata: Metadata = {
  title: { default: "Administration", template: "%s · DeyPay Admin" },
  robots: { index: false, follow: false },
};

export default function AdminLayout({ children }: { children: React.ReactNode }) {
  return children;
}
