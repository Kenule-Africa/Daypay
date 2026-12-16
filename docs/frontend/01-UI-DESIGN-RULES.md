# DeyPay — Frontend UI Design Rules

**Status:** Owner-directed design foundation  
**Applies to:** Landing page, authentication, account app, and all future DEYPAY frontend screens  
**Implementation ownership:** The active task assignment

## 1. Product design direction

- Build the **real DEYPAY product**, not a mockup, demo, or throwaway theme.
- The brand should feel premium, precise, calm, modern, and recognizably DEYPAY.
- Use the **approved purple / near-black / off-white direction** from the visual review. **Do not use green as the primary brand colour.** Final token values may be refined consistently during design approval.
- Make DEYPAY recognizable through typography, composition, color, consistent navigation, and a restrained logo/wordmark treatment — not decorative clutter.
- Do not invent trust numbers, customer counts, regulatory claims, partnerships, testimonials, balances, or transaction activity.

## 2. Strict no-border visual rule

**Default: no visible decorative borders.**

- No outlines around cards, content panels, page sections, navigation shells, or dashboards solely for decoration.
- Avoid excessive dividers, outlined boxes, nested framed cards, and generic dashboard grids.
- Establish visual hierarchy through whitespace, typography, layout, tonal surface contrast, and restrained shadows only where needed.
- Shadcn/ui components must be restyled to remove default decorative borders and ring-like container treatments.
- **Accessibility and clarity exceptions:** visible keyboard focus indicators, input errors, high-contrast controls, and legally/financially important separation are required when needed. The no-border rule must not compromise accessibility or usability.

## 3. Responsive design: two intentionally designed experiences

- **Mobile-first:** begin with small-screen layout, touch targets, form ergonomics, safe areas, and realistic phone widths.
- **Desktop remains desktop:** use desktop-appropriate navigation, columns, whitespace, density, and interaction patterns. Never stretch or simply enlarge the mobile view.
- Shared components and brand tokens must be consistent across both layouts, while their **composition may differ substantially**.
- Account navigation: compact, thumb-friendly navigation on mobile; stable sidebar or similarly deliberate desktop navigation once approved.
- No horizontal overflow at supported viewport widths. Test narrow mobile, normal mobile, tablet, laptop, and large desktop.

## 4. Design tokens and visual consistency

- Define colors, typography, spacing, radii, shadows, layout widths, and motion through shared CSS/theme tokens. No scattered arbitrary values.
- Palette intent: **violet / electric purple accent**, near-black or deep ink, off-white, and neutral grays; avoid constant gradients. A gradient is an accent, not the entire interface.
- Prefer excellent typography, purposeful spacing, deliberate emphasis, and clean alignment over illustrations and effects.
- Use radius consistently; borderless does **not** mean every surface must be a pill.
- Motion must be subtle, functional, and respect reduced-motion settings.
- Use responsive content constraints rather than making long forms span the full desktop width.
- Avoid fake device mockups or conceptual UI graphics inside functional product pages.

## 5. Real icons and real components

- Use **`lucide-react`** as the default icon library. Import actual icons as components; use consistent size, stroke weight, and alignment.
- **Never use emoji, Unicode symbols, text glyphs, or CSS-drawn imitation icons as application icons.**
- Use **shadcn/ui** as the preferred accessible component foundation for buttons, forms, dialogs, menus, tabs, sheets, popovers, and cards/panels where appropriate. Use current compatible stable packages; check project compatibility before installing.
- shadcn/ui is a source-code component foundation, not a fixed visual theme: tailor primitives to DEYPAY's no-border aesthetic.
- Use a component only where it helps usability. Do not fill screens with cards just because a card component exists.
- Avoid mixing multiple unrelated icon sets or overlapping UI libraries without a justified need.

## 6. Screen design rules

### Landing page
- Professional fintech presentation that explains DEYPAY **at a glance**: what it does, who it is for, and how to start.
- Clear hero, concise copy, meaningful calls to action, purposeful feature explanation, and credible security language.
- Discuss USDC/USDT wallets, transfers, conversions, and Nigerian payments accurately as product capabilities/roadmap; never imply unfinished functionality is already live.
- Avoid oversized marketing copy, unnecessary decorative widgets, imaginary transaction previews, and unsupported performance/security claims.

