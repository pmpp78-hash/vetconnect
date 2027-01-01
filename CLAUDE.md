# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

VetConnect — a professional social network for veterinarians. The UI is a single React file (`src/App.jsx`, ~5300 lines) deployed as a Vite static site on Vercel. Two serverless functions proxy LLM providers, and Supabase provides auth and all persistent data.

```
index.html / src/main.jsx   — mount point; renders <VetConnect/>
src/App.jsx                 — the entire UI (theme, i18n, every tab, Settings, auth screens)
src/lib/supabase.js         — Supabase client singleton (anon key)
src/lib/call.js             — peer-to-peer calls (WebRTC)
api/diagnosis.js            — POST /api/diagnosis (differential diagnosis, 4 providers)
api/jobs-report.js          — POST /api/jobs-report (job-market report, 4 providers)
supabase/migrations/0001…0021 — schema, RLS, triggers; run manually, in order, in the Supabase SQL editor
vercel.json / vite.config.js / env.example
```

## Commands

```bash
npm install
npm run dev       # Vite, frontend only — /api/* is NOT proxied, so AI features 404
vercel dev        # frontend + api/*.js together; needs ANTHROPIC_API_KEY in .env.local
npm run build     # vite build -> dist/
npm run preview   # serve dist/
```

- No lint, no test runner, no test files. There is no test command and no single-test command. Verify UI changes by running the app, and verify the build with `npm run build`.
- Local env: `cp env.example .env.local`, then fill in `ANTHROPIC_API_KEY` (and the optional provider keys), `VITE_SUPABASE_URL`, `VITE_SUPABASE_ANON_KEY`.

## Architecture of `App.jsx`

Everything is one file, styled with inline style objects. There is no CSS framework.

- **Theme**: `LIGHT`/`DARK` tokens and the style factories `card()`, `btn()`, `inp()`, `tag()`, `ava()`. Each takes the active theme `C`.
- **i18n**: `LANGS`, `TR`, `getTR(lang, key)`, read via `t(key)`. Missing keys fall back to Portuguese.
- **Navigation**: `useState` tab switching (`mainTab`), no router. The `TABS` map at the bottom of `VetConnect()` maps tab ids to components. `ActiveComp` receives `C`, `t`, `isMobile`, `setMainTab`, `me`, `profileLoaded`, `onSignOut`, `onProfileSaved`, and the settings props (`email`, `settings`, `directoryVisible`, `dark`, `setDark`, `currentLang`, `setLangOpen`, `onSettingsSaved`).
- **Components must stay at module scope.** `Settings` used to be defined inside `VetConnect()`, which made React remount it on every render and lose its local state. `SettingsScreen` is now top-level. Any new tab component should follow the same rule.
- **Auth state** lives in `VetConnect()`: `session` (`getSession` + `onAuthStateChange`), `profile` (row from `profiles`, refetched via `refreshProfile`), and a derived `me` object shaped like a user record (`id`, `name`, `spec`, `avatar`, `country`, `license`, `bio`, `interests`). `onboarded = !!session` and `onboardLoaded = session !== undefined` gate the splash/login/app branching.
- **Notifications**: `notifications` rows arrive through a realtime subscription in `VetConnect()` and are shown in `NotifPanel` and as toasts. The browser `Notification` is gated by `profile.settings.notif_push`, read through `notifPrefsRef` because the subscription is set up once per user.
- **AI calls**: `AIDiagnosis` posts to `/api/diagnosis` and `Market`'s report modal posts to `/api/jobs-report`. Both send `provider` (`anthropic` default, `gemini`, `openai`, `deepseek`). The response echoes `provider`, and a diagnosis is stored in `diagnosis_history.result`. Errors carry `.status` and `{error: string}`.
- **Mock data**: only reference/catalog content remains (`SUPPLIERS`, `DRUGS`, `PROTOCOLS`, `SYMPTOMS`, `LEARN_ADS`, lab panel definitions). Everything that represents user or clinical activity reads from Supabase.
- **Persistence**: `usePersistentState` stores `vc_dark`, `vc_lang` and `vc_beta_dismissed` in `localStorage`, per browser.
- **Own content**: authors edit and delete their posts, cases, jobs, listings, courses and events through `OwnerActions` + `EditModal`, backed by `updateRow` / `confirmDeleteRow`. Ownership is enforced by RLS; the UI only hides the buttons. Deleting a post also removes its files from `post-media`.
- **Moderation**: `ModCtx` carries `isAdmin`, `blockedIds`, `blockUser`, `reloadBlocks`. `ContentMenu` ("⋯") goes on any content by someone else; `VerifiedBadge` goes next to a name. The `Moderation` tab only appears for rows in `admins`.
- **Calls**: peer-to-peer WebRTC, up to 4 people, no video provider. `openCall()` (from `CallCtx`) runs `joinCall()` in `src/lib/call.js`; `VideoCall` is the screen. Set-up messages use the private Realtime channel `call:<conversation|meeting|quick>:<uuid>`, guarded by `can_join_call()` (0021). There is only STUN, no TURN server, so some strict networks cannot connect.
- **Not real**: live streaming. `Learn`'s watch screen has chat but no video.

