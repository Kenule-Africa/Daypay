/** The title block above each authentication form. */
export function AuthHeading({ title, description }: { title: string; description?: React.ReactNode }) {
  return (
    <div className="animate-rise">
      <h1 className="font-display text-[2rem] font-semibold leading-tight tracking-tight text-ink-950 sm:text-[2.35rem]">{title}</h1>
      {description && <p className="mt-2.5 text-base leading-relaxed text-ink-500">{description}</p>}
    </div>
  );
}
