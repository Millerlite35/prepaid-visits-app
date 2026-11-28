# VisitBundle (working name, not yet final): project brief for Claude

Read this first in every session. Keep it updated as decisions change.

## What we are building
A cloud service where independent, fee-for-service providers (clinicians, yoga/pilates
instructors, trainers, coaches, and similar) sell discounted prepaid visit packages.
- Each provider gets a branded public/private purchase page.
- Clients pay through Stripe, then get an Apple/Google Wallet pass (QR) by email, and
  optionally a physical QR card or key tag.
- The provider scans the pass at each visit (mobile web app first, store app later).
- Full business plan: see the Google Doc "Visit Pack Business Plan (Draft v4)".

## Who is building
One non-outsourced founder working with Claude. Prefer simple, boring, well-documented
tools. Explain choices in plain language. Always keep outside help to a minimum (only a
healthcare attorney and an independent security review).

## Hard rules (do not break these)
1. **Minimal data.** Clients: full name + email only. No phone, DOB, address, or health info.
2. **QR codes hold only the random token** from `credentials.token`. Never a name or ID.
3. **Balances come only from `visit_ledger`.** Never write a balance number anywhere.
   Every change is a ledger row. Undo is a new row.
4. **Money never touches our accounts.** Stripe Connect sends funds to the provider.
5. **Check-in goes through `record_visit()`** (atomic, locks the account). Do not
   re-implement deduction logic in app code. (Since 0022 the rules live in
   `record_visit_for_account()`; `record_visit` = scans, `record_virtual_visit` = online visits.)
6. **Browsers never read tables directly for clients.** The public page and scanner talk
   to the server; the server uses the service role after its own checks.
7. **No real client data until:** a BAA-eligible host/database plan is in place and the
   attorney has reviewed terms. Until then, test mode and fake data only.
8. Neutral pass labels (e.g. "Wellness visit card"). Nothing about diagnosis or specialty.
9. Secrets (Stripe keys, service role key, Apple certificates) live in environment
   variables only. Never commit them.
10. **The product name is a placeholder.** Name, tagline and brand colors live only in
    `src/config/brand.ts`. Import `brand` everywhere (page text, titles, emails, passes).
    Never hardcode the name in code, the database or seed data. Name folders, files,
    tables and variables generically ("app", "provider", "package"), not after the product.

## Stack (default choices, change only with a reason)
- Next.js (TypeScript) web app, mobile-friendly, installable to the home screen
- Supabase: Postgres + Auth (email login with two-step verification)
- Stripe Connect + Stripe Checkout, tested in test mode first (account style is an
  open decision, see Payments)
