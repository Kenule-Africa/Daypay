/** The title block above each authentication form. */
export function AuthHeading({ title, description }: { title: string; description?: React.ReactNode }) {
  return (
    <div className="animate-rise">
      <h1 className="font-display text-[1.75rem] font-semibold leading-tight tracking-tight text-ink-950 sm:text-[2rem]">{title}</h1>
      {description && <p className="mt-2 text-[0.9375rem] leading-relaxed text-ink-500 sm:text-base">{description}</p>}
    </div>
  );
}
