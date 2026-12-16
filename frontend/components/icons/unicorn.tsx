import type { SVGProps } from "react";

/**
 * DeyPay's Trade mark: an original unicorn head drawn in the same 24-unit,
 * 2px round-stroke grid as the rest of the app's icons (DEC-057).
 */
export function UnicornIcon(props: SVGProps<SVGSVGElement>) {
  return (
    <svg
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.9}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden
      {...props}
    >
      <path d="M14.6 2.2 12.7 7.3" />
      <path d="M12.4 7.1c-2.6.2-4.7 1.8-5.9 4.2l-2.2 4.1c-.4.8.1 1.7 1 1.7h2c.8 0 1.4-.5 1.8-1.2l.8-1.3c.7.8 1.1 2 1.1 3.4V21h7.7c.3-3.4.1-6.8-.9-9.4-.8-2.2-2.6-4-5.4-4.5Z" />
      <path d="M15.6 7.9c2 .2 3.5 1.6 4.1 3.6" />
      <path d="M18 11.2c1.4.6 2.4 2 2.6 3.6" />
      <circle cx="11.2" cy="11.2" r="0.55" fill="currentColor" stroke="none" />
    </svg>
  );
}
