# Email authentication foundation — audit and implementation plan

Date: 2026-12-12
Repository: Snapo98Rus/nfs-nl-helper
Working branch: feature/email-auth-foundation
Production branch: main (not modified)

## Preserved source files
- `index.html` before changes: Git blob `574c5546be08de7d8a0f2d64278366b0905e4fc6`
- `admin.html` before changes: Git blob `1c80ede23fd9e6e39dead5f07fa0fc442e720ffb`
- Copies are stored on this branch under `backups/pre-email-auth-2026-12-12/`.

## Supabase baseline (read-only audit)
- Project: NFS No Limits Helper; region eu-west-1; PostgreSQL 17.12; status ACTIVE_HEALTHY.
- Organization plan: Free.
- Public tables: `cars_templates` (6 rows), `user_progress` (10 rows), `template_suggestions` (122 rows). All three have RLS enabled.
- `auth.users` currently has 0 rows.
- No recorded database migrations were returned by the project migration listing.
- Existing progress data is keyed by `telegram_user_id`; keep this field and all rows intact during migration.
- Existing policies trust the caller-supplied `x-telegram-user-id` HTTP header via `request_telegram_user_id()`. This is not proof of Telegram identity and permits identity spoofing. Do not extend this mechanism to browser login.
- The admin page also sends the same unverified header. It must be migrated together with the player page.
- Security Advisor currently reports mutable search_path warnings for three public functions: `is_template_admin`, `request_telegram_user_id`, and `set_updated_at`.

## Intended identity model
- Keep one canonical player profile per Telegram ID and retain the existing `user_progress.telegram_user_id` values.
- Add a profile table and a mapping from authenticated Supabase user IDs to that profile. This permits a player to use a verified Telegram session on more than one device and a confirmed email session in a browser without creating duplicate progress profiles.
- First Telegram access: create a Supabase anonymous Auth session, verify Telegram WebApp `initData` server-side using a private bot-token secret, then map that Auth user to the canonical Telegram profile.
- Linking email: while signed in to the verified Telegram-linked session, request email confirmation using Supabase Auth. After confirmation, record the verified email association.
- Browser login: use passwordless email OTP/magic link with account creation disabled; allow only an already-linked email. Resolve the authenticated user to the same Telegram profile before loading local state or syncing.
- Rework RLS to use `auth.uid()` and the server-created mapping, not request headers or user-editable metadata. Keep public template reads; restrict progress and suggestions to the mapped owner; keep template writes limited to verified admins.
- Migrate both `index.html` and `admin.html` as a coordinated change. Do not remove or rename existing progress fields.

## External setup required before live email testing
- The project is on the Free plan. Supabase's built-in SMTP sends only to organization team addresses and is limited to 2 messages/hour; configure a custom SMTP provider or Send Email Auth Hook before testing with ordinary player addresses.
- Enable anonymous sign-ins in Supabase Auth so Telegram-only users can establish a session before linking email.
- Add the Telegram bot token as an Edge Function secret named `TELEGRAM_BOT_TOKEN`. Never put the bot token in either HTML file or Git.
- Add the deployed app URL to Supabase Auth redirect allow-list.
- Keep email confirmation enabled. Do not enable open email sign-up: browser login must not create a second, unlinked profile.

## Safety boundary
No production database DDL, RLS policy changes, Auth settings, Edge Function deployments, or production-branch edits were performed during this audit. Implementation and verification will be developed on the working branch first. Production changes must be additive and tested against a backup/export before rollout.


## Backup completed — 2026-12-12
- Source files `index.html` and `admin.html` are preserved in `backups/pre-email-auth-2026-12-12/` on the working branch.
- A database-side snapshot schema `backup_20261212` was created in the Supabase project.
- Data copies: `backup_20261212.cars_templates` (6 rows), `backup_20261212.user_progress` (10 rows), and `backup_20261212.template_suggestions` (122 rows).
- Row counts and MD5 checksums were compared against the live tables; all three checksums match exactly.
- `backup_20261212.schema_snapshot` stores column definitions, constraints, RLS policies, public function definitions, triggers, and indexes.
- This is an in-database rollback snapshot, not an off-site physical/logical database dump. The repository is public, so player records and Telegram identifiers were deliberately not uploaded to GitHub.
- The Supabase organization is on the Free plan; Supabase documents that automated daily backups are for Pro, Team, and Enterprise. A portable external dump still needs to be created using Supabase CLI `db dump` from a trusted machine with the database connection string. Do not share the database password in chat.

## Follow-up implementation analysis — 2026-12-12

### Current application integration points
- The player page currently derives its identity in `detectCurrentUser()` from Telegram WebApp data, with URL/localStorage debug fallbacks. Its local storage key is `nfs_nl_assistant_v3_<telegram-id>`.
- Cloud persistence is implemented with direct PostgREST fetch calls in the `CloudStorage` module. `buildHeaders()` sends the publishable key as both `apikey` and bearer token plus the caller-controlled `x-telegram-user-id` header.
- Progress rows remain keyed by the existing `telegram_user_id` and `car_id`; the serialized payload includes the existing progress, warehouse, completion, overrides, and history JSON fields.
- The admin page independently derives `CURRENT_USER_ID` from Telegram WebApp data, URL query `tg_id`, or localStorage debug ID, and sends the same caller-controlled Telegram header. Both clients must move together; the URL/debug identity fallbacks cannot grant privileges.
- Neither page currently initializes Supabase Auth or uses an Auth session. This is a migration of the identity/session layer, not a small email-field-only change.

### Supabase capability verified against current documentation
- Supabase documents converting an anonymous Auth user by linking an email identity with `auth.updateUser({ email })`; the user confirms the email by link or six-digit OTP. This is a better fit than creating a second Auth user, because the email identity is added to the same Auth user/session.
- Supabase documents passwordless email login through `signInWithOtp`; `shouldCreateUser: false` prevents creating an account during browser sign-in.
- Manual identity linking must be enabled for anonymous-user conversion. Site URL and redirect allow-list must be configured.
- Important caveat: an anonymous Supabase user must first be created and securely associated with a Telegram identity. The app must never trust `initDataUnsafe`, URL `tg_id`, or localStorage as proof. Telegram `initData` must be validated server-side before linking the Auth user to the canonical Telegram ID.
- Supabase Auth automatically links identities in some same-email cases; the application must still explicitly enforce the canonical Telegram-profile mapping and reject conflicts. No automatic progress merging is permitted.

### Backup schema access check
- `backup_20261212` currently has no USAGE privilege for either `anon` or `authenticated`; the backup schema is not exposed to those API roles through schema usage.
- No changes were made to production Auth settings, RLS, tables, Edge Functions, or application HTML during this follow-up.

### Remaining safety gates before implementation/deployment
1. Obtain a portable external database dump. The in-database snapshot is verified, but it is not an independent backup.
2. Implement and test the server-side Telegram verification and profile mapping in an isolated development path.
3. Build the client session migration in both HTML files, preserving local-storage keys and existing progress serialization.
4. Replace header-based ownership/admin checks with JWT-backed authorization and test player/admin boundaries.
5. Only then propose the exact production settings and deployment sequence. No live RLS/Auth cutover before all tests pass.

### Current official references reviewed
- Supabase anonymous user conversion: https://supabase.com/docs/guides/auth/auth-anonymous/convert
- Supabase passwordless email sign-in: https://supabase.com/docs/guides/auth/auth-email-passwordless
- Supabase Auth identities and linking: https://supabase.com/docs/guides/auth/identities
- Supabase Edge Function authorization headers: https://supabase.com/docs/guides/functions/auth-headers