## Data access and RLS

Two access patterns, and they must not be mixed:

- **AI calls** go through `api/*.js` with secret keys on the server. `api/_guard.js` requires a Supabase session and enforces a per-user quota (migration 0018). Never call a provider from the browser.
- **Supabase** is called directly from the browser with the anon key. All access control lives in RLS. Add the table with its policies in a new migration before you write the query.

Patterns in the schema:

- Most tables: `select` for any authenticated user, writes only by the owner (`auth.uid() = author_id` or the equivalent column).
- Private tables, owner-only `select`: `diagnosis_history`, `notifications`, `saved_jobs`, `course_enrollments`, `account_deletion_requests`, `supplier_applications`, `supplier_requests`. `job_applications` is readable by the applicant and by the job's author.
- `follows` is readable by any authenticated user (for follow state), and each user writes only rows where they are `follower_id`.
- `profiles.cv_path` / `profiles.cv_name` are visible to any authenticated user through the normal `profiles` select, because that table is the public directory. Nothing in the UI lets users browse other people's CVs yet.
- `is_conversation_participant()` is `SECURITY DEFINER`. It exists to avoid recursive RLS on `conversation_participants`.
- DMs are created with the `get_or_create_dm(other_user_id)` RPC. Groups reuse the `conversations` table with `is_group = true`, and the creator inserts the participants afterwards.
- Counters (`likes_count`, `comments_count`, `replies_count`) are maintained by triggers. Read them, don't recount.
- Notifications are created only by `SECURITY DEFINER` triggers. Clients have no insert policy on `notifications`.
- Live-event status ("live" / "upcoming") is never stored. It is derived from `scheduled_at` and `duration_minutes` on the client.
- `profiles.directory_visible` hides a user from people search and the specialists map. `profiles.settings` (jsonb) holds that user's preferences. Both are written by the owner through `profiles_update_own`.
- Account deletion (0020): `eraseAccount()` calls `prepare_account_deletion()`, removes the files through the Storage API, then calls `delete_account()`, which deletes the `auth.users` row and cascades. Own account needs a login under 10 minutes old; admins can only process rows in `account_deletion_requests`, which the UI no longer creates. Any new foreign key to `profiles` must say what happens on delete, and must not take other people's content with it.
- Moderation (0019): `reports` are created only through `report_content()` and closed through `resolve_reports()`. `license_verifications` is written only by `submit_license()` / `review_license()`, and the badge (`verified_user_ids()`) drops if the name or licence changes. Never store verification state in `profiles`, because its owner can write every column.
- Blocks are mutual and enforced by `restrictive` policies using `author_id not in (select blocked_user_ids())`. A new table with user content needs the same policy, plus a `report_content()` / `resolve_reports()` branch. Group chats are not affected.
- `admins` has no client writes; add rows in the SQL editor. Suspending an account is done in the Supabase dashboard.
- Storage: public bucket `post-media`. Uploads go under `${auth.uid()}/…`, and public read is deliberate because the UI uses plain `<img>`/`<video>` tags. Post media, chat attachments, profile photos (`avatar-*`) and CVs (`cv-*`) all live here. Replacing or removing a photo or CV deletes the previous file.
- `supplier_id` in `supplier_requests` refers to the static `SUPPLIERS` list in the code, not to a table, so there is no foreign key.

## Known gaps

Don't assume these are safe, and check them before relying on the surrounding code:

- `meeting_participants` lets any user add themselves; meetings are public by design.
- Settings options that are stored but have no effect yet: email digests and live-event notifications (no sender or reminder job).
- Supplier requests (contact, quote, order) and supplier applications are saved, but nothing forwards them to suppliers or reviews them. Approval and status changes happen directly in the database. Approving an application does not publish the supplier, because the catalogue is the static `SUPPLIERS` list.
- Still mocked in the UI: uploading and downloading catalogues on a supplier page, "Transmitir" / "Agendar" in Learn.
- Other users' profile photos are not shown yet. The queries behind posts, messages, the specialists map and the notification list do not select `avatar_url`. Only the signed-in user's own avatar uses the `Avatar` component with a photo.

## Gotchas

- **Migrations are not applied automatically.** A new migration only takes effect after you run it in the Supabase SQL editor. Each of 0013–0016 backs a feature: 0013 certifications, 0014 settings columns and deletion requests, 0015 supplier applications, 0016 follows, supplier requests and CV columns, 0019 moderation and licence verification, 0020 account deletion, 0021 calls. The matching UI writes fail until their migration has run.
- `README.md` is the Portuguese deployment guide. It is the only place that documents the Vercel steps.
- The previous Supabase/Vercel multi-file architecture (`src/components/`, `src/lib/db.js`, `api/_anthropic.js`) exists only in git history, before commit `16dbeae`. Use `git show ab3f2fd:<path>` to read it.
