/** The title block above each authentication form. */
export function AuthHeading({ title, description }: { title: string; description?: React.ReactNode }) {
  return (
    <div className="animate-rise">
      <h1 className="font-display text-2xl font-semibold leading-tight tracking-tight text-ink-950 sm:text-[1.75rem]">{title}</h1>
      {description && <p className="mt-2 text-sm leading-relaxed text-ink-500 sm:text-[0.9375rem]">{description}</p>}
    </div>
  );
}
