import type { Metadata } from "next";
import { NotificationPreferencesForm } from "@/components/account/notification-preferences";
import { PreferencesForm } from "@/components/account/preferences-form";
import { loadNotificationPreferences, loadPreferences, requireCustomer } from "@/lib/server/session";

export const metadata: Metadata = { title: "Preferences" };

export default async function PreferencesPage() {
  await requireCustomer("/app/preferences");
  const [preferences, topics] = await Promise.all([loadPreferences(), loadNotificationPreferences()]);
  return (
    <>
      <PreferencesForm initial={preferences} />
      <div className="mt-5 lg:mt-6">
        <NotificationPreferencesForm initial={topics} />
      </div>
    </>
  );
}
