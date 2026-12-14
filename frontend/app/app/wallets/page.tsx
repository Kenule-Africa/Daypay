import { redirect } from "next/navigation";

// The wallet list is now the Wallet home. Old links and bookmarks land there.
export default function WalletsPage() {
  redirect("/app");
}
