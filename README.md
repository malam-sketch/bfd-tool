# BFD Tool v4.5

Bulk discount management for FirstClub. Vercel frontend + Supabase backend + a read-only Google Sheet for visibility.

## Architecture

```
┌─────────────────┐        HTTPS/RPC         ┌──────────────────────┐
│  Vercel SPA     │ ───────────────────────▶ │  Supabase (Postgres) │
│  index.html     │  RPCs signed with anon   │  bfd_discounts       │
│  app.js         │  key + domain-gated      │  bfd_deleted         │
│  styles.css     │  emails                  │  bfd_admins          │
└─────────────────┘                          └──────────┬───────────┘
                                                        │ every 5 min
                                               ┌────────▼────────┐
                                               │  Apps Script    │
                                               │  pulls + writes │
                                               └────────┬────────┘
                                                        ▼
                                           ┌──────────────────────┐
                                           │  Master Google Sheet │
                                           │  Discounts / Deleted │
                                           │  / Admins tabs       │
                                           └──────────────────────┘
```

## What's in this folder

| File / folder                                       | Purpose                                                        |
|-----------------------------------------------------|----------------------------------------------------------------|
| `index.html`, `styles.css`, `app.js`                | Dark-blue single-screen SPA (Vercel)                           |
| `config.js`                                         | Supabase URL + anon key                                        |
| `vercel.json`                                       | Static-site deploy config                                      |
| `supabase/migrations/*.sql`                         | Schema + RPCs, one file per release (v4.1 → v4.5)              |
| `apps-script/CHANGES_v4.3_location.md`              | Reference note for the live bound Apps Script (Code.gs)        |
| `deploy.ps1` / `deploy.sh` / `RUN-ME.bat`           | One-shot deploy scripts                                        |
| `BFD_Tool_v4.5_PRD.docx`                            | Current product requirements document                          |
| `BFD_Tool_User_Manual.docx`                         | 2-page end-user guide for uploaders                            |

## Deploy in one command

**Windows (PowerShell):**

```powershell
.\deploy.ps1
```

**macOS / Linux (bash):**

```bash
chmod +x deploy.sh && ./deploy.sh
```

Both scripts:
1. Install `vercel` and `supabase` CLIs if missing.
2. Link the existing Supabase project `zoloimrouvalyobzoeia`.
3. Apply any new migrations from `supabase/migrations/`.
4. Delete any existing `bfd-tool` Vercel project.
5. Redeploy production from this folder.

## Google Sheet sync (already set up)

The master sheet `BFD Tool v4.1 — Master` has the Apps Script bound to it. The 5-minute time-based trigger calls `syncFromSupabase` automatically, so you should not need to touch the script. If you ever need to reinstall it, open the sheet, go to **Extensions → Apps Script**, and the bound `Code.gs` project is there. See `apps-script/CHANGES_v4.3_location.md` for the current patch summary.

## Business rules (as of v4.5)

- Unique sequential BFD IDs (`BFD-000001`, `BFD-000002`, …).
- Mandatory fields: Product ID, SKU, Location, Discount Type, Discount Value, Start Date, End Date.
- Location is one of: `All Location`, `Bangalore`, `Hyderabad`, `Mumbai`, `Delhi NCR`, `Chennai`, `Pune`, `Kolkata`.
- Start date ≤ End date; same day is allowed.
- Start date cannot be more than 60 days in the past (admin override via edit).
- Percentages must be 0 < n ≤ 100 (the `%` suffix is auto-added).
- Flat amounts must be positive numbers.
- No two Normal BFDs can overlap for the same Product ID + SKU + Location.
- No two Event BFDs can overlap for the same Product ID + SKU + Location.
- An Event overlapping a Normal splits the Normal into up to three pieces: before-event Normal, the Event, and after-event Normal. The original Normal is archived and is restored if the Event is deleted.
- Status is derived from dates: `Upcoming` / `Active` / `Expired`.
- Edit rules: Active = end date only, Upcoming = all fields, Expired = read-only. Admins override.
- Delete is a soft delete with reason; rows move to `bfd_deleted` with `original_status`, `deleted_by`, `deleted_on`.

## Login flow

- First visit: user types their `@firstclub.co.in` email. The domain is checked client-side and enforced in every Supabase RPC.
- Email is saved in `localStorage`. Returning visitors skip the email step.
- "Switch user" button clears the saved email.
- No passwords, no third-party OAuth.

## Admin access

- `malam@firstclub.co.in` is the seeded super admin and cannot be removed.
- Admins can add or remove other admins (all must be `@firstclub.co.in`).
- Admins see two extra tabs: Admin Panel (paginated view of all live BFDs) and Settings (admin list).

## Security

- The Supabase anon key in `config.js` is the intended public key. Every RPC still re-verifies the caller's `@firstclub.co.in` email server-side.
- No raw table reads or writes are granted to anon; only EXECUTE on the RPCs.
- `localStorage` is a session convenience, not an auth mechanism. Rotate the anon key if it is shared outside FirstClub.