### Authentication
- Design registration, email verification, login, forgot/reset password as one coherent experience.
- Keep forms focused, readable, accessible, and practical for mobile keyboards.
- Desktop may include a sophisticated supporting brand panel; mobile prioritizes the actual form.
- Show field-level validation, password reveal controls, loading, failure, retry, and success/next-step states.
- Email verification is required before eligible login. Do not make registration alone appear to create an active session.
- **Layout (DEC-058).** Phones: a white, app-like screen with the logo top-left, the form starting near the top (it never re-centres when the keyboard opens) and no horizontal overflow from 320px. Desktop (≥1024px): the form column on the left at a fixed reading width (at most 25rem) and an understated deep-purple DeyPay panel on the right with the product story; no stock photography or decorative clutter. Fields carry a quiet leading icon, sign-in keeps "Forgot password?" in the password label row, and autofill hints (`username`, `current-password`, `email`, `tel`, `new-password`) stay intact for password managers.

### Loading (DEC-058)
- **The DeyPay mark is the only loading indicator.** `BrandPulse` (official `public/brand/deypay-mark.png`, proportions kept) grows and shrinks smoothly between 90% and 110% (`mark-pulse`, 1.8 s, alternate). No spinner, progress bar, card, rotation or bounce anywhere; `Spinner` itself renders the small pulsing mark (on a light tile inside buttons, never recoloured).
- **Blocking actions** (sign-in, registration, verification, password recovery and reset, PIN create/confirm/change/reset, payment and transfer submission, withdrawal and its cancellation, bank account save/remove, name change, session revoke, payment links, manual verification) use the one shared frosted overlay: translucent white, a light 5px blur, the mark centred, a 200ms fade. It appears only after 150ms (fast requests show nothing) and is never held open to show the animation.
- **No words during normal loading.** After 8 s (`SLOW_AFTER_MS`) one neutral line appears beneath the logo: "Taking longer than expected…". It is positioned so the logo never moves.
- **It always ends.** Every hold ends on success, failure, cancellation or its timeout (45 s; 120 s for photo uploads). Auth requests are then aborted and explained. Money-moving submissions are never aborted: the overlay leaves and the customer is told to check the transaction's status, because retrying could duplicate the request. After a successful sign-in or payment the overlay stays until the destination page has rendered, then hands over to the status screen; nobody waits behind it for a bank payout or chain confirmation.
- **Concurrency.** One tracker counts holds, so concurrent requests share one overlay and none can dismiss another's. While shown, the page beneath is `inert` and focus returns afterwards.
- **Non-blocking states.** Live quotes, polling, notifications and background refreshes never use the overlay: they use the small mark in place (quote area "Updating") or skeletons, and loaded content stays visible.
- **Accessibility.** A polite live region says "Please wait" (and the slow line) for assistive technology. With reduced motion the mark is shown still.

### Authenticated account application
- Show the **real signed-in customer's details** from backend APIs: name, username, image, email/verification state, account status, preferences, and active sessions.
- Keep profile and security functions easy to discover on mobile and desktop.
- No fictional wallet totals, balances, deposit addresses, transactions, or enabled financial operations.
- Future wallet/payment UI must be gated on real backend capabilities, actual eligibility checks, and approved release conditions.

### Customer app structure (DEC-053, DEC-054)
- **Four destinations:** Wallet (home, `/app`), Payments, Trade and Profile, in the desktop sidebar and, on phones, a bottom bar shown on those four screens only. Every other screen is a step inside one of them. Transactions open from the wallet, Security from Profile, notifications from the bell.
- **One header per screen.** Only the wallet home shows the DeyPay logo, the bell and the profile picture. Every other screen uses the shared `PageHeader`: a `ChevronLeft` back control with the title left-aligned beside it, the same height on every device, sticky at the top. Screens never add their own back links or second title. Back returns to the previous DeyPay screen, or to the screen's parent after a reload or a direct visit.
- **Wallet order:** the balance card (naira estimate first with the kobo receding, exact dollars beneath, composition bar by asset, eye toggle, then the quick actions Deposit, Send, Convert, Cash Out inside the card), assets, then recent transactions with View all.
- **Assets open in place.** Tapping an asset opens a sheet of its actions (Deposit, To DeyPay, To Crypto Wallet, Convert, Cash Out, Transactions) and any restriction notes; unavailable actions are shown as unavailable, not linked. There is no separate per-asset balance screen; `/app/wallets/{id}` redirects to the asset's deposit page.
- **Deposit** is the one entry point for money coming in: External Wallet (`/app/deposits`), DeyPay Username (`/app/receive`) and Naira (`/app/add-money`).
- **Send** always offers three destinations: To DeyPay, To Bank Account, To Crypto Wallet. Deposit and Send share the `ActionSheet` and `OptionList` components.
- **Bank accounts:** the bank field opens a searchable sheet that closes as soon as a bank is picked; the verified holder name rises into view; the new account is highlighted in the list after saving.
- **Profile** is a hub of grouped rows.
- **Page headers** are a title, with at most one short line beneath it. Prefer a clear label to an explanatory paragraph; keep legal, risk and fee text.
- **Long content** (names, device strings, addresses, references) truncates when a full value is available elsewhere, and otherwise wraps with `overflow-wrap: anywhere`. Never hide overflow globally.

