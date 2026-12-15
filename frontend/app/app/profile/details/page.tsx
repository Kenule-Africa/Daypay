import type { Metadata } from "next";
import { ProfileDetails } from "@/components/account/profile-details";
import { requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Personal information" };

export default async function ProfileDetailsPage() {
  await requireCustomer("/app/profile/details");
  return <ProfileDetails />;
}
