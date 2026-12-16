import type { Metadata, Viewport } from "next";
import localFont from "next/font/local";
import { connection } from "next/server";
import { LoadingProvider } from "@/components/ui/loading-overlay";
import "./globals.css";

// Self-hosted variable fonts under the SIL Open Font License (Fontsource packages).
const body = localFont({
  src: "../node_modules/@fontsource-variable/instrument-sans/files/instrument-sans-latin-wght-normal.woff2",
  variable: "--font-body",
  weight: "400 700",
  display: "swap",
});

const heading = localFont({
  src: "../node_modules/@fontsource-variable/bricolage-grotesque/files/bricolage-grotesque-latin-wght-normal.woff2",
  variable: "--font-heading",
  weight: "200 800",
  display: "swap",
});

// Absolute base for link previews (Open Graph, X). Production is https://deypay.app;
// set SITE_ORIGIN for other environments.
const siteOrigin = process.env.SITE_ORIGIN ?? "https://deypay.app";
const description = "Hold USDC and USDT, spend in naira, and send money at home and abroad. All in one app.";

export const metadata: Metadata = {
  metadataBase: new URL(siteOrigin),
  title: { default: "DeyPay | DeyPay in Naira. Hold Dollars.", template: "%s · DeyPay" },
  description,
  applicationName: "DeyPay",
  appleWebApp: { capable: true, title: "DeyPay", statusBarStyle: "default" },
  openGraph: { type: "website", siteName: "DeyPay", title: "DeyPay", description },
  twitter: { card: "summary_large_image", title: "DeyPay", description },
  formatDetection: { telephone: false, email: false, address: false },
};

export const viewport: Viewport = {
  themeColor: "#f6f4ef",
  colorScheme: "light",
  width: "device-width",
  initialScale: 1,
  viewportFit: "cover",
};

export default async function RootLayout({ children }: Readonly<{ children: React.ReactNode }>) {
  // Every page is rendered per request so Next.js can attach the middleware's
  // CSP nonce to its scripts. No page is prerendered with private data.
  await connection();
  return (
    <html lang="en" className={`${body.variable} ${heading.variable}`}>
      <body className="min-h-dvh">
        <LoadingProvider>{children}</LoadingProvider>
      </body>
    </html>
  );
}