### Customer app refinements (DEC-057)
These rules take precedence over the matching DEC-053/DEC-054 rules above.

- **Phone navigation.** A floating rounded bar holds Wallet, Payments, Global and Profile. The active destination shows its whole label (it takes a larger share of the bar; never truncated, checked from 320 to 430 px). Beside it is a separate round purple Trade button with the DeyPay unicorn mark; its active state is a deeper purple, not a ring. The bar sits above the safe area, and content is padded so the bar never covers the last row. Desktop keeps the sidebar with the same five destinations.
- **Header utilities.** The bell and Support sit at the top right of the wallet home and of each destination header.
- **Wallet home.** The balance card carries a faint DeyPay watermark, a Transactions link and a Deposit button. Five round quick actions follow the card: Deposit, Send, Receive, Convert, Pay. The home screen shows no transaction list; History does.
- **Live quotes.** Amounts are quoted as the customer types, in either direction, with no "Get a quote" button. The button says Continue or "Review …". Field labels are "You pay", "You send", "You convert", "You receive" and "They receive". The countdown uses the server's clock. An expired or changed quote must be accepted again before the PIN. The quote countdown is never shown as a funding deadline.
- **History.** Rows read as sentences ("Paid Chinedu Eze", "Cash out to GTBank ••6789", "From @ada"), grouped by Lagos day, with overlapping asset and direction icons. A payee's name is title-cased when the bank returned it in capitals. Each row stays on one line: a long title is truncated with an ellipsis, and the full name is on the details screen. When a row has a naira leg the naira amount (₦) is the primary figure. On the wide table the line under a bank payment gives the bank and masked account. A cash out never shows the customer's own name as a payee. Empty, loading and unavailable states each have their own wording. References, addresses and hashes have copy actions.
- **Notifications.** Pop-ups are compact (DeyPay tile, title and at most two lines). Each notification pops up in one tab only.
- **Icons.** Token and bank artwork fills its circle with no white disc or ring. A screen uses one icon size per row type.
- **No borders.** Separate items with tint (`bg-paper`, `bg-brand-50`) and spacing, not borders, dividers or hairline shadows that stand in for one. Focus is shown with an outline on keyboard focus only.
- **Deadlines.** A funding deadline more than an hour away reads in hours or days ("2h 05m", "3d 4h") and shows the date when it is not today in Lagos.
- **No route-level `loading.tsx`.** Pages stream behind `Suspense` with skeletons, so redirects and 404s keep their status codes.

### Product language
- Use the customer terms: To DeyPay, To Bank Account, To Crypto Wallet, Add Money, Cash Out, Convert, Transactions, Verify Your Identity, Wallet. Avoid on-ramp, off-ramp, custody and similar internal words in the UI.
- Celebrate only confirmed outcomes: "Confam!" for completed outgoing money, "Money don land!" for credited incoming money, "You're good to go!" for approved identity. Pending items use calm, plain wording; failures, restrictions and security messages stay in formal English.
- Empty states are short and warm: "Your money moves will show here.", "Ready when you are."
- Features that are not live (prediction markets, gift cards, more countries) are labelled Coming soon and show no prices, odds or balances.

### App icon and link previews
- The square DeyPay app icon (`public/brand/deypay-app-icon.png`) is the favicon, the home-screen icon and the link preview. Regenerate the derivatives with `node scripts/brand-assets.mjs`; never edit them by hand.

## 7. Required UI states and quality

Every real flow needs loading, empty, success, validation-error, unavailable, and unauthorized/session-expired states as relevant. Maintain consistent color contrast, keyboard accessibility, screen-reader labels, visible focus, sensible tap targets, and predictable navigation.

**Design acceptance:** DEYPAY should be beautiful because its structure is considered and its information is clear — not because it contains extra visual effects.
