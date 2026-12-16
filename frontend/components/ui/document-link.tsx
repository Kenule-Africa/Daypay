"use client";

import Link from "next/link";
import type * as React from "react";

/**
 * A link that loads its page as a new document instead of navigating inside
 * the app. Needed where the page's own response headers must apply, such as
 * the scanner's camera permission: a Permissions-Policy belongs to the
 * document, so an in-app navigation would keep the previous page's policy.
 */
export function DocumentLink({ href, onClick, ...props }: React.ComponentProps<typeof Link> & { href: string }) {
  return (
    <Link
      href={href}
      prefetch={false}
      onClick={event => {
        onClick?.(event);
        if (event.defaultPrevented || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || event.button !== 0) return;
        event.preventDefault();
        window.location.assign(href);
      }}
      {...props}
    />
  );
}
