import type { MetadataRoute } from "next";

// Web app manifest: lets Chrome and other browsers add DeyPay to the home
// screen with the brand icon. Icons are generated from
// public/brand/deypay-app-icon.png.
export default function manifest(): MetadataRoute.Manifest {
  return {
    name: "DeyPay",
    short_name: "DeyPay",
    description: "Hold USDC and USDT, spend in naira and send money at home and abroad.",
    id: "/",
    start_url: "/app",
    scope: "/",
    display: "standalone",
    orientation: "portrait",
    background_color: "#2a0244",
    theme_color: "#f6f4ef",
    icons: [
      { src: "/icons/icon-192.png", sizes: "192x192", type: "image/png", purpose: "any" },
      { src: "/icons/icon-512.png", sizes: "512x512", type: "image/png", purpose: "any" },
      { src: "/icons/maskable-512.png", sizes: "512x512", type: "image/png", purpose: "maskable" },
    ],
  };
}
