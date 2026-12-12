# Email login implementation — staged rollout

Working branch: `feature/email-auth-foundation`. Production `main` and live Supabase Auth/RLS settings are not changed by this commit.

## Identity rules implemented in the backend foundation

- One Supabase Auth user maps to one existing Telegram profile.
- The canonical progress key remains `user_progress.telegram_user_id`; no progress rows are moved or merged.
- Telegram identity is accepted only after validating the raw WebApp `initData` HMAC with the server-only `TELEGRAM_BOT_TOKEN`.
- The HTTP `x-telegram-user-id` header is no longer an identity source after the migration is applied.
- The database rejects attempts to bind an Auth user to a second Telegram ID or a Telegram ID already mapped to another Auth user.
- Email confirmation is performed on that same Auth user with Supabase Auth identity linking. Browser OTP must use `shouldCreateUser: false`.

## Files in this foundation

- `supabase/migrations/20261212235000_email_identity_mapping.sql`: additive schema and RLS cutover migration. **Not applied to production.**
- `supabase/functions/verify-telegram-identity/index.ts`: validates Telegram initData and binds the authenticated Supabase user to the canonical Telegram ID. **Not deployed.**

## Why the live cutover is deliberately not automatic

The currently deployed HTML files still send the caller-controlled `x-telegram-user-id` header and do not establish Supabase Auth sessions. Applying the RLS migration before both clients are updated would lock existing players and the admin panel out. Therefore this branch keeps the live project untouched until the player and admin pages are migrated and tested together.

## Required Supabase configuration before testing email delivery

1. Enable anonymous sign-ins.
2. Enable manual identity linking.
3. Keep email confirmations enabled; do not enable public email sign-up.
4. Configure custom SMTP (the Free-plan built-in SMTP is restricted to organization team recipients and low volume).
5. Add the deployed app URL and the exact callback URL to Auth redirect URLs.
6. Set Edge Function secret `TELEGRAM_BOT_TOKEN` in Supabase Dashboard > Edge Functions > Secrets. Never put it in HTML or Git.
7. Deploy the Edge Function only after setting the secret.

## Client API sequence for the next stage

- Telegram launch: create/restore an anonymous Supabase session, POST raw `Telegram.WebApp.initData` to `verify-telegram-identity` with that session's access token, and only then initialize local/cloud state using the returned canonical Telegram ID.
- Link email: while using that verified session call `auth.updateUser({ email })`; the user confirms the email. The mapping remains attached to the same Auth user.
- Browser: call `auth.signInWithOtp({ email, options: { shouldCreateUser: false, emailRedirectTo } })`; after callback, read `public.current_telegram_user_id()` and refuse access if it returns an empty value. Do not create or merge a profile.
- Admin: use the same verified Auth session and database admin mapping; never authorize from URL parameters, localStorage, `initDataUnsafe`, or a custom request header.

## Verification still required

The migration must be tested on a non-production database with the existing schema/data snapshot before applying it to production. Test player ownership, two separate Auth users, duplicate mapping conflicts, browser magic-link return, email already bound to another user, and admin permissions. At the time this checklist was first written, both HTML clients were unchanged; their subsequent Auth migration is documented in the following section.


## Client migration — 2026-12-12

The player and admin pages now contain the first client-side Auth integration:

- Both pages load the Supabase JS UMD client and restore a persistent Auth session.
- Telegram launches create an anonymous Auth session when needed, then send the raw `Telegram.WebApp.initData` to `verify-telegram-identity`. The app uses the Telegram ID returned by the verified server response.
- Browser launches require an existing Auth session. If none exists, the page offers passwordless email sign-in with `shouldCreateUser: false`; an authenticated user without a Telegram mapping is signed out and refused access.
- The player page adds an «Аккаунт» action that calls `auth.updateUser({ email })` on the existing Auth user; it does not create another player profile.
- Both clients now send the Auth access token in the Authorization header and no longer send `x-telegram-user-id`. URL/localStorage identity fallbacks were removed from the authorization path. The admin link no longer passes a Telegram ID in the URL.
- The original player localStorage key continues to use the verified canonical Telegram ID, preserving the existing local progress namespace.

### Static verification completed
- Both updated HTML files were fetched again from the feature branch.
- Each file contains two inline JavaScript blocks; both blocks pass JavaScript syntax compilation using `new Function`.
- Confirmed in both files: no `initDataUnsafe` identity use, no `x-telegram-user-id` request header, and no debug-ID fallback.
- DOM-ready handling was adjusted so the async Auth bootstrap cannot miss the `DOMContentLoaded` event.

### Not yet verified / not deployed
- The SQL migration has not been applied; the Edge Function has not been deployed.
- Supabase Auth settings (anonymous sign-ins, manual identity linking, email confirmations, redirect allow-list) and custom SMTP have not been configured or verified.
- Browser magic-link delivery, Telegram HMAC against a live launch, RLS ownership, admin access, and progress sync have not been end-to-end tested.
- The project remains on the pre-cutover production schema. Do not deploy these HTML files as production until the migration and Edge Function are installed and the complete test sequence passes.
