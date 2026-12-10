import type { Metadata } from "next";
import { AdminSignIn } from "@/components/admin/auth-forms";

export const metadata: Metadata = { title: "Sign in" };

export default function AdminSignInPage() {
  return <AdminSignIn />;
}
