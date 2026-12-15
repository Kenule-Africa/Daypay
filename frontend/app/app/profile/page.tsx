import type { Metadata } from "next";
import { ProfileHub } from "@/components/account/profile-hub";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Profile" };

export default async function ProfilePage() {
  await requireCustomer("/app/profile");
  return <ProfileHub />;
}
