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

/**
 * In production the HTTPS ingress serves this app and the APIs from one origin:
 * credential and session-control paths go to `deypay-auth`, other `/api/` paths to
 * `deypay-api` (docs/engineering/AUTHENTICATION-RELEASE.md). Where no such
 * ingress fronts the app (for example on Vercel, docs/deployment/
 * RENDER-VERCEL-SETUP.md), DEYPAY_EDGE_PROXY=1 makes this server apply the same
 * routing to API_BASE_URL and DEYPAY_AUTH_BASE_URL, so the browser still talks
 * to one origin: the session cookie stays `__Host-` and first-party, and the CSP
 * keeps `connect-src 'self'`. Both must be HTTPS. Provider webhooks are never
 * proxied here; providers call the webhook service directly. The development
 * server does the same with DEYPAY_DEV_AUTH_URL.
 */
function proxyRewrites(api, auth) {
  const verifier = [
    "login",
    "refresh",
    "logout",
    "forgot-password",
    "reset-password",
    "sessions",
    "sessions/:id",
  ].map(path => ({ source: `/api/v1/auth/${path}`, destination: `${auth}/api/v1/auth/${path}` }));
  return [...verifier, { source: "/api/:path*", destination: `${api}/api/:path*` }];
}

function developmentRewrites() {
  const api = process.env.API_BASE_URL;
  const auth = process.env.DEYPAY_DEV_AUTH_URL;
  if (!api || !auth) return [];
  return proxyRewrites(api, auth);
}

export function edgeRewrites(env = process.env) {
  if (env.DEYPAY_EDGE_PROXY !== "1") return [];
  const origin = value => {
    const url = value ? new URL(value) : null;
    if (!url || url.protocol !== "https:" || url.pathname !== "/" || url.search || url.hash || url.password || url.username) {
      throw new Error("DEYPAY_EDGE_PROXY needs HTTPS origins in API_BASE_URL and DEYPAY_AUTH_BASE_URL");
    }
    return url.origin;
  };
  const api = origin(env.API_BASE_URL);
  const auth = origin(env.DEYPAY_AUTH_BASE_URL);
  if (api === auth) throw new Error("Core and Auth require distinct HTTPS origins");
  return proxyRewrites(api, auth);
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
      ];
    },
    async rewrites() {
      return phase === PHASE_DEVELOPMENT_SERVER ? developmentRewrites() : edgeRewrites();
    },
  };
}