- Wallet passes: Apple PassKit (signed .pkpass + update web service) and Google Wallet API
- Transactional email service (no health details in email bodies)
- Hosting: decide before pilot; must offer a BAA on the chosen plan (verify, don't assume)

## Database (done: build step 1)
Files in `supabase/migrations/`, run in order:
1. `0001_core_schema.sql`: providers, members, package templates, clients, visit
   accounts, credentials (wallet/card/key tag), purchases, visit ledger, balance views,
   Apple registrations, Stripe event log, audit log
2. `0002_visit_functions.sql`: `mark_purchase_paid`, `record_visit`, `undo_visit`,
   `create_card_batch`, `link_card`, `revoke_credential`, `expire_purchases`
3. `0003_access_rules.sql`: row-level security
4. `0004_require_two_step.sql`: restrictive RLS policies, so signed-in users see provider
   data only after two-step verification (`aal2` in their login token)
5. `0005_create_provider.sql`: `create_provider` (business + owner + audit row, atomic),
   and locks all business functions to the server (revoke from public/anon/authenticated)
6. `0006_page_settings.sql`: `provider_terms` history (triggers bump `terms_version` and
   save each version; read-only to owners), and column-level grants so signed-in owners
   may update only settings columns on `providers` (never Stripe fields or versions)
7. `0007_checkout.sql`: `complete_checkout` records a paid Checkout session atomically
   (client + account created on first purchase, purchase, `mark_purchase_paid`, wallet
   credential, audit row); idempotent per session id
8. `0008_logos.sql`: public-read Storage bucket `provider-logos` (PNG/JPG/WebP, 1 MB, no
   write policies: only the server uploads, after `requireOwner`)
9. `0009_view_security_and_pass_reissue.sql`: **security fix**, balance views set to
   `security_invoker` (they were readable with the public key, bypassing RLS); and
   `reissue_wallet_pass` (cancel the active pass + issue a new one, atomic)

10. `0010_refunds_and_adjustments.sql`: `refunds` table (RLS read for admins), two-step
    refunds `begin_refund` (locks, checks unused visits + un-refunded money, ledger
    'refund' row, pending; idempotent per `request_id`) then `finish_refund` /
    `fail_refund` (restores visits with an 'adjust' row that `reverses_id` the refund);
    `adjust_visits` (note required; removes soonest-expiring first; adding with no usable
    package creates a $0 "Complimentary" purchase so balances still come from the ledger)

11. `0011_staff.sql`: `staff_invites` (keyed by email, one open invite per email per
    business, 14-day expiry; RLS read for admins) and server-only `create_staff_invite`,
    `cancel_staff_invite`, `accept_staff_invite` (email must match the signed-in user's
    confirmed email), `change_member_role`, `remove_member` (owner can't be changed/removed)

12. `0012_external_refunds.sql`: `record_external_refund` for refunds made in the
    provider's Stripe dashboard and lost disputes: full refund removes all unused visits,
    partial removes visits in proportion (rounded down, capped at unused); writes a
    `refunds` row (status succeeded) so app refund limits see it; idempotent per request id

13. `0013_support.sql`: `support_requests` (server-only: RLS on, no policies, all grants
    revoked from anon/authenticated)

14. `0014_rate_limits.sql`: `rate_limits` (server-only) and `hit_rate_limit(bucket, limit,
    window_seconds)` (fixed window; true = allowed; prunes rows older than a day)

15. `0015_backup_codes.sql`: `mfa_backup_codes` (server-only; SHA-256 hashes only) and
    `replace_backup_codes(user, hashes[])` (new set replaces all old codes), `use_backup_code(
    user, hash)` (one use; audits used/rejected)

16. `0016_provider_contact.sql`: `providers.office_address / office_phone / office_website`
    (the practice's own contact, optional, length checks; added to the column grant list)

17. `0017_usual_price.sql`: `providers.usual_price_cents` (regular single-visit price, optional,
    $1-$10,000; column grant). Purchase page shows "Regular price" + "Save N%" per package;
    flyers default their savings box from it. Must be a price really charged (settings hint).

18. `0018_explicit_api_grants.sql`: every table/view's Data API grants written out (read from
    the dev project 2026-10-21). No-op on the dev project; makes a FRESH project (production,
    HIPAA, preview branch) match it, since Supabase stops auto-granting new tables on Oct 30.
    Only needs running on a new project, after 0001-0017.

19. `0019_session_trust.sql`: `session_trust` (server-only; one row per Supabase session_id:
    did the person tick "Remember this device" when entering their code). Explicit grants.

20. `0020_passkey_two_step.sql`: `is_two_step_verified()` (used by every table's restrictive policy from
    0004) also accepts a passkey sign-in: `aal2` OR the signed token's `amr` has method `passkey`. Only the
    function changes. **Apply it BEFORE deploying code that lets passkey sign-ins past `requireUser`.**

21. `0021_delete_or_close_provider.sql`: `providers.closed_at` (NOT in the owners' update grant) and
    server-only `delete_provider(provider, actor)` (only with no purchases and no ledger rows; cascades; keeps
    an audit row) and `close_provider(provider, actor)` (stamps closed_at, pauses packages, revokes all
    passes/cards, new private key; keeps purchases/refunds/ledger; no automatic refunds). Both owner-checked
    and audited. UI: Page settings > "Delete/Close this business" (owner re-enters their PASSWORD to confirm, `src/lib/confirm-password.ts`, 5 tries/15 min;
    `remove-actions.ts`). Closed businesses: no purchase page (`loadPublicProvider` filters `closed_at`),
    hidden from the dashboard list (a "Closed" list links to their records), banner on their pages.

22. `0022_virtual_visits.sql`: `visit_ledger.method` ('scan' | 'virtual', deduct rows only; old rows set
    to 'scan') and `request_id` (unique: same request = same visit). Deduction rules moved into server-only
    `record_visit_for_account()`; `record_visit(token…)` (unchanged signature/results) and new
    `record_virtual_visit(provider, client, user, request_id, force)` wrap it. Note "Check-in (online)".

**Every new view** must be created `with (security_invoker = true)` (or altered so), and
covered by an anon/stranger check in a test. Postgres views otherwise bypass RLS.
Then `supabase/seed.sql` (fake demo provider). Tests (each ends with a PASSED result row):
`visit_logic_test.sql`, `access_rules_test.sql`, `provider_setup_test.sql`,
`page_settings_test.sql`, `checkout_test.sql`, `clients_test.sql`, `refunds_test.sql`,
`staff_test.sql`, `external_refunds_test.sql`, `support_test.sql`, `rate_limits_test.sql`,
`backup_codes_test.sql`, `provider_contact_test.sql`, `usual_price_test.sql`, `api_grants_test.sql`, `session_trust_test.sql`, `passkey_test.sql`, `business_removal_test.sql`, `virtual_visits_test.sql`
in `supabase/tests/`.
Re-run all after any schema change.
**New settings columns on providers** must be added to the `grant update (...)` list.

**Every new table or view (from Oct 30, 2026)** needs explicit grants in the SAME migration:
Supabase no longer auto-grants Data API access to new tables in `public`, so without them
supabase-js returns "permission denied" (this also hits a fresh project replaying all
migrations). Always `grant ... to service_role` (the server's admin client), plus only what
the browser-facing roles really need (`authenticated` for RLS-protected staff reads/writes;
`anon` almost never). Server-only tables: grant to service_role only, revoke from anon/authenticated.

**Every new business function** needs `revoke execute ... from public, anon, authenticated`
and `grant execute ... to service_role` (Supabase makes functions browser-callable by
default), plus a privilege check in `provider_setup_test.sql`.

`record_visit` result codes the scanner must handle:
`ok | unknown_code | unassigned | revoked | no_visits | expired | duplicate_recent`

## App (build step 2: local part done; hosting still open)
- Next.js 16 (App Router, TypeScript, Tailwind) in `src/`. Next 16 differs from older
  versions: read `node_modules/next/dist/docs/` before using an unfamiliar API (see AGENTS.md).
- **Cache Components is on** (`next.config.ts`). Anything that reads live data must call
  `await connection()` (or cookies/headers) and sit inside `<Suspense>`, or it gets cached.
- Settings: `.env.example` lists them; real values go in `.env.local` (git-ignored).
  `NEXT_PUBLIC_SUPABASE_URL`, `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY`, `SUPABASE_SECRET_KEY`.
- Database access from the server: `getAdminClient()` in `src/lib/supabase/admin.ts`
  (secret key, bypasses RLS, marked `server-only`). Read settings with `requireEnv()`.
- `/` redirects to `/dashboard` (which sends signed-out visitors to `/login`). The old system check
  page was retired Oct 31, 2026; RLS is proven by `supabase/tests/access_rules_test.sql`.
- Check: `npm run lint` and `npm run build` must both pass.

## Provider login (build step 3: 3a login, 3b two-step, 3c onboarding)
- Supabase Auth, email + password (min 12 chars), email confirmation on.
  Supabase dashboard > Authentication > URL Configuration must allow `SITE_URL/**`.
- Two-step verification (authenticator app, TOTP) is required for ALL staff.
  Enforced twice: `requireUser()` redirects to `/mfa/setup` or `/mfa/verify`, and
  migration 0004 makes the database hide provider data from password-only sessions.
- `src/proxy.ts` (Next 16's name for middleware) only refreshes the session cookie.
  It does NOT protect pages.
- Protect every page, server action and route handler with `requireUser()` from
  `src/lib/auth.ts` (requires two-step). `requireSignedIn()` (password only) is for the
  `/mfa/*` pages alone. Read staff data with `createSessionClient()` from
  `src/lib/supabase/server.ts`, which acts as the signed-in user so RLS applies.
- Routes: `/signup`, `/login` (forms + actions in `src/app/(auth)/`), `/auth/callback`
  (email link, fixed redirect to /dashboard), `/auth/error`, `/dashboard`,
  `/dashboard/new-business` (onboarding; calls `create_provider` with the verified user id).
- Forgot password: `/forgot-password` (always the same "if an account exists" answer) ->
  Supabase email -> `/auth/reset` (code exchange, fixed redirect) -> `/reset-password`
  (`requireSignedIn`; if the user has an authenticator, its code is REQUIRED before
  `updateUser({ password })`, so email access alone can't take over an account; then
  other sessions are signed out). Actions in `src/app/(auth)/password-actions.ts`.
- Backup codes (`src/lib/backup-codes.ts`): 10 one-time codes `xxxxx-xxxxx` (~50 bits),
  made at `/dashboard/security` (shown once; copy/download/print). After two-step setup the
  user lands on `/dashboard/security?setup=1`; the dashboard nags while they have none.
  Lost phone: `/mfa/verify` -> `/mfa/recover` (`requireSignedIn`), or a backup code in the
  reset-password code box. A valid code -> `removeAuthenticator` (admin deletes all TOTP
  factors, which signs the user out EVERYWHERE) + alert email -> `/login?recovered=1` ->
  sign in -> `/mfa/setup`. 5 tries/hour per user. No codes: founder deletes the factor in
  the Supabase dashboard after confirming identity (FAQ says email support).
- Provider purchase pages will live at `/{slug}`. `src/lib/slug.ts` has the slug rules
  (must match the DB check) and a RESERVED list: **add every new top-level route to it.**

## Roadmap pointers (matches plan Section "Build steps")
1 data model (done) -> 2 project (done) + hosting (open) -> 3 provider login/security (done) -> 4 Stripe Connect
(done) -> 5 provider page builder (done) -> 6 purchase flow + email (done) -> 7 wallet passes
(deferred: needs the $99 Apple Developer account and the final name) -> 8 scanner web app
(done) -> 9 dashboard (done) -> 10 flyer generator (done) -> 11 testing/security -> 12 pilot -> 13 physical cards
(provider-printed batches done; print-partner ordering later) -> 14 store app.

## Payments (build step 4: 4a Connect onboarding done; checkout comes in step 6)
- Settings in `src/config/payments.ts`: `connectAccountStyle` ("full" = provider's own
  full Stripe account, Stripe liable for losses; "express" = lighter, WE are liable) and
  `platformFeePercent` (1%). Stripe client: `getStripe()` in `src/lib/stripe.ts`
  (refuses live keys unless `ALLOW_LIVE_PAYMENTS=true`).
- `src/lib/payments/connect.ts`: creates the connected account with **Accounts v2**
  (`stripe.v2.core.accounts`; Stripe refuses v1 account creation for new platforms),
  idempotent per provider, merchant configuration for direct charges; v2 onboarding
  links; syncs `stripe_charges_enabled` from `configuration.merchant.capabilities.
  card_payments.status`. Owner-only: guard with `requireOwner(providerId)`.
- Development uses a Stripe **sandbox** (Connect setup in plain test mode required
  live-mode steps). `STRIPE_SECRET_KEY` is the sandbox's `sk_test_` key.
- Routes: dashboard "Connect Stripe" (server action), `/dashboard/stripe/return`,
  `/dashboard/stripe/refresh`, `/dashboard/stripe/problem`. Status syncs on return;
  an `account.updated` webhook comes with the payment webhooks in step 6.

## Provider setup (build step 5: 5a packages, 5b page settings + terms)
- `/dashboard/business/[providerId]/settings`, OWNER only (`requireOwner`; the DB's
  `providers_update` policy is owner-only too): name, profession preset (fills wording +
  pass label), vocab, neutral pass label (`passLabelProblem` keyword check, hard rule 8),
  brand colour (contrast warning), time zone, slug, public/private, private link
  (`/{slug}?key=...`, regenerable), terms (starter template, not legal advice; each save
  is a new version). Rules in `src/lib/page-settings.ts`.
- Clients can't buy while `terms_text` is empty or Stripe isn't ready (`notSellingReason`).
- Logos: upload in Page settings (`src/lib/logos.ts` checks the real file bytes; SVG is
  refused because it can carry scripts; new random file name each upload; old file
  deleted). `logoUrl()` in `src/lib/branding.ts`; shown via `<ProviderHeader>`
  (`src/components/provider-header.tsx`) on the purchase, thank-you and pass pages, and
  in the pass email. Server Action body limit raised to 2 MB in `next.config.ts`.

## Purchase flow (build step 6: 6a checkout, 6b pass email)
- Public purchase page `/{slug}` (`?key=` for private pages; wrong key = not found).
  Server reads with the admin client after its own checks (`src/lib/payments/checkout.ts`).
  Client gives full name + email only and accepts the current terms version.
- Stripe Checkout as a **direct charge on the provider's connected account** with
  `application_fee_amount` = `platformFeePercent`. Name/email/package snapshot travel in
  the session metadata; **nothing about the client is stored until paid**.
- Visits are granted ONLY by the webhook `/api/stripe/webhook` (signature-verified,
  de-duplicated via `stripe_events`, `checkout.session.completed` on a connected account
  that must match the provider) calling `complete_checkout`.
- `/{slug}/thanks?session_id=` confirms with Stripe, waits for the webhook, links the pass.
- Pass page `/pass/{token}`: QR (token only, hard rule 2) + visits left; no client name or
  email. Helpers in `src/lib/passes.ts`.
- Pass email via Resend (`src/lib/email.ts`, `src/lib/pass-email.ts`): sent once per new
  purchase (idempotency key), QR inline (`cid:`), no health details; failures are logged
  to `audit_log` and never undo the purchase. Test sender `onboarding@resend.dev` only
  delivers to the Resend account's own email until a domain is verified.
- Local webhooks: `npm.cmd run stripe:listen` (script `scripts/stripe-listen.ps1` uses the
  sandbox key from `.env.local`, saves `STRIPE_WEBHOOK_SECRET`, forwards Connect events).
  The Stripe CLI login is NOT used (it was linked to a provider account by mistake).
- In PowerShell, `npm` is blocked by the execution policy on this machine: use `npm.cmd`.
- Free Supabase projects pause after ~7 days without activity. Windows Task Scheduler task
  "Keep Supabase awake" (Sundays 12:00, runs late if the PC was off, hidden via
  `conhost --headless`) runs `scripts/keep-supabase-awake.mjs`: read-only counts, one line
  appended to `keep-awake.log` (git-ignored). Remove the task once on a paid plan:
  `Unregister-ScheduledTask -TaskName "Keep Supabase awake"`.
- `/dashboard/business/[providerId]/packages` (+ `/[packageId]` to edit), owners and
  managers only (`requireManager`). Writes go through `createSessionClient()` so RLS
  (`templates_all` + two-step) also enforces access; no admin client needed.
- Quick start presets live in `src/config/package-presets.ts` (priced from the
  provider's usual per-visit price minus a discount). Shared rules, money parsing and
  formatting in `src/lib/packages.ts` (limits: 1-100 visits, $1-$10,000, expiry 1-3650
  days or never).
- % off (Oct 2026): quick start has an editable % off per preset (`discount_<id>`, 0-90,
  `parseDiscount`); the package form has regular price + % off helpers that work out the
  price (and follow a typed price via `discountPercent`). Only the price is stored. Both
  default the regular price from `providers.usual_price_cents`.
- Packages with sales can't be deleted, only paused (`active = false`). Purchases keep
  their own snapshot, so edits never change past sales.
- UI uses the provider's `vocab_singular` / `vocab_plural` ("visit"/"class"), never a
  hardcoded word.

## Scanner (build step 8)
- `/dashboard/business/[providerId]/scan`, ALL staff incl. scan_only (`requireStaff`).
  Camera (native `BarcodeDetector` where available, else the `barcode-detector` ponyfill
  with its zxing `.wasm` self-hosted at `/vendor/zxing_reader-<version>.wasm`, copied by
  `scripts/copy-scanner-wasm.mjs` on predev/prebuild; `public/vendor` is git-ignored),
  USB scanner / typed code (a pasted pass link also works).
- Server actions call `record_visit` / `undo_visit` with the admin client after the staff
  check; every result code has its own screen. scan_only can undo within 15 minutes;
  owners/managers any time. Beep + vibration feedback.
- Camera needs a secure origin: works on `localhost`, NOT on `http://<LAN-ip>` from a
  phone. Phone camera testing needs https (hosting, or a tunnel).
- Self check-in (kiosk) `/kiosk/[providerId]` (`requireStaff`; outside `/dashboard` so no
  top bar): client-facing full-screen page for a front-desk computer with a USB QR scanner
  (keyboard mode + Enter). Listens to page-wide keydown (no focused input; keys >1 s apart
  start a new code). `kioskCheckIn` wraps the staff `checkIn` (never forces) and trims the
  answer for a public screen: first name + visits left; problems say "see the front desk".
  Result shows 5 s (good) / 8 s (problem). Start button unlocks sound, requests fullscreen;
  wake lock keeps the screen on. "Staff" link (with confirm) exits to the scanner. Advise a
  scan_only account on that computer. Linked from the scan page; FAQ covers buying a scanner.
  Camera mode ("Start with this device's camera"): front camera (`facingMode: user`),
  mirrored preview, same code ignored for 10 s; QR reading shared with the staff scanner
  in `src/lib/qr-detector.ts` (`makeDetector`, `cameraErrorMessage`). Paste also works (testing).
- Dashboard shows scan-only staff the business name via a server-side lookup (RLS hides
  provider rows from them), and has "View purchase page" links.

## Provider dashboard (build step 9: done: 9a clients, 9b refunds/adjust, 9c staff, 9d overview)
- Overview `/dashboard/business/[providerId]` (owners + managers; money figures owner
  only): net sales this month (sales minus succeeded refunds) as the one hero figure,
  tiles for packages sold, check-ins (deducts minus undos) and prepaid visits not yet used
  (+ approx value), each vs last month with ▲/▼ + words (never colour alone); expiring
  in 30 days; last 10 ledger events. Months use the provider's time zone
  (`monthStart` in `src/lib/dates.ts`). $0 "Complimentary" entries don't count as sales.
- Roles: owner = everything; manager = clients, packages, scan (no refunds, Stripe,
  settings, staff); scan_only = scan. Staff page `/dashboard/business/[id]/staff` (owner):
  members (emails via `auth.admin.getUserById`), change role, remove, open invites,
  invite form. Invite = email-based (no secret link): the invitee signs up/in with that
  email, passes two-step, and clicks "Join" on their dashboard (`invite-actions.ts`).
  The owner also gets copyable joining instructions (`inviteText` in `src/lib/staff.ts`),
  since Resend's test sender can only email the account owner.
- Refunds + adjustments: OWNER only, on the client page (`money-actions.ts`,
  `src/lib/payments/refunds.ts`). Stripe refund on the connected account with
  `refund_application_fee: true` (decision: our platform fee is refunded proportionally),
  idempotency key `refund-<refund id>`. Form sends a `requestId` (new per attempt) so a
  double click is the same refund. If Stripe succeeds but `finish_refund` fails, it's logged
  loudly ("PAID BY STRIPE BUT NOT MARKED FINISHED") and the row stays pending.
- Webhook also handles (step 11a, `src/lib/payments/stripe-events.ts`): `refund.created/
  updated/failed` (ours = `metadata.refund_id` -> finish/fail_refund; otherwise a refund
  made in the Stripe dashboard -> `record_external_refund`), `charge.dispute.created`
  (audit `dispute.opened`; overview shows "Needs attention"; balance untouched) and
  `charge.dispute.closed` (audit; if lost -> `record_external_refund` for the dispute
  amount), `account.updated` (re-sync payments status). `stripe-listen.ps1` forwards these.
  An external refund that later FAILS is only flagged (audit + loud log), not auto-reversed.
  **Stripe events can arrive in any order** (a dispute often lands before
  `checkout.session.completed` is recorded). Dispute audit rows store `payment_intent` and
  the overview matches purchases by it; anything that must change balances throws if its
  purchase isn't recorded yet, so Stripe retries. The local CLI listener does NOT retry.
- `/dashboard/business/[providerId]/clients` (search by name/email, visits left, next
  expiry, last check-in) and `/clients/[clientId]` (balance, purchases with accepted
  terms version, full ledger history, pass actions). Owners + managers (`requireManager`).
  Reads use `createSessionClient()` (RLS); pass actions use the admin client after checks.
- Resend pass email (same pass; at most once a minute) and "Cancel pass and send a new
  one" (`reissue_wallet_pass`, then a "reissue" email). `sendPassEmail(purchaseId,
  credentialId, kind, actorId)` with kind `purchase | resend | reissue`.

## Help and support
- `src/app/dashboard/layout.tsx`: slim top bar on every dashboard page: brand -> /dashboard, Help, and
  the account menu (`src/components/account-menu.tsx`: email, Security, Sign out). Only the menu reads the
  login (in Suspense); pages still do their own access checks. No "Signed in as" lines on pages.
- `/dashboard/help`: searchable FAQ from `src/config/help-faq.ts` (edit answers there; the
  fee answer reads `platformFeePercent`) and Contact support (`help/actions.ts`): saved to
  `support_requests` via the admin client after `requireUser`, max 5/hour/user, emailed to
  `SUPPORT_EMAIL` with reply-to = the sender. Form warns: no client health details.
- Two-step at every sign-in on a new device is intentional. The founder WANTS all three
  ways to lighten it (decided Oct 2026): passkeys (check Supabase Auth's WebAuthn support
  when built), Face ID/fingerprint in the store app (step 14), and "remember this device".
- Remember this device (built Oct 2026, `src/lib/session-trust.ts`): a checkbox on the code
  form. It never skips the code: it decides how long the two-step session LASTS, measured
  from the `totp` timestamp in the login token's `amr` claim: 30 days if ticked, 12 hours
  if not (before this, sessions lasted ~400 days). `requireUser` checks it on every request
  (one DB read, cached per request) and sends expired sessions to `/auth/expired` (route
  handler: signs out only if really expired) -> `/login?expired=1`. Signing out always means
  password + code again; migration 0004 (aal2) is untouched.
- Idle sign-out (Nov 11, 2026, HIPAA automatic logoff): `<IdleSignOut>` (`src/components/idle-sign-out.tsx`) in
  the dashboard layout signs staff out after `IDLE_MINUTES` (30, `src/lib/idle.ts`) without activity, with a
  60-second "Still there?" warning; last activity is shared between tabs via localStorage and compared with the
  clock (a laptop that slept past the limit signs out on wake). `idleSignOut` action (local scope only) ->
  `/login?idle=1`. The kiosk is outside `/dashboard`, so never idle-signed-out. A camera scan dispatches
  `ACTIVITY_EVENT`; anything else that works without clicks/keys should too.
- Client-view logging (Nov 11, 2026, HIPAA audit controls): `logAccess()` (`src/lib/access-log.ts`) writes
  `client.viewed`, `clients.listed`, `clients.searched` rows to `audit_log` after the response (`after()`),
  ids only: **never a client's name/email or the search text**. Repeat views by the same person within 10 min
  collapse to one row; searches always log the matched client ids. **Any new page or action that shows client
  names must call `logAccess`.** (Scanner check-ins are already ledger rows.)
- **Passkeys (the founder's TOP priority; plan and security reasoning: `docs/passkey-signin-plan.md`).**
  Supabase can't attach a passkey as the SECOND step (MFA WebAuthn: "not currently supported", Nov 2026),
  so passkeys use Supabase's **Passkeys (Beta)** sign-in (dashboard > Passkeys must be ON; relying party =
  the live site's host, so passkeys don't work on localhost and don't carry over to a new domain).
  `src/lib/passkeys.ts` calls Supabase's `/passkeys/*` API from the server (no browser Supabase client);
  the browser only runs `navigator.credentials` (`src/lib/passkey-browser.ts`). Security page: add (needs
  aal2), list, remove, email alert on add/remove. Sign-in page: "Sign in with a passkey" (hidden while
  Supabase has passkeys off).
  **A passkey sign-in counts as two-step (stage 2, Nov 2026):** Supabase labels it `aal1` with amr method
  `passkey` (measured on the live site). Migration 0020 and `passedTwoStep()` in `src/lib/auth.ts` (used by
  `requireUser` and `/auth/expired`) accept that; keep the two in sync. Supabase only "prefers" Face ID/PIN
  (`userVerification: preferred`), so `userVerified()` in `src/lib/passkeys.ts` REFUSES any passkey answer
  without the user-verified flag before Supabase sees it. Remember-device works on the passkey button too
  (counts the `passkey` amr timestamp). Backup-code recovery deletes all passkeys (admin API). Residual
  risk for the security review: someone calling Supabase's passkey API directly (skipping our server) with
  a passkey that has no Face ID/PIN check would still get an `amr: passkey` token; only possible with a
  passkey the account owner registered outside the app. The authenticator app stays required (first setup,
  new devices, password reset). `requireUser` sends anyone with any verified factor to `/mfa/verify`.

## Design system (Oct 2026)
- Tokens in `src/app/globals.css`: `canvas` (page background), `surface` / `surface-muted`
  (cards), `line` (borders), `ink` / `ink-muted` (text), with dark-mode values. Use them
  (`bg-surface`, `border-line`, `text-ink-muted`) instead of raw zinc greys in new work.
- Colours (Oct 31, 2026, design audit step 2): neutrals are cool, tinted toward the navy (canvas #F4F6F8,
  ink #16243A). Status tokens: `success` / `warning` / `danger` (text), `-soft` (background), `-line`
  (border), `-solid` (filled, under white text; same in dark mode). **No raw Tailwind colours**
  (`red-600`, `zinc-500`...): they don't follow dark mode. Badge/Callout tones are `success | warning |
  danger | neutral` (+ `brand` for Badge); Callout body stays ink, the title takes the colour.
  `.theme-light` keeps an area light in dark mode (the client-facing kiosk).
  `brand` = the product colour (staff app chrome); client pages use the PROVIDER's colour.
  `brand` switches in dark mode (navy -> light green), so filled brand buttons use `bg-brand
  text-on-brand`, never `text-white`. For something that must stay navy in dark mode (the sign-in
  panel), use `bg-[var(--brand-primary)]`.
- Type (Oct 31, 2026, design audit step 1): Figtree (body) + Newsreader (serif: every `h1`, `font-display`
  for big numbers), set in `layout.tsx`. Type scale in `globals.css` `@theme`: text-xs 13px, text-sm 15px
  (body), text-2xl 30px (page titles), text-3xl 36px (figures). Geist Mono only for codes.
- Logo = `<Wordmark>` (`src/components/wordmark.tsx`): `brand.name` split in two (`wordmarkParts`), first
  part bold navy, second green, like `logos/visitbundle-logo.svg` (git-ignored). Colours in `brand.ts`
  (navy #1E3A5F, green #4FAE7A, #6FCF97 on dark). No logo image file in the app, so a rename stays one file.
  Shown in the top bar, sign-in/two-step pages, client "Powered by" footer. Emails: `brandedEmail()` /
  `emailWordmark()` in `src/lib/email-layout.ts` (header on staff invite, backup-code alert, support;
  the client pass email keeps the PRACTICE's branding on top and has the wordmark in its footer).
- Staff building blocks in `src/components/ui.tsx`: `PageHeader`, `Card`, `StatStrip` + `Stat` (+ `Trend`),
  `Badge`, `Callout`, `Notice` (one-line status with icon), `EmptyState`, `Row`, `buttonClass(variant, size)`,
  `PageSkeleton` (Suspense fallbacks: list | overview | form | fields | client; never a "Loading…" line).
  Icons: `src/components/icons.tsx`. **No typed symbols as icons** (✓ ⚠ → ← ▲ ↗): use `<Icon>`. A "…" is
  fine on in-progress button labels ("Saving…").
- Shape (Oct 31, 2026, design audit step 3): TWO radii only: `rounded-md` (6px) for buttons, inputs, nav
  items and boxes inside a panel; `rounded-xl` (12px) for panels on the canvas. `rounded-full` only for
  pills and dots. No drop shadow under staff panels (border only). Group related content in one panel
  with `divide-y` sections instead of a card each (see the client page: 3 panels, balance in the header).
  Building blocks: `<Card title padded={false}><Sections><Section title description>…` (`ui.tsx`). Page
  settings (3 panels + danger zone), Packages (list + "Add packages"), Staff (Team + Invite) and Security
  ("Signing in") use them.
- Staff shell: `dashboard/layout.tsx` (sticky top bar on the canvas); business pages get a
  role-aware sidebar (`dashboard/business/[providerId]/layout.tsx` + `components/business-nav.tsx`).
  On phones (below `lg`) it's a fixed bottom bar instead: items with `bar: true` (managers: Overview,
  Clients, Scan, Packages; scan_only: Scan, Self check-in), Scan as the raised round middle button, and
  "More" opening a sheet with the rest + All businesses. The layout sets `viewportFit: "cover"` and pads
  pages by `5rem + env(safe-area-inset-bottom)` so the bar clears the iPhone home indicator and never
  covers content. The sidebar/bar is a convenience: pages still check access themselves.
- Client pages (purchase, thank-you, pass) use `src/components/client-shell.tsx`
  (`ClientShell`, `ClientCard` with the provider-colour top bar, `ClientHeader`); office
  contact in the footer except on the pass page (kept discreet).
- Sign-in, sign-up, password and two-step pages use `src/components/auth-frame.tsx` (from the
  (auth) and mfa layouts): on wide screens a navy brand panel (a decorative wallet-sized pass card with the wordmark printed on it and
  punch dots, `brand.tagline` + "checked in with a scan") and the form on plain white; on phones the wordmark
  above the form. Pages keep their own `<main>`; the frame strips its padding.
- Focus: one global `:focus-visible` outline in `globals.css` (`--focus-ring`: navy, light green in dark
  mode). Don't remove outlines; only use `outline-none` where a custom focus style replaces it.
- Copy (Oct 31, 2026, audit step 5): helper lines only where a mistake costs money or access (refunds,
  cancelling passes, roles, terms, prices, expiry rules); everything else is short or goes in the Help FAQ.
  Nov 2, 2026 pass (founder's picks): no business name under page titles (the sidebar shows it), no
  subtitle/description lines where the title says it, month in the figure ("Sales in October") instead of an
  eyebrow, one-line Security explanations (full warnings where the action happens). Kept on purpose: sidebar
  group headings, table headings, "Leave unticked on a shared computer".
- Older pages were moved onto the tokens with a class-for-class pass;
  new or reworked pages should use the `ui.tsx` components directly.

## Flyers, signs and QR cards (steps 10 and 13a)
- Design styles shared by both (`src/lib/design-styles.ts`): professional, warm, minimal,
  classic, bordered, modern (top colour bar), all built on the provider's brand colour; heading fonts (`DESIGN_FONTS`,
  Google fonts self-hosted via next/font in `src/lib/design-fonts.ts`, variables on <html>,
  preload off). Choices remembered per browser (localStorage), never on the server.
- Flyers `/dashboard/business/[id]/marketing` (requireManager): flyer, 5x7 counter sign,
  table tent, social post (`marketing/social` route, next/og; no WebP logos there; next/og
  CRASHES on style keys set to `undefined`, so add optional styles with `...(cond ? {..} : {})`;
  the Download button fetches the PNG and saves it from a blob URL). Content
  from the provider's own ACTIVE packages (`src/lib/marketing.ts`, `src/lib/flyer-content.ts`).
  QR = purchase page URL (includes `?key=` for private pages; the page warns). Printing is
  the browser's Save as PDF at real size (`@page` + print CSS inside the component).
- QR cards `/dashboard/business/[id]/cards` (requireManager): `create_card_batch` (audited),
  print on Avery 28371 (2x5, 0.75in sides, 0.5in top, start-position picker, 1/16in nudges
  saved per browser) or one per page for a card printer; print area is a portal on <body>.
  Reprint = unassigned cards only. Card QR = the bare token (hard rule 2). Printed: logo/name,
  office contact, neutral pass label. NOT printed: client name, package, punch boxes.
- Linking: scanning an unassigned card shows "New card"; owners/managers search clients
  (`findClientsForCard`, same safe search rule) and `linkScannedCard` -> `link_card` (audited),
  then "Check in now". scan_only staff are told to ask a manager. Client page lists linked
  cards with "Cancel card" (`revoke_credential`, audited). Kiosk treats new cards as "see desk".
- Office contact (Page settings > Office contact, `cleanContact`/`contactLines` in
  `src/lib/page-settings.ts`) prints on cards, flyers, signs, tents and social posts.
- Later: "Request printed cards" through a print partner (quotes needed; see business plan).

## Installable app ("Add to Home Screen")
- Manifest `/app.webmanifest` (route handler `src/app/app.webmanifest/route.ts`; name,
  colours from `brand`; start_url `/dashboard`; standalone). Linked ONLY on staff pages via
  `installableApp` (`src/lib/app-metadata.ts`) in the dashboard, (auth), mfa and kiosk
  layouts, never on purchase/pass pages (a client saving their pass mustn't land on the
  dashboard). Root layout sets `viewport.themeColor`.
- Icons drawn from brand.ts (`src/lib/app-icon.tsx`: the full wordmark, white + light green on navy,
  in Figtree from `@fontsource/figtree`; files listed in `outputFileTracingIncludes`):
  `/app-icon/192`, `/app-icon/512`, `/app-icon/maskable-512`, `src/app/apple-icon.tsx`,
  `src/app/icon.tsx` (tab icon). Default favicon removed.
- No service worker / offline cache on purpose (client data stays on the server).
- `<InstallApp>` card on the dashboard (`src/components/install-app.tsx`): one-click on
  Chrome/Edge/Android (`beforeinstallprompt`), Share > Add to Home Screen steps on iPhone/
  iPad, hidden when already installed or after "Not now" (localStorage).
- Phones can only install from a real https address, so phone testing waits for hosting.

## Security hardening (step 11b)
- Headers on every response (`next.config.ts`): CSP `frame-ancestors 'none'`, `base-uri`,
  `object-src 'none'`, `form-action 'self' https://*.stripe.com` (add any new form/redirect
  target here); X-Frame-Options DENY; nosniff; Referrer-Policy strict-origin-when-cross-
  origin (keeps pass and `?key=` links from leaking); Permissions-Policy camera=(self) only;
  HSTS in production. No script CSP yet (Next inline scripts need nonces; revisit at hosting).
- Login cookies are httpOnly + sameSite lax (+ secure in production), set in
  `src/lib/supabase/cookie-options.ts` and used by both `proxy.ts` and `server.ts`.
  Consequence: **never create a browser Supabase client**; all Supabase calls stay on the server.
- Rate limits (`src/lib/rate-limit.ts`, `allow(kind, who, LIMITS.x)`; IPs/emails hashed):
  checkout 10/10 min per IP + 5/hour per email, sign-in 20/10 min per IP, reset 5/hour per
  IP, scanner 120/min per user, support 5/hour per user, authenticator codes 10/15 min per user,
  sign-up 10/hour per IP. Self-review results: `docs/security-review.md` (Nov 7, 2026). If the check errors it ALLOWS and
  logs (never locks everyone out). IP = first `x-forwarded-for`: confirm the host sets it
  honestly when choosing hosting.
- Admin-client review (Oct 2026): every use in `src/app` follows a `require*` check, a
  verified Stripe signature, or an unguessable token/session id. Keep it that way.

## Privacy policy and terms (Nov 7, 2026, DRAFTS awaiting the attorney)
- `/privacy` and `/terms` (`src/components/legal-page.tsx`); company facts in `src/config/legal.ts`
  (operator legal name, contact inbox, governing state: founder to confirm). A "Draft" notice shows until
  `attorneyReviewed: true`. Linked from the client page footer (`ClientShell`) and sign-up. The marketing site
  links here too. **If the app starts collecting something new or adds a service provider, update `/privacy`
  in the same commit.**

## Monitoring (Nov 2026; details and setup: `docs/monitoring.md`)
- `alertFounder(title, details)` in `src/lib/alerts.ts` emails ALERT_EMAIL (else SUPPORT_EMAIL): throttled
  (same title once per 15 min, max 20/hour), never throws, scrubs emails/pass codes/`?key=`. **Never put
  client names or emails in alert details.** Called from `src/instrumentation.ts` (`onRequestError`: every
  server error, reported by route FILE path, never the real URL), the Stripe webhook (failures), refunds
  (paid-but-not-recorded, external refund failed) and disputes (opened/closed, one email per dispute).
- `/api/health` (200 ok / 503 with the failed check names) for the uptime monitor (UptimeRobot, set up by the
  founder). Friendly `error.tsx`, `global-error.tsx`, `not-found.tsx` in `src/app`.
- Not covered: browser-only errors. Before real data, alerts move to the BAA email service.

## Virtual (online) visits (built Nov 28, 2026)
Why: a therapist in the provider survey would only use the app "if it supported virtual practice".
- **Built:** client page > "Online session" panel > "Record online visit" (`virtual-visit.tsx`,
  `visit-actions.ts`, owners + managers): confirm step, requestId per attempt, duplicate-in-2-min asks
  again (force), Undo via the scanner's `undoCheckIn`, audit `visit.recorded_online`, scanner rate limit.
  History and the overview feed show "Check-in (online)". Migration 0022 + `virtual_visits_test.sql`.
- **Original spec (Option 1):** "Record virtual visit" button on the client page, owners + managers
  (`requireManager`). Deducts one visit WITHOUT a scan, still through `record_visit()` (hard rule 5): add a
  "how" value to the visit (scan | virtual) in a new migration, so the ledger/history shows it; same result
  codes, soonest-expiring package first, Undo works as for scans. Confirm step before deducting (no double
  clicks: request id). Audit row; activity feed shows "Checked in (online)". New migration needs grants +
  test (see Database rules); re-run all tests.
- Optional with it: package label "In person / Online / Either" (display only, shown on the purchase page).
- Later, only if providers ask: Option 2, client self check-in for online sessions from the pass page
  (provider opt-in per package, off by default, undoable).
- Rejected: syncing with SimplePractice/Zoom (no open API, pulls appointment data: breaks minimal-data rule).
  No video or appointment details ever stored here.

## Open decisions
- Email provider for real clients: Resend (testing) has no advertised BAA. Decide with the
  hosting/BAA decision; a verified sending domain is needed either way.
- Resending a pass email / rate limits on repeat purchases: not built yet (steps 9, 11).
- **Pricing (founder decided Nov 21, 2026): monthly fee ONLY, $19.99/month founder price, we take nothing
  from sales** ("nothing off the top" is the pitch). **Updated Nov 28, 2026, stages:**
  (1) **Founders = first 50 practices: $19.99/month AND 0% of sales, locked in for life** (the founder
  promise covers both; founder terms must say so; record a founder flag + join date when billing is built).
  (2) **Practice 51+: $29.99/month, 0% of sales** (decided). (3) Later pricing for new practices
  (e.g. adding a sales-fee option) is UNDECIDED: don't build or promise it. Existing practices always keep
  their price or get generous notice; new pricing is shown before sign-up. A future per-practice fee would
  need a per-practice setting (today one global `platformFeePercent`).
  **Done Nov 21, 2026 (2a0f10a): `platformFeePercent` = 0** in `src/config/payments.ts`;
  checkout sends no application fee while it's 0, and help/terms wording follow the setting (the refund
  `refund_application_fee: true` is harmless at 0). A monthly subscription (Stripe Billing on the platform account) is NOT
  built yet. The business plan doc (Draft v4) still says subscription + small platform fee: update it.
  Survey and call sheet test the $19.99 price.
- Stripe account style (who is liable for chargebacks/negative balances): testing with
  "full"; decide with the attorney before pilot. One setting in `src/config/payments.ts`.
- Lost authenticator phone WITHOUT backup codes: manual (confirm identity, then delete the
  factor in Supabase > Authentication > Users). Decide the identity check before pilot.
- Shared front-desk devices for scan_only staff: two-step may need a different approach.
- Pay over time (Klarna etc.): Checkout sets no `payment_method_types`, so methods the provider
  turns on in their Stripe dashboard should appear. Untested; test purchase + pass + refund in
  the sandbox before pilot, and check Klarna's rules for health services. Webhook ignores
  sessions not `paid` at completion (delayed methods like ACH would need `async_payment_*`).
- Final product name: **VisitBundle** (visitbundle.com, bought on Cloudflare under the business
  account Oct 24, 2026) chosen after a council
  review. **USPTO search (founder, Nov 1, 2026): no exact "VisitBundle" mark; similar names exist (e.g.
  "Bundly", "Visit…" marks).** No exact match isn't clearance: the attorney judges whether any similar mark
  in a related class is a confusion risk. **Founder decided Nov 7, 2026: the name is final** (skipped the
  practitioner reactions). Only the attorney's trademark answer (questions 6-7 in `docs/hosting-options.md`)
  could still change it; then edit `src/config/brand.ts` (one line; logo, icon, titles and emails follow).
  Risk: "bundle" also means fixed-price procedure bundles (MDSave) in cash-pay healthcare.
  Attorney and the $99 Apple Developer account wait on funding (founder asking family, Nov 2026).
- Domain layout (decide BEFORE pilot: purchase-page URLs get printed into QR codes on flyers,
  signs and cards): likely marketing site on `visitbundle.com` (founder's Lovable, under the
  business account, never the practice's) and this app on `app.visitbundle.com`. No tracking
  pixels/analytics on app pages; no "HIPAA compliant" claims on the marketing site. Needed before Apple pass setup and the
  Stripe platform name.
- **Marketing site plan (decided Nov 28, 2026; built in Lovable, VisitBundle workspace).** Lovable prompt:
  `demo/lovable-prompt.md`; upload pack (9 images): `demo/lovable-upload/`; full assets: `demo/website-assets/`
  (all git-ignored). **Now: ONE page** (hero, how it works, online sessions, practice at a glance, flyers/cards,
  who it's for, video, founding pricing, built with care, FAQ, closing) **+ /privacy**. Every "Join early
  access" button opens the survey (one list). No HIPAA/Wallet/Klarna claims. The Nov 21 walkthrough video
  still shows Klarna + Apple/Google Wallet scenes: re-cut before it goes public (or hide the video).
  **Later, in this order:** (1) after the first few weeks of outreach: pages per profession (/therapists,
  /chiropractors…, same layout, trade-specific wording, linked from matching outreach messages) for the groups
  that respond best; (2) once billing exists and real customers ask questions: separate Pricing and FAQ pages;
  (3) if people ask who's behind it: a short About page; (4) long term, only if Google traffic is wanted: guides
  or a blog. Logo: placeholder; pay a designer once funded (swap is one file).
- Hosting provider with BAA: options, prices (Oct 2026) and attorney questions in
  `docs/hosting-options.md`. Recommended: free Vercel Hobby + current Supabase now (fake data
  only, gives real https links); BAA setup chosen after the attorney answers. Step-by-step for the
  test deploy (env vars, Supabase redirect URL, hosted Stripe webhook): `docs/hosting-test.md`.
  **Preferred HIPAA route (Oct 31, 2026): AWS (setup D in `docs/hosting-options.md`)**, about
  $30-60/month (+ safety extras $60-100), BAA free in AWS Artifact, no setup fee. RDS Postgres,
  Amplify Hosting (NOT App Runner: not confirmed HIPAA-eligible), Cognito (logins + TOTP), SES,
  S3, KMS. Costs a one-time ~8-12 session rebuild (Supabase Auth/DB, Resend, Vercel go away);
  do it only after demand is proven. No NAT gateway.
  **HIPAA risk assessment (DRAFT v0.1, Nov 11, 2026): `docs/hipaa-risk-assessment.md`** (data inventory,
  risk register R1-R20, safeguards checklist, action plan). Built from it (Nov 11): idle sign-out (R5) and
  client-view logging (R6), see "Help and support". Still open in the app: field warnings on notes/package names
  (R7), an "access history" screen for owners. Redo the assessment before the pilot.
  Self-hosting the Supabase stack on AWS was considered and rejected (Oct 31, 2026: ongoing
  server upkeep for a solo founder). Break-even (~$3-10k sales/month at 1%), security-review
  scope and attorney questions 8-9 (referral payouts, state prepaid-services laws) are in the doc.
- Market (decided Oct 2026): doctors and therapists first, yoga/wellness instructors after.
  So plan on a BAA setup (AWS, setup D) before the pilot, unless the attorney says the first
  (cash-pay) providers aren't covered entities. The founder is also weighing a studio-first
  30-day social media test (no BAA likely needed; confirm with the attorney) to prove demand
  before the AWS move. The old ~$1,100+/month figure applies only to Supabase/Vercel HIPAA plans.

## Working style
- Make small, testable steps. After each step, say what to run to check it works.
- Ask before adding dependencies or services that cost money.
- Keep the data model and this file in sync.
- After each commit, push to GitHub (`git push`; private repo
  github.com/Millerlite35/prepaid-visits-app, branch `main`).
