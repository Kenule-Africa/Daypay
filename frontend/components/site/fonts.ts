import localFont from "next/font/local";

// The public site's typefaces, carried over from the DeyPay showcase. All three are under the
// SIL Open Font License: Inter (Rasmus Andersson), Instrument Serif (Instrument) and
// JetBrains Mono (JetBrains). Variables are prefixed so they never replace the app's fonts.
const sans = localFont({
  src: "./fonts/inter-latin.woff2",
  weight: "300 700",
  variable: "--font-site-sans",
  display: "swap",
});

const serif = localFont({
  src: [
    { path: "./fonts/instrument-serif-latin.woff2", style: "normal", weight: "400" },
    { path: "./fonts/instrument-serif-italic-latin.woff2", style: "italic", weight: "400" },
  ],
  variable: "--font-site-serif",
  display: "swap",
});

const mono = localFont({
  src: "./fonts/jetbrains-mono-latin.woff2",
  weight: "300 600",
  variable: "--font-site-mono",
  display: "swap",
});

export const siteFonts = `${sans.variable} ${serif.variable} ${mono.variable}`;
