import type { CSSProperties } from "react";
import { FileLock2, MonitorSmartphone, ShieldCheck, TriangleAlert } from "lucide-react";
import { reviewAnatomy, safeguards, useCases } from "@/components/site/data/deypay";
import { Eyebrow } from "./ui";
import Phone from "./phone/Phone";
import s from "./deypay.module.css";

const safeguardIcons = {
  verified: ShieldCheck,
  sessions: MonitorSmartphone,
  warnings: TriangleAlert,
  records: FileLock2,
};

// The Pay Anyone review screen from the supplier use case, annotated.
const reviewStep = useCases.find((item) => item.id === "supplier")!.steps.find((step) => step.screen.kind === "review")!;

// Vertical positions of the numbered markers on the 612px device, matching the review layout.
const markers = [150, 268, 372, 562];

const delay = (ms: number) => ({ "--dp-delay": `${ms}ms` }) as CSSProperties;

export default function Trust() {
  return (
    <section id="trust" aria-labelledby="trust-title" className="scroll-mt-20 bg-(--dp-paper)">
      <div className="mx-auto max-w-[76rem] px-5 py-20 sm:px-8 lg:py-28">
        <div className="grid items-center gap-14 lg:grid-cols-[auto_minmax(0,1fr)] lg:gap-24">
          <figure className="order-2 mx-auto flex flex-col items-center lg:order-1" data-dp-reveal>
            <div className="relative">
              <div aria-hidden="true" className={s.halo} />
              <Phone
                screen={reviewStep.screen}
                screenKey="trust-review"
                label="DeyPay payment review screen, annotated: the recipient name confirmed by the bank, the exchange rate and fee, the quote expiry, and the confirm button."
                className="relative"
              />
              {markers.map((top, index) => (
                <span
                  key={top}
                  aria-hidden="true"
                  className={`${s.mono} absolute right-[-13px] flex size-[26px] items-center justify-center rounded-full bg-(--dp-ink) text-[11px] font-medium text-white shadow-[0_0_0_4px_var(--dp-paper)]`}
                  style={{ top }}
                >
                  {index + 1}
                </span>
              ))}
            </div>
          </figure>

          <div className="order-1 lg:order-2">
            <div data-dp-reveal>
              <Eyebrow>Trust and control</Eyebrow>
              <h2
                id="trust-title"
                className="mt-5 text-[2.3rem] leading-[1.04] font-semibold tracking-[-0.04em] text-(--dp-ink) sm:text-[3.1rem]"
              >
                Nothing moves until <span className={`${s.serif} text-(--dp-plum)`}>you&apos;ve seen it.</span>
              </h2>
              <p className="mt-6 max-w-[34rem] text-[1.05rem] leading-relaxed text-(--dp-ink-500)">
                Who, how much, and how long the price holds. Then it waits for you.
              </p>
            </div>
            <ol className="mt-10 grid gap-x-10 sm:grid-cols-2">
              {reviewAnatomy.map((point, index) => (
                <li key={point.title} data-dp-reveal style={delay((index % 2) * 80)} className="flex gap-4 border-t border-(--dp-line-strong) py-6">
                  <span
                    className={`${s.mono} flex size-[26px] shrink-0 items-center justify-center rounded-full bg-(--dp-ink) text-[11px] font-medium text-white`}
                  >
                    {index + 1}
                  </span>
                  <div>
                    <h3 className="text-[1.05rem] font-semibold text-(--dp-ink)">{point.title}</h3>
                    <p className="mt-1.5 text-[0.95rem] leading-relaxed text-(--dp-ink-500)">{point.text}</p>
                  </div>
                </li>
              ))}
            </ol>
          </div>
        </div>

        <ul className="mt-20 grid gap-x-10 gap-y-10 sm:grid-cols-2 lg:mt-28 lg:grid-cols-4">
          {safeguards.map((item, index) => {
            const Icon = safeguardIcons[item.icon];
            return (
              <li key={item.title} data-dp-reveal style={delay(index * 80)}>
                <span className="flex size-11 items-center justify-center rounded-full bg-white text-(--dp-plum)">
                  <Icon aria-hidden="true" className="size-5" strokeWidth={1.8} />
                </span>
                <h3 className="mt-5 text-[1.05rem] font-semibold text-(--dp-ink)">{item.title}</h3>
                <p className="mt-2 text-[0.95rem] leading-relaxed text-(--dp-ink-500)">{item.text}</p>
              </li>
            );
          })}
        </ul>

        <p className="mt-16 max-w-[48rem] border-t border-(--dp-line-strong) pt-6 text-[0.9rem] leading-relaxed text-(--dp-ink-500)" data-dp-reveal>
          Money features open after identity verification and the required approvals.
        </p>
      </div>
    </section>
  );
}
