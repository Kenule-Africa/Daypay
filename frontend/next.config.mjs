import { PHASE_DEVELOPMENT_SERVER } from "next/constants.js";

const securityHeaders = [
  { key: "X-Content-Type-Options", value: "nosniff" },
  { key: "X-Frame-Options", value: "DENY" },
  { key: "Referrer-Policy", value: "strict-origin-when-cross-origin" },
  { key: "Permissions-Policy", value: "camera=(), microphone=(), geolocation=(), payment=()" },
  { key: "Cross-Origin-Opener-Policy", value: "same-origin" },
];

// Pages that receive a one-time token in the URL fragment never send a referrer
// and are never stored.
const tokenPageHeaders = [
  { key: "Referrer-Policy", value: "no-referrer" },
  { key: "Cache-Control", value: "no-store" },
];

// The QR scanner is the only page that may ask for the camera, and only for
// this origin. Next.js applies the later matching header over the default.
const scannerHeaders = [
  { key: "Permissions-Policy", value: "camera=(self), microphone=(), geolocation=(), payment=()" },
];

// Vercel keeps the browser on its first-party origin. The backend gateway
// selects the private handler, including session and transaction-proof routes.
export function edgeRewrites(env = process.env) {
  if (env.DEYPAY_EDGE_PROXY !== "1") return [];
  const url = new URL(env.API_BASE_URL);
  if (url.protocol !== "https:" || url.href !== url.origin + "/") {
    throw new Error("API_BASE_URL must be an HTTPS origin");
  }
  return [{ source: "/api/:path*", destination: url.origin + "/api/:path*" }];
}

function developmentRewrites() {
  const api = process.env.API_BASE_URL;
  if (!api) return [];
  const auth = process.env.DEYPAY_DEV_AUTH_URL;
  const verifier = ["auth/login", "auth/refresh", "auth/logout", "auth/forgot-password", "auth/reset-password",
    "auth/password", "auth/activity", "auth/sessions", "auth/sessions/:id", "auth/transaction-pin",
    "auth/transaction-pin/reset", "auth/transaction-pin/reset/confirm", "transaction-authorizations/:id/confirm", "withdrawals/authorizations/:id/confirm"];
  return [...(auth ? verifier.map(path => ({ source: "/api/v1/" + path, destination: auth + "/api/v1/" + path })) : []),
    { source: "/api/:path*", destination: api + "/api/:path*" }];
}

export default function config(phase) {
  return {
    ...(process.env.DEYPAY_STANDALONE === "1" ? { output: "standalone" } : {}),
    poweredByHeader: false,
    reactStrictMode: true,
    async headers() {
      return [
        { source: "/:path*", headers: securityHeaders },
        { source: "/verify-email", headers: tokenPageHeaders },
        { source: "/reset-password", headers: tokenPageHeaders },
        // Payment link tokens are in the path: never sent on as a referrer or stored.
        { source: "/pay/:token", headers: tokenPageHeaders },
        { source: "/app/scan", headers: scannerHeaders },
      ];
    },
    async rewrites() {
      return phase === PHASE_DEVELOPMENT_SERVER ? developmentRewrites() : edgeRewrites();
    },
  };
}
