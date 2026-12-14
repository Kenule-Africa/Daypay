import DeyPayFooter from "@/components/site/DeyPayFooter";
import DeyPayHeader from "@/components/site/DeyPayHeader";
import s from "@/components/site/deypay.module.css";
import { siteFonts } from "@/components/site/fonts";

/** Legal pages share the public site's header and footer. */
export function LegalFrame({ children }: { children: React.ReactNode }) {
  return (
    <div className={`${s.page} ${siteFonts}`}>
      <DeyPayHeader />
      <main id="main" className="mx-auto max-w-reading px-5 py-14 sm:px-8 sm:py-20">
        {children}
      </main>
      <DeyPayFooter />
    </div>
  );
}
