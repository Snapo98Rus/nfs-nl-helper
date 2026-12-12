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
