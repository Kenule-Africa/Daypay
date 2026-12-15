"use client";

import { ArrowRight } from "lucide-react";
import { useRouter } from "next/navigation";
import * as React from "react";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { INTRO_COOKIE } from "@/lib/intro";
import { cn } from "@/lib/utils";
import { SlideArt, slides } from "./showcase";


function rememberIntro() {
  const secure = window.location.protocol === "https:" ? "; Secure" : "";
  document.cookie = `${INTRO_COOKIE}=seen; Path=/; Max-Age=31536000; SameSite=Lax${secure}`;
}

/**
 * First-visit introduction on phones and small tablets. It replaces the form until the visitor
 * skips it or chooses Get started or Sign in. Swiping uses native scroll snapping. Desktop never
 * renders it; the server only asks for it on plain /login and /register visits without the cookie.
 */
export function IntroGate({ page, children }: { page: "login" | "register"; children: React.ReactNode }) {
  const [open, setOpen] = React.useState(true);
  const router = useRouter();

  const finish = (target?: "login" | "register") => {
    rememberIntro();
    setOpen(false);
    if (target && target !== page) router.push(target === "login" ? "/login" : "/register");
  };

  return (
    <>
      {open && <MobileIntro onFinish={finish} />}
      <div className={cn("contents", open && "max-lg:hidden")}>{children}</div>
    </>
  );
}

function MobileIntro({ onFinish }: { onFinish: (target?: "login" | "register") => void }) {
  const track = React.useRef<HTMLDivElement>(null);
  const [index, setIndex] = React.useState(0);
  const last = index === slides.length - 1;

  // The slide a Continue tap is moving to. While the smooth scroll runs, intermediate scroll
  // positions are ignored, so quick taps advance one slide each instead of repeating one.
  const heading = React.useRef<{ to: number; until: number } | null>(null);

  const onScroll = () => {
    const node = track.current;
    if (!node) return;
    const position = Math.round(node.scrollLeft / node.clientWidth);
    const moving = heading.current;
    if (moving && position !== moving.to && Date.now() < moving.until) return;
    heading.current = null;
    setIndex(position);
  };

  const go = (next: number) => {
    const node = track.current;
    if (!node) return;
    const to = Math.max(0, Math.min(slides.length - 1, next));
    const smooth = !window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    heading.current = { to, until: Date.now() + 1000 };
    setIndex(to);
    node.scrollTo({ left: to * node.clientWidth, behavior: smooth ? "smooth" : "auto" });
  };

  return (
    <section
      aria-label="Welcome to DeyPay"
      className="fixed inset-0 z-50 flex h-dvh flex-col overflow-hidden bg-ink-950 text-white lg:hidden"
    >
      <div aria-hidden className="absolute -left-24 -top-24 size-80 animate-breathe rounded-full bg-brand-600/40 blur-[100px]" />
      <div aria-hidden className="absolute -bottom-32 -right-16 size-80 rounded-full bg-brand-800/50 blur-[100px]" />

      <div className="relative flex justify-end px-5 pt-[max(1rem,env(safe-area-inset-top))]">
        <button
          type="button"
          onClick={() => onFinish()}
          className={cn(
            "h-11 rounded-full px-4 text-sm font-medium text-ink-300 transition-[opacity,color] hover:text-white",
            last && "pointer-events-none opacity-0",
          )}
          tabIndex={last ? -1 : 0}
        >
          Skip
        </button>
      </div>

      <div
        ref={track}
        onScroll={onScroll}
        className="relative flex flex-1 snap-x snap-mandatory overflow-x-auto overscroll-x-contain [scrollbar-width:none] [&::-webkit-scrollbar]:hidden"
      >
        {slides.map((slide, position) => (
          <div
            key={slide.id}
            aria-hidden={position !== index}
            className="flex w-full shrink-0 snap-center flex-col px-6"
          >
            <div className="flex flex-1 items-center justify-center text-[13px] min-[380px]:text-[14.5px] [@media(max-height:640px)]:text-[11px]">
              <SlideArt id={slide.id} />
            </div>
            <div className="pb-6">
              {slide.soon && (
                <Badge tone="dark" className="mb-3">
                  Coming soon
                </Badge>
              )}
              <h2 className="font-display text-[1.75rem] font-semibold leading-[1.1] text-white">{slide.title}</h2>
              <p className="mt-2.5 max-w-sm text-[0.9375rem] leading-relaxed text-ink-300">{slide.line}</p>
            </div>
          </div>
        ))}
      </div>

      <div className="relative grid gap-3 px-6 pb-[max(1.5rem,env(safe-area-inset-bottom))] pt-2">
        {last ? (
          <>
            <Button size="lg" onClick={() => onFinish("register")}>
              Get started <ArrowRight aria-hidden />
            </Button>
            <Button size="lg" variant="ghost" className="text-white hover:bg-white/10 hover:text-white" onClick={() => onFinish("login")}>
              Sign in
            </Button>
          </>
        ) : (
          <>
            <Button size="lg" variant="inverse" onClick={() => go(index + 1)}>
              Continue <ArrowRight aria-hidden />
            </Button>
            <Button size="lg" variant="ghost" className="text-ink-300 hover:bg-white/10 hover:text-white" onClick={() => onFinish("login")}>
              I have an account
            </Button>
          </>
        )}
      </div>
    </section>
  );
}
