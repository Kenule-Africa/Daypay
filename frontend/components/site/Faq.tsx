import { Plus } from "lucide-react";
import { faqs } from "@/components/site/data/deypay";
import { Eyebrow } from "./ui";
import s from "./deypay.module.css";

export default function Faq() {
  return (
    <section id="faq" aria-labelledby="faq-title" className="scroll-mt-20">
      <div className="mx-auto grid max-w-[76rem] gap-12 px-5 py-20 sm:px-8 lg:grid-cols-[minmax(0,0.75fr)_minmax(0,1.25fr)] lg:gap-20 lg:py-28">
        <div data-dp-reveal>
          <Eyebrow>Questions</Eyebrow>
          <h2
            id="faq-title"
            className="mt-5 text-[2.3rem] leading-[1.04] font-semibold tracking-[-0.04em] text-(--dp-ink) sm:text-[3rem]"
          >
            Good to know.
          </h2>
        </div>
        <div className="border-t border-(--dp-ink)" data-dp-reveal>
          {faqs.map((faq) => (
            <details key={faq.q} className={`${s.faq} group border-b border-(--dp-line)`}>
              <summary className="flex cursor-pointer items-center justify-between gap-6 py-6 text-[1.08rem] font-semibold tracking-[-0.01em] text-(--dp-ink)">
                {faq.q}
                <span className="flex size-8 shrink-0 items-center justify-center rounded-full bg-(--dp-paper) text-(--dp-ink-600) transition-colors group-hover:bg-(--dp-plum-100) group-hover:text-(--dp-plum)">
                  <Plus aria-hidden="true" className={`${s.faqIcon} size-4 transition-transform duration-300`} />
                </span>
              </summary>
              <p className="max-w-[40rem] pb-7 text-[1rem] leading-relaxed text-(--dp-ink-500)">{faq.a}</p>
            </details>
          ))}
        </div>
      </div>
    </section>
  );
}
