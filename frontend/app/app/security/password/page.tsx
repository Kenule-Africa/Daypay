import type { Metadata } from "next";
import { PageHeader } from "@/components/account/page-header";
import { ChangePasswordFlow } from "@/components/account/change-password";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Change password" };

export default async function ChangePasswordPage() {
  await requireCustomer("/app/security/password");
  return (
    <>
      <PageHeader title="Change password" back={{ href: "/app/security", label: "Security" }} />
      <div className="max-w-xl">
        <ChangePasswordFlow />
      </div>
    </>
  );
}
