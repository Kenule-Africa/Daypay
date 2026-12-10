import type { Metadata } from "next";
import { AdminInvitation } from "@/components/admin/auth-forms";

export const metadata: Metadata = { title: "Accept invitation" };

export default function AdminInvitationPage() {
  return <AdminInvitation />;
}
