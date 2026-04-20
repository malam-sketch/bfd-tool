# BFD Tool v4.5 — Technical Handover

_Prepared April 2026 · For a developer picking this up from Alam (malam@firstclub.co.in)._

This single document contains **everything a developer needs** to understand, run, modify, and redeploy the BFD (Brand-Funded Discount) tool: architecture, every SQL migration in order, the full frontend (HTML + JS + CSS + config), the bound Apps Script that syncs Supabase → Google Sheet, and the deploy scripts.

The authoritative copies also live in the project folder:
- Frontend: `index.html`, `app.js`, `styles.css`, `config.js`, `vercel.json`
- Backend: `supabase/migrations/*.sql` (apply in filename order)
- Apps Script: `apps-script/Code.gs` (source of truth is the bound project in Drive, script id `10nEwNEadeouYRABXLd6-Z95DRMX9RgJXudEO7veGKR-6xH91dU_jTJGI`)
- Deploy: `deploy.ps1` (Windows), `deploy.sh` (macOS/Linux)

Docs for reference: `BFD_Tool_v4.5_PRD.docx` (product spec), `BFD_Tool_User_Manual.docx` (end-user guide), `README.md`.

## 1. Architecture at a glance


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

**Key design choices**

- **No backend server.** The browser talks straight to Supabase PostgREST via `/rest/v1/rpc/<fn>` calls. All writes go through `SECURITY DEFINER` RPCs that re-validate the caller's `@firstclub.co.in` email server-side.
- **No passwords.** First visit asks for an `@firstclub.co.in` email; it is persisted in `localStorage` and re-checked on every RPC. This is explicitly an internal tool.
- **Google Sheet is read-only output.** The sheet is a mirror populated by a bound Apps Script on a 5-minute time-based trigger. Users must never edit the sheet directly.
- **Soft deletes only.** `bfd_delete` moves rows to `bfd_deleted` with `original_status`, `deleted_by`, `deleted_on`, `delete_reason`. Event rows additionally restore archived Normal slices on delete.
- **Location is part of the business key.** Two BFDs for the same product+SKU+dates but different locations are not duplicates; the unique index uses `COALESCE(location, 'All Location')`.

**Project identifiers**

| Item | Value |
|---|---|
| Supabase project ref | `zoloimrouvalyobzoeia` |
| Supabase URL | `https://zoloimrouvalyobzoeia.supabase.co` |
| Vercel project | `bfd-tool` (bfd-tool.vercel.app) |
| Master Sheet | `BFD Tool v4.1 — Master` (id `1tpQwLpffzpBa9ADNCnqTShmyRPv3Q7wkVFTYO0CNUb8`) |
| Apps Script (bound) | `10nEwNEadeouYRABXLd6-Z95DRMX9RgJXudEO7veGKR-6xH91dU_jTJGI` |
| Super admin | `malam@firstclub.co.in` |

## 2. End-to-end request flow (CSV upload example)


1. User drops a CSV on the **CSV Upload** tab. `app.js` parses it with a flexible-header parser, previews any client-side errors (blank SKU, bad percentage, `Start > End`, unknown location).
2. On **Upload**, `app.js` POSTs to `bfd_bulk_create(p_email, p_rows)` — a Postgres RPC with `SECURITY DEFINER`.
3. The RPC first calls `bfd_identify_user(p_email)` which enforces the `@firstclub.co.in` domain.
4. For each row, the RPC validates fields (location ∈ enum, SKU non-empty, percentage bounds, date sanity), checks overlap against same product + SKU + **location**, performs the Event-split if needed, and inserts.
5. Result is `{ created, split, rejected, dropped_normals, errors }`. The UI renders counts and a **Download rejected rows** button that emits a CSV with a `reason` column.
6. Within 5 minutes the Apps Script trigger calls `bfd_export_all()` and rewrites the three sheet tabs (Discounts, BFD Deleted, Admins) — each tab has a fixed, pinned header row, including the `Location` column added in v4.5.

## 3. Supabase backend (full SQL, in apply order)


Apply the migrations **in filename order** with `supabase db push --include-all`. Each is idempotent enough to re-apply in dev; in production they have already been applied.

**Migration summary**

| File | What it does |
|---|---|
| `20260417_bfd_v41_clean.sql` | Full v4.1 schema rebuild: tables, sequence, all RPCs, seed super-admin. |
| `20260417_bfd_v42_fixes.sql` | Six bug fixes + cleanup: 6-digit `bfd_id` padding, edit hardening, bulk event-split, delete restores parents, search ranking + cap, dropped legacy helpers. |
| `20260417_bfd_v43_sku_required.sql` | Makes SKU NOT NULL + `CHECK length > 0`; updates all RPCs + CSV parser contract. |
| `20260418_bfd_v44_location_and_rejected_rows.sql` | Adds `location` column + enum check, backfills `'All Location'`, updates `bfd_bulk_create` / `bfd_edit` / `bfd_export_all`, returns structured `rejected` array. |
| `20260418_bfd_v45_location_uniqueness_and_search.sql` | Adds `location` into the unique business-key index, `idx_bfd_location`, and makes `bfd_search` / `bfd_admin_list` return `location`. |

### 3.1 `supabase/migrations/20260417_bfd_v41_clean.sql`

```sql
-- ============================================================
-- BFD Tool v4.1 — Clean consolidated schema
-- FirstClub · April 2026
--
-- Executes as a full reset:
--   1. Drops any previous BFD objects
--   2. Creates clean tables, sequence, helper functions
--   3. Creates all RPCs needed by the Vercel frontend + Apps Script sync
--   4. Seeds super admin
--
-- Business rules implemented:
--   * Unique BFD ID per record (BFD-0001, BFD-0002, …)
--   * Start date ≤ End date (same-day allowed)
--   * Start date cannot be > 60 days in the past
--   * Percentage values must include %, 0–100
--   * Flat values must be positive number without %
--   * Duplicate/overlapping Normal BFDs for same product+SKU rejected
--   * Event BFD overlapping Normal BFD is split into up to 3 pieces:
--       - before-event Normal (if Normal starts before Event)
--       - the Event itself
--       - after-event Normal (if Normal ends after Event)
--     Original Normal is archived with reason "split_by_event".
--   * Overlapping Event BFDs for same product+SKU rejected.
--   * Edits honor status: Active = end date only; Upcoming = all fields;
--     Expired = read-only (admins can force).
--   * Soft-delete: deleted rows move to bfd_deleted with audit trail.
-- ============================================================

-- ─── 0. Reset any prior objects ─────────────────────────────
DROP TABLE IF EXISTS public.bfd_deleted CASCADE;
DROP TABLE IF EXISTS public.bfd_admins CASCADE;
DROP TABLE IF EXISTS public.bfd_discounts CASCADE;
DROP SEQUENCE IF EXISTS public.bfd_id_seq CASCADE;

DROP FUNCTION IF EXISTS public.bfd_identify_user(text) CASCADE;
DROP FUNCTION IF EXISTS public.bfd_bulk_create(text, jsonb) CASCADE;
DROP FUNCTION IF EXISTS public.bfd_search(text, text) CASCADE;
DROP FUNCTION IF EXISTS public.bfd_edit(text, text, text, text, text, text, date, date, text) CASCADE;
DROP FUNCTION IF EXISTS public.bfd_delete(text, text, text) CASCADE;
DROP FUNCTION IF EXISTS public.bfd_admin_list(text, int, int) CASCADE;
DROP FUNCTION IF EXISTS public.bfd_admin_users_list(text) CASCADE;
DROP FUNCTION IF EXISTS public.bfd_admin_add(text, text) CASCADE;
DROP FUNCTION IF EXISTS public.bfd_admin_remove(text, text) CASCADE;
DROP FUNCTION IF EXISTS public.bfd_export_all() CASCADE;
DROP FUNCTION IF EXISTS public.bfd_import_legacy(text, jsonb) CASCADE;
DROP FUNCTION IF EXISTS public._bfd_status(date, date) CASCADE;
DROP FUNCTION IF EXISTS public._bfd_next_id() CASCADE;
DROP FUNCTION IF EXISTS public._bfd_is_admin(text) CASCADE;
DROP FUNCTION IF EXISTS public._bfd_validate_row(jsonb) CASCADE;
DROP FUNCTION IF EXISTS public._bfd_normalize_value(text, text) CASCADE;
DROP FUNCTION IF EXISTS public._bfd_archive_row(uuid, text, text, text) CASCADE;

-- ─── 1. Tables ──────────────────────────────────────────────
CREATE TABLE public.bfd_discounts (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  bfd_id           text UNIQUE NOT NULL,
  timestamp        timestamptz NOT NULL DEFAULT now(),
  uploaded_by      text NOT NULL,
  product_id       text NOT NULL,
  sku              text DEFAULT '',
  discount_type    text NOT NULL CHECK (discount_type IN ('Percentage', 'Flat Amount')),
  discount_value   text NOT NULL,
  start_date       date NOT NULL,
  end_date         date NOT NULL,
  bfd_type         text NOT NULL CHECK (bfd_type IN ('Normal', 'Event')) DEFAULT 'Normal',
  parent_bfd_id    text DEFAULT '',
  modified_by      text DEFAULT '',
  modified_on      timestamptz,
  CONSTRAINT bfd_date_order CHECK (end_date >= start_date)
);
CREATE INDEX idx_bfd_product ON public.bfd_discounts(product_id);
CREATE INDEX idx_bfd_sku ON public.bfd_discounts(sku);
CREATE INDEX idx_bfd_type ON public.bfd_discounts(bfd_type);
CREATE INDEX idx_bfd_dates ON public.bfd_discounts(start_date, end_date);

CREATE TABLE public.bfd_deleted (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  bfd_id           text NOT NULL,
  timestamp        timestamptz,
  uploaded_by      text,
  product_id       text,
  sku              text,
  discount_type    text,
  discount_value   text,
  start_date       date,
  end_date         date,
  bfd_type         text,
  parent_bfd_id    text,
  original_status  text,
  deleted_by       text NOT NULL,
  deleted_on       timestamptz NOT NULL DEFAULT now(),
  delete_reason    text NOT NULL
);
CREATE INDEX idx_bfd_deleted_product ON public.bfd_deleted(product_id);

CREATE TABLE public.bfd_admins (
  email     text PRIMARY KEY,
  added_by  text,
  added_on  timestamptz NOT NULL DEFAULT now()
);

CREATE SEQUENCE public.bfd_id_seq START WITH 1;

-- ─── 2. Seed super admin ────────────────────────────────────
INSERT INTO public.bfd_admins(email, added_by)
VALUES ('malam@firstclub.co.in', 'System')
ON CONFLICT (email) DO NOTHING;

-- ─── 3. RLS ─────────────────────────────────────────────────
-- Data flows through SECURITY DEFINER RPCs that trust p_email after
-- domain check. Direct table access stays locked down.
ALTER TABLE public.bfd_discounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bfd_deleted   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bfd_admins    ENABLE ROW LEVEL SECURITY;

-- Read-only peek for admins via RPC only; no public policies.

-- ─── 4. Helpers ─────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public._bfd_next_id()
RETURNS text LANGUAGE sql AS $$
  SELECT 'BFD-' || lpad(nextval('public.bfd_id_seq')::text, 4, '0');
$$;

CREATE OR REPLACE FUNCTION public._bfd_status(sd date, ed date)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE
    WHEN current_date BETWEEN sd AND ed THEN 'Active'
    WHEN current_date < sd THEN 'Upcoming'
    ELSE 'Expired'
  END;
$$;

CREATE OR REPLACE FUNCTION public._bfd_is_admin(p_email text)
RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT EXISTS(SELECT 1 FROM public.bfd_admins WHERE email = lower(p_email));
$$;

CREATE OR REPLACE FUNCTION public._bfd_normalize_value(p_type text, p_val text)
RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE v text := trim(coalesce(p_val, '')); n numeric;
BEGIN
  IF v = '' THEN RAISE EXCEPTION 'discount_value required'; END IF;
  IF p_type = 'Percentage' THEN
    IF position('%' in v) = 0 THEN v := v || '%'; END IF;
    BEGIN n := replace(v, '%', '')::numeric; EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'percentage must be numeric'; END;
    IF n <= 0 OR n > 100 THEN RAISE EXCEPTION 'percentage must be 0–100'; END IF;
    RETURN n::text || '%';
  ELSE
    v := replace(v, '%', '');
    BEGIN n := v::numeric; EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'flat amount must be numeric'; END;
    IF n <= 0 THEN RAISE EXCEPTION 'flat amount must be positive'; END IF;
    RETURN n::text;
  END IF;
END; $$;

-- Validate one incoming row and return a normalized record.
CREATE OR REPLACE FUNCTION public._bfd_validate_row(p_row jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  product_id     text := nullif(btrim(p_row->>'product_id'), '');
  sku            text := coalesce(btrim(p_row->>'sku'), '');
  discount_type  text := btrim(p_row->>'discount_type');
  discount_value text := p_row->>'discount_value';
  start_date     date;
  end_date       date;
  bfd_type       text := coalesce(nullif(btrim(p_row->>'bfd_type'), ''), 'Normal');
  sd_raw         text := btrim(p_row->>'start_date');
  ed_raw         text := btrim(p_row->>'end_date');
BEGIN
  IF product_id IS NULL THEN RAISE EXCEPTION 'product_id required'; END IF;
  IF discount_type NOT IN ('Percentage', 'Flat Amount') THEN
    IF lower(discount_type) IN ('percentage','percent','%') THEN discount_type := 'Percentage';
    ELSIF lower(discount_type) IN ('flat','flat amount','amount') THEN discount_type := 'Flat Amount';
    ELSE RAISE EXCEPTION 'discount_type must be Percentage or Flat Amount'; END IF;
  END IF;
  IF bfd_type NOT IN ('Normal','Event') THEN RAISE EXCEPTION 'bfd_type must be Normal or Event'; END IF;

  -- Accept ISO (yyyy-mm-dd) or DD-MM-YYYY
  BEGIN start_date := sd_raw::date; EXCEPTION WHEN OTHERS THEN
    BEGIN start_date := to_date(sd_raw, 'DD-MM-YYYY'); EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'invalid start_date: %', sd_raw; END;
  END;
  BEGIN end_date := ed_raw::date; EXCEPTION WHEN OTHERS THEN
    BEGIN end_date := to_date(ed_raw, 'DD-MM-YYYY'); EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'invalid end_date: %', ed_raw; END;
  END;

  IF end_date < start_date THEN
    RAISE EXCEPTION 'end_date cannot be before start_date';
  END IF;
  IF start_date < current_date - 60 THEN
    RAISE EXCEPTION 'start_date cannot be more than 60 days in the past';
  END IF;

  RETURN jsonb_build_object(
    'product_id', product_id,
    'sku', sku,
    'discount_type', discount_type,
    'discount_value', public._bfd_normalize_value(discount_type, discount_value),
    'start_date', start_date,
    'end_date', end_date,
    'bfd_type', bfd_type
  );
END; $$;

-- Archive a live row into bfd_deleted and remove it.
CREATE OR REPLACE FUNCTION public._bfd_archive_row(p_id uuid, p_actor text, p_reason text, p_original_status text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO public.bfd_deleted(
    bfd_id, timestamp, uploaded_by, product_id, sku, discount_type, discount_value,
    start_date, end_date, bfd_type, parent_bfd_id, original_status, deleted_by, delete_reason
  )
  SELECT bfd_id, timestamp, uploaded_by, product_id, sku, discount_type, discount_value,
         start_date, end_date, bfd_type, parent_bfd_id,
         coalesce(p_original_status, public._bfd_status(start_date, end_date)),
         p_actor, p_reason
  FROM public.bfd_discounts WHERE id = p_id;
  DELETE FROM public.bfd_discounts WHERE id = p_id;
END; $$;

-- ─── 5. Identify user RPC (anon-callable) ───────────────────
CREATE OR REPLACE FUNCTION public.bfd_identify_user(p_email text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE e text := lower(btrim(p_email));
BEGIN
  IF e = '' OR split_part(e, '@', 2) <> 'firstclub.co.in' THEN
    RAISE EXCEPTION 'Only @firstclub.co.in emails are allowed';
  END IF;
  RETURN jsonb_build_object(
    'email', e,
    'is_admin', public._bfd_is_admin(e),
    'is_super', e = 'malam@firstclub.co.in'
  );
END; $$;

-- ─── 6. Insert / Bulk create with event-split logic ─────────
CREATE OR REPLACE FUNCTION public.bfd_bulk_create(p_email text, p_rows jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  actor text := lower(btrim(p_email));
  created int := 0;
  split_ct int := 0;
  rejected int := 0;
  errs text[] := ARRAY[]::text[];
  p_row jsonb;
  norm jsonb;
  new_id text;
  new_rec public.bfd_discounts%ROWTYPE;
  overlap record;
  row_num int := 0;
BEGIN
  PERFORM public.bfd_identify_user(actor); -- domain guard
  IF jsonb_typeof(p_rows) <> 'array' THEN
    RAISE EXCEPTION 'rows must be a JSON array';
  END IF;

  FOR p_row IN SELECT * FROM jsonb_array_elements(p_rows) LOOP
    row_num := row_num + 1;
    BEGIN
      norm := public._bfd_validate_row(p_row);

      -- Duplicate / overlap protection for NORMAL entries
      IF norm->>'bfd_type' = 'Normal' THEN
        IF EXISTS(
          SELECT 1 FROM public.bfd_discounts d
          WHERE d.product_id = norm->>'product_id'
            AND coalesce(d.sku,'') = coalesce(norm->>'sku','')
            AND d.bfd_type = 'Normal'
            AND daterange(d.start_date, d.end_date, '[]') &&
                daterange((norm->>'start_date')::date, (norm->>'end_date')::date, '[]')
        ) THEN
          RAISE EXCEPTION 'overlapping Normal BFD exists for product % sku %', norm->>'product_id', coalesce(norm->>'sku','');
        END IF;
      END IF;

      -- Overlap protection for EVENT entries (same product+sku, other Events)
      IF norm->>'bfd_type' = 'Event' THEN
        IF EXISTS(
          SELECT 1 FROM public.bfd_discounts d
          WHERE d.product_id = norm->>'product_id'
            AND coalesce(d.sku,'') = coalesce(norm->>'sku','')
            AND d.bfd_type = 'Event'
            AND daterange(d.start_date, d.end_date, '[]') &&
                daterange((norm->>'start_date')::date, (norm->>'end_date')::date, '[]')
        ) THEN
          RAISE EXCEPTION 'overlapping Event BFD exists for product % sku %', norm->>'product_id', coalesce(norm->>'sku','');
        END IF;
      END IF;

      -- Insert the new record (capture the assigned ID)
      new_id := public._bfd_next_id();
      INSERT INTO public.bfd_discounts(
        bfd_id, uploaded_by, product_id, sku, discount_type, discount_value,
        start_date, end_date, bfd_type, parent_bfd_id
      ) VALUES (
        new_id, actor, norm->>'product_id', coalesce(norm->>'sku',''),
        norm->>'discount_type', norm->>'discount_value',
        (norm->>'start_date')::date, (norm->>'end_date')::date,
        norm->>'bfd_type', ''
      ) RETURNING * INTO new_rec;
      created := created + 1;

      -- If this is an Event, handle overlapping Normal BFDs (split into up to 3 pieces)
      IF new_rec.bfd_type = 'Event' THEN
        FOR overlap IN
          SELECT * FROM public.bfd_discounts d
          WHERE d.product_id = new_rec.product_id
            AND coalesce(d.sku,'') = coalesce(new_rec.sku,'')
            AND d.bfd_type = 'Normal'
            AND daterange(d.start_date, d.end_date, '[]') &&
                daterange(new_rec.start_date, new_rec.end_date, '[]')
        LOOP
          -- Before-event slice
          IF overlap.start_date < new_rec.start_date THEN
            INSERT INTO public.bfd_discounts(
              bfd_id, uploaded_by, product_id, sku, discount_type, discount_value,
              start_date, end_date, bfd_type, parent_bfd_id
            ) VALUES (
              public._bfd_next_id(), overlap.uploaded_by, overlap.product_id, overlap.sku,
              overlap.discount_type, overlap.discount_value,
              overlap.start_date, new_rec.start_date - 1,
              'Normal', overlap.bfd_id
            );
            split_ct := split_ct + 1;
          END IF;

          -- After-event slice
          IF overlap.end_date > new_rec.end_date THEN
            INSERT INTO public.bfd_discounts(
              bfd_id, uploaded_by, product_id, sku, discount_type, discount_value,
              start_date, end_date, bfd_type, parent_bfd_id
            ) VALUES (
              public._bfd_next_id(), overlap.uploaded_by, overlap.product_id, overlap.sku,
              overlap.discount_type, overlap.discount_value,
              new_rec.end_date + 1, overlap.end_date,
              'Normal', overlap.bfd_id
            );
            split_ct := split_ct + 1;
          END IF;

          -- Archive original Normal row
          PERFORM public._bfd_archive_row(
            overlap.id, actor, 'split_by_event:' || new_rec.bfd_id,
            public._bfd_status(overlap.start_date, overlap.end_date)
          );
        END LOOP;
      END IF;
    EXCEPTION WHEN OTHERS THEN
      rejected := rejected + 1;
      errs := array_append(errs, format('row %s: %s', row_num, SQLERRM));
    END;
  END LOOP;

  RETURN jsonb_build_object(
    'created', created,
    'split', split_ct,
    'rejected', rejected,
    'errors', to_jsonb(errs)
  );
END; $$;

-- ─── 7. Search ──────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.bfd_search(p_email text, p_query text)
RETURNS SETOF jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE q text := upper(btrim(p_query));
BEGIN
  PERFORM public.bfd_identify_user(p_email);
  RETURN QUERY
  SELECT jsonb_build_object(
    'bfd_id', d.bfd_id,
    'product_id', d.product_id,
    'sku', d.sku,
    'discount_type', d.discount_type,
    'discount_value', d.discount_value,
    'start_date', d.start_date,
    'end_date', d.end_date,
    'bfd_type', d.bfd_type,
    'parent_bfd_id', d.parent_bfd_id,
    'uploaded_by', d.uploaded_by,
    'status', public._bfd_status(d.start_date, d.end_date)
  )
  FROM public.bfd_discounts d
  WHERE upper(d.bfd_id) = q
     OR upper(d.product_id) = q
     OR upper(d.product_id) LIKE '%' || q || '%'
  ORDER BY d.timestamp DESC
  LIMIT 200;
END; $$;

-- ─── 8. Edit ────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.bfd_edit(
  p_email text, p_bfd_id text,
  p_product_id text, p_sku text,
  p_discount_type text, p_discount_value text,
  p_start_date date, p_end_date date, p_bfd_type text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  actor text := lower(btrim(p_email));
  rec public.bfd_discounts%ROWTYPE;
  st text;
  is_admin boolean;
BEGIN
  PERFORM public.bfd_identify_user(actor);
  is_admin := public._bfd_is_admin(actor);
  SELECT * INTO rec FROM public.bfd_discounts WHERE bfd_id = p_bfd_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'BFD % not found', p_bfd_id; END IF;

  st := public._bfd_status(rec.start_date, rec.end_date);
  IF st = 'Expired' AND NOT is_admin THEN
    RAISE EXCEPTION 'Expired BFDs cannot be edited';
  END IF;

  IF p_end_date < p_start_date THEN
    RAISE EXCEPTION 'end_date cannot be before start_date';
  END IF;

  IF st = 'Active' AND NOT is_admin THEN
    -- Only end date change allowed; ignore other fields
    IF p_end_date < rec.start_date THEN
      RAISE EXCEPTION 'end_date cannot be before start_date';
    END IF;
    UPDATE public.bfd_discounts
      SET end_date = p_end_date, modified_by = actor, modified_on = now()
      WHERE id = rec.id;
  ELSE
    -- Upcoming or admin: full edit with revalidation
    UPDATE public.bfd_discounts
      SET product_id = p_product_id,
          sku = coalesce(p_sku,''),
          discount_type = p_discount_type,
          discount_value = public._bfd_normalize_value(p_discount_type, p_discount_value),
          start_date = p_start_date,
          end_date = p_end_date,
          bfd_type = p_bfd_type,
          modified_by = actor,
          modified_on = now()
      WHERE id = rec.id;
  END IF;

  RETURN jsonb_build_object('ok', true, 'bfd_id', p_bfd_id);
END; $$;

-- ─── 9. Soft delete ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.bfd_delete(p_email text, p_bfd_id text, p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  actor text := lower(btrim(p_email));
  rec public.bfd_discounts%ROWTYPE;
  st text;
  is_admin boolean;
BEGIN
  PERFORM public.bfd_identify_user(actor);
  is_admin := public._bfd_is_admin(actor);
  IF p_reason IS NULL OR btrim(p_reason) = '' THEN
    RAISE EXCEPTION 'delete_reason required';
  END IF;
  SELECT * INTO rec FROM public.bfd_discounts WHERE bfd_id = p_bfd_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'BFD % not found', p_bfd_id; END IF;
  st := public._bfd_status(rec.start_date, rec.end_date);
  IF st = 'Expired' AND NOT is_admin THEN
    RAISE EXCEPTION 'Expired BFDs cannot be deleted';
  END IF;
  PERFORM public._bfd_archive_row(rec.id, actor, p_reason, st);
  RETURN jsonb_build_object('ok', true, 'bfd_id', p_bfd_id);
END; $$;

-- ─── 10. Admin list (paginated) ─────────────────────────────
CREATE OR REPLACE FUNCTION public.bfd_admin_list(p_email text, p_page int, p_page_size int)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  actor text := lower(btrim(p_email));
  total int;
  ofs int;
BEGIN
  PERFORM public.bfd_identify_user(actor);
  IF NOT public._bfd_is_admin(actor) THEN RAISE EXCEPTION 'admin access required'; END IF;
  ofs := greatest(0, (coalesce(p_page,1)-1) * coalesce(p_page_size,50));
  SELECT count(*) INTO total FROM public.bfd_discounts;
  RETURN jsonb_build_object(
    'total', total,
    'page', coalesce(p_page,1),
    'page_size', coalesce(p_page_size,50),
    'rows', (
      SELECT coalesce(jsonb_agg(x ORDER BY x->>'timestamp' DESC), '[]'::jsonb)
      FROM (
        SELECT jsonb_build_object(
          'bfd_id', d.bfd_id,
          'product_id', d.product_id,
          'sku', d.sku,
          'discount_type', d.discount_type,
          'discount_value', d.discount_value,
          'start_date', d.start_date,
          'end_date', d.end_date,
          'bfd_type', d.bfd_type,
          'parent_bfd_id', d.parent_bfd_id,
          'uploaded_by', d.uploaded_by,
          'timestamp', d.timestamp,
          'status', public._bfd_status(d.start_date, d.end_date)
        ) AS x
        FROM public.bfd_discounts d
        ORDER BY d.timestamp DESC
        LIMIT coalesce(p_page_size,50) OFFSET ofs
      ) t
    )
  );
END; $$;

-- ─── 11. Admin user management ──────────────────────────────
CREATE OR REPLACE FUNCTION public.bfd_admin_users_list(p_email text)
RETURNS SETOF jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  PERFORM public.bfd_identify_user(p_email);
  IF NOT public._bfd_is_admin(p_email) THEN RAISE EXCEPTION 'admin access required'; END IF;
  RETURN QUERY
  SELECT jsonb_build_object('email', email, 'added_by', added_by, 'added_on', added_on)
  FROM public.bfd_admins ORDER BY added_on;
END; $$;

CREATE OR REPLACE FUNCTION public.bfd_admin_add(p_email text, p_new_admin text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE actor text := lower(btrim(p_email)); target text := lower(btrim(p_new_admin));
BEGIN
  PERFORM public.bfd_identify_user(actor);
  IF NOT public._bfd_is_admin(actor) THEN RAISE EXCEPTION 'admin access required'; END IF;
  IF split_part(target, '@', 2) <> 'firstclub.co.in' THEN
    RAISE EXCEPTION 'only @firstclub.co.in emails can be admins';
  END IF;
  INSERT INTO public.bfd_admins(email, added_by) VALUES (target, actor)
    ON CONFLICT (email) DO NOTHING;
  RETURN jsonb_build_object('ok', true, 'email', target);
END; $$;

CREATE OR REPLACE FUNCTION public.bfd_admin_remove(p_email text, p_target text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE actor text := lower(btrim(p_email)); target text := lower(btrim(p_target));
BEGIN
  PERFORM public.bfd_identify_user(actor);
  IF NOT public._bfd_is_admin(actor) THEN RAISE EXCEPTION 'admin access required'; END IF;
  IF target = 'malam@firstclub.co.in' THEN
    RAISE EXCEPTION 'super admin cannot be removed';
  END IF;
  DELETE FROM public.bfd_admins WHERE email = target;
  RETURN jsonb_build_object('ok', true, 'email', target);
END; $$;

-- ─── 12. Full export for the Apps Script sync ───────────────
CREATE OR REPLACE FUNCTION public.bfd_export_all()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  RETURN jsonb_build_object(
    'generated_at', now(),
    'discounts', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
        'bfd_id', bfd_id, 'timestamp', timestamp, 'uploaded_by', uploaded_by,
        'product_id', product_id, 'sku', sku,
        'discount_type', discount_type, 'discount_value', discount_value,
        'start_date', start_date, 'end_date', end_date,
        'bfd_type', bfd_type, 'parent_bfd_id', parent_bfd_id,
        'status', public._bfd_status(start_date, end_date),
        'modified_by', modified_by, 'modified_on', modified_on
      ) ORDER BY bfd_id), '[]'::jsonb)
      FROM public.bfd_discounts
    ),
    'deleted', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
        'bfd_id', bfd_id, 'timestamp', timestamp, 'uploaded_by', uploaded_by,
        'product_id', product_id, 'sku', sku,
        'discount_type', discount_type, 'discount_value', discount_value,
        'start_date', start_date, 'end_date', end_date,
        'bfd_type', bfd_type, 'parent_bfd_id', parent_bfd_id,
        'original_status', original_status, 'deleted_by', deleted_by,
        'deleted_on', deleted_on, 'delete_reason', delete_reason
      ) ORDER BY deleted_on DESC), '[]'::jsonb)
      FROM public.bfd_deleted
    ),
    'admins', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
        'email', email, 'added_by', added_by, 'added_on', added_on
      ) ORDER BY added_on), '[]'::jsonb)
      FROM public.bfd_admins
    )
  );
END; $$;

-- ─── 13. Legacy import (Apps Script one-shot) ───────────────
-- Accepts rows with renumbered=true → assigns fresh BFD IDs.
-- Validates but does not apply event-split logic (pass-through historical data).
CREATE OR REPLACE FUNCTION public.bfd_import_legacy(p_email text, p_rows jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  actor text := lower(btrim(p_email));
  p_row jsonb; norm jsonb;
  inserted int := 0; skipped int := 0;
  errs text[] := ARRAY[]::text[];
  sd date; ed date;
BEGIN
  PERFORM public.bfd_identify_user(actor);
  IF NOT public._bfd_is_admin(actor) THEN RAISE EXCEPTION 'admin access required'; END IF;

  FOR p_row IN SELECT * FROM jsonb_array_elements(p_rows) LOOP
    BEGIN
      -- Legacy rows may have inconsistent values; best-effort coerce
      BEGIN sd := (p_row->>'start_date')::date; EXCEPTION WHEN OTHERS THEN
        BEGIN sd := to_date(p_row->>'start_date', 'DD-MM-YYYY'); EXCEPTION WHEN OTHERS THEN
          RAISE EXCEPTION 'bad start_date: %', p_row->>'start_date'; END;
      END;
      BEGIN ed := (p_row->>'end_date')::date; EXCEPTION WHEN OTHERS THEN
        BEGIN ed := to_date(p_row->>'end_date', 'DD-MM-YYYY'); EXCEPTION WHEN OTHERS THEN
          RAISE EXCEPTION 'bad end_date: %', p_row->>'end_date'; END;
      END;

      IF ed < sd THEN RAISE EXCEPTION 'end before start'; END IF;

      INSERT INTO public.bfd_discounts(
        bfd_id, timestamp, uploaded_by, product_id, sku, discount_type, discount_value,
        start_date, end_date, bfd_type, parent_bfd_id
      ) VALUES (
        public._bfd_next_id(),
        coalesce((p_row->>'timestamp')::timestamptz, now()),
        coalesce(nullif(p_row->>'uploaded_by',''), 'legacy-import'),
        coalesce(nullif(p_row->>'product_id',''), '(unknown)'),
        coalesce(p_row->>'sku',''),
        CASE lower(coalesce(p_row->>'discount_type',''))
          WHEN 'percentage' THEN 'Percentage'
          WHEN 'percent' THEN 'Percentage'
          WHEN '%' THEN 'Percentage'
          WHEN 'flat amount' THEN 'Flat Amount'
          WHEN 'flat' THEN 'Flat Amount'
          WHEN 'amount' THEN 'Flat Amount'
          ELSE 'Percentage'
        END,
        coalesce(p_row->>'discount_value', '0'),
        sd, ed,
        CASE lower(coalesce(p_row->>'bfd_type','Normal')) WHEN 'event' THEN 'Event' ELSE 'Normal' END,
        coalesce(p_row->>'parent_bfd_id','')
      );
      inserted := inserted + 1;
    EXCEPTION WHEN OTHERS THEN
      skipped := skipped + 1;
      errs := array_append(errs, SQLERRM);
    END;
  END LOOP;

  RETURN jsonb_build_object('inserted', inserted, 'skipped', skipped, 'errors', to_jsonb(errs));
END; $$;

-- ─── 14. Grants ─────────────────────────────────────────────
-- The frontend uses the anon key, so RPCs must be callable by anon.
GRANT USAGE ON SCHEMA public TO anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.bfd_identify_user(text),
  public.bfd_bulk_create(text, jsonb),
  public.bfd_search(text, text),
  public.bfd_edit(text, text, text, text, text, text, date, date, text),
  public.bfd_delete(text, text, text),
  public.bfd_admin_list(text, int, int),
  public.bfd_admin_users_list(text),
  public.bfd_admin_add(text, text),
  public.bfd_admin_remove(text, text),
  public.bfd_export_all(),
  public.bfd_import_legacy(text, jsonb)
TO anon, authenticated;
```


### 3.2 `supabase/migrations/20260417_bfd_v42_fixes.sql`

```sql
-- ============================================================
-- BFD Tool v4.2 — Fix migration (stress-test findings)
-- April 2026
--
-- Fixes applied:
--   * bfd_edit: re-validates 60-day past rule + overlap, parity with create
--   * bfd_delete: ONLY allows Upcoming; Event-delete restores archived parent Normal(s)
--   * bfd_bulk_create: returns dropped_normals[] so UI can warn
--   * bfd_search: fuzzy BFD ID match (accept "27110" for BFD-027110), returns total,
--     ranked ordering so exact BFD-ID/product_id always surface above substring matches
--   * _bfd_next_id: standardize to 6-digit padding (matches current data)
--   * Drop dead artifacts: bfd_import_legacy RPC, duplicate bfd_status RPC
--
-- NOT recreating tables/sequences — data is preserved.
-- ============================================================

-- ─── 1. Drop dead RPCs ──────────────────────────────────────
DROP FUNCTION IF EXISTS public.bfd_import_legacy(text, jsonb);
DROP FUNCTION IF EXISTS public.bfd_status(date, date);           -- duplicate of _bfd_status
DROP FUNCTION IF EXISTS public.bfd_export_discounts();           -- superseded by bfd_export_all

-- ─── 2. Standardize BFD ID width to 6 digits ───────────────
CREATE OR REPLACE FUNCTION public._bfd_next_id()
RETURNS text LANGUAGE sql AS $$
  SELECT 'BFD-' || lpad(nextval('public.bfd_id_seq')::text, 6, '0');
$$;

-- ─── 3. Rewrite bfd_bulk_create to return dropped_normals ──
DROP FUNCTION IF EXISTS public.bfd_bulk_create(text, jsonb);
CREATE OR REPLACE FUNCTION public.bfd_bulk_create(p_email text, p_rows jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  actor text := lower(btrim(p_email));
  created int := 0;
  split_ct int := 0;
  rejected int := 0;
  dropped text[] := ARRAY[]::text[];    -- NEW: parent BFD IDs archived whole by Event
  errs text[] := ARRAY[]::text[];
  p_row jsonb;
  norm jsonb;
  new_id text;
  new_rec public.bfd_discounts%ROWTYPE;
  overlap record;
  row_num int := 0;
  had_before bool;
  had_after bool;
BEGIN
  PERFORM public.bfd_identify_user(actor);
  IF jsonb_typeof(p_rows) <> 'array' THEN
    RAISE EXCEPTION 'rows must be a JSON array';
  END IF;

  FOR p_row IN SELECT * FROM jsonb_array_elements(p_rows) LOOP
    row_num := row_num + 1;
    BEGIN
      norm := public._bfd_validate_row(p_row);

      -- Overlap: Normal-Normal same product+sku
      IF norm->>'bfd_type' = 'Normal' THEN
        IF EXISTS(
          SELECT 1 FROM public.bfd_discounts d
          WHERE d.product_id = norm->>'product_id'
            AND coalesce(d.sku,'') = coalesce(norm->>'sku','')
            AND d.bfd_type = 'Normal'
            AND daterange(d.start_date, d.end_date, '[]') &&
                daterange((norm->>'start_date')::date, (norm->>'end_date')::date, '[]')
        ) THEN
          RAISE EXCEPTION 'overlapping Normal BFD exists for product % sku %', norm->>'product_id', coalesce(norm->>'sku','');
        END IF;
      END IF;

      -- Overlap: Event-Event same product+sku
      IF norm->>'bfd_type' = 'Event' THEN
        IF EXISTS(
          SELECT 1 FROM public.bfd_discounts d
          WHERE d.product_id = norm->>'product_id'
            AND coalesce(d.sku,'') = coalesce(norm->>'sku','')
            AND d.bfd_type = 'Event'
            AND daterange(d.start_date, d.end_date, '[]') &&
                daterange((norm->>'start_date')::date, (norm->>'end_date')::date, '[]')
        ) THEN
          RAISE EXCEPTION 'overlapping Event BFD exists for product % sku %', norm->>'product_id', coalesce(norm->>'sku','');
        END IF;
      END IF;

      -- Insert
      new_id := public._bfd_next_id();
      INSERT INTO public.bfd_discounts(
        bfd_id, uploaded_by, product_id, sku, discount_type, discount_value,
        start_date, end_date, bfd_type, parent_bfd_id
      ) VALUES (
        new_id, actor, norm->>'product_id', coalesce(norm->>'sku',''),
        norm->>'discount_type', norm->>'discount_value',
        (norm->>'start_date')::date, (norm->>'end_date')::date,
        norm->>'bfd_type', ''
      ) RETURNING * INTO new_rec;
      created := created + 1;

      -- Event split
      IF new_rec.bfd_type = 'Event' THEN
        FOR overlap IN
          SELECT * FROM public.bfd_discounts d
          WHERE d.product_id = new_rec.product_id
            AND coalesce(d.sku,'') = coalesce(new_rec.sku,'')
            AND d.bfd_type = 'Normal'
            AND daterange(d.start_date, d.end_date, '[]') &&
                daterange(new_rec.start_date, new_rec.end_date, '[]')
        LOOP
          had_before := overlap.start_date < new_rec.start_date;
          had_after  := overlap.end_date > new_rec.end_date;

          -- Before slice
          IF had_before THEN
            INSERT INTO public.bfd_discounts(
              bfd_id, uploaded_by, product_id, sku, discount_type, discount_value,
              start_date, end_date, bfd_type, parent_bfd_id
            ) VALUES (
              public._bfd_next_id(), overlap.uploaded_by, overlap.product_id, overlap.sku,
              overlap.discount_type, overlap.discount_value,
              overlap.start_date, new_rec.start_date - 1,
              'Normal', overlap.bfd_id
            );
            split_ct := split_ct + 1;
          END IF;

          -- After slice
          IF had_after THEN
            INSERT INTO public.bfd_discounts(
              bfd_id, uploaded_by, product_id, sku, discount_type, discount_value,
              start_date, end_date, bfd_type, parent_bfd_id
            ) VALUES (
              public._bfd_next_id(), overlap.uploaded_by, overlap.product_id, overlap.sku,
              overlap.discount_type, overlap.discount_value,
              new_rec.end_date + 1, overlap.end_date,
              'Normal', overlap.bfd_id
            );
            split_ct := split_ct + 1;
          END IF;

          -- If Event covers Normal entirely (no before, no after), surface it
          IF NOT had_before AND NOT had_after THEN
            dropped := array_append(dropped, overlap.bfd_id);
          END IF;

          -- Archive original Normal
          PERFORM public._bfd_archive_row(
            overlap.id, actor, 'split_by_event:' || new_rec.bfd_id,
            public._bfd_status(overlap.start_date, overlap.end_date)
          );
        END LOOP;
      END IF;
    EXCEPTION WHEN OTHERS THEN
      rejected := rejected + 1;
      errs := array_append(errs, format('row %s: %s', row_num, SQLERRM));
    END;
  END LOOP;

  RETURN jsonb_build_object(
    'created', created,
    'split', split_ct,
    'rejected', rejected,
    'dropped_normals', to_jsonb(dropped),
    'errors', to_jsonb(errs)
  );
END; $$;

-- ─── 4. Rewrite bfd_edit with full validation ──────────────
DROP FUNCTION IF EXISTS public.bfd_edit(text, text, text, text, text, text, date, date, text);
CREATE OR REPLACE FUNCTION public.bfd_edit(
  p_email text, p_bfd_id text,
  p_product_id text, p_sku text,
  p_discount_type text, p_discount_value text,
  p_start_date date, p_end_date date, p_bfd_type text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  actor text := lower(btrim(p_email));
  rec public.bfd_discounts%ROWTYPE;
  st text;
  is_admin boolean;
  new_product_id text;
  new_sku text;
  new_type text;
  new_value text;
BEGIN
  PERFORM public.bfd_identify_user(actor);
  is_admin := public._bfd_is_admin(actor);
  SELECT * INTO rec FROM public.bfd_discounts WHERE bfd_id = p_bfd_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'BFD % not found', p_bfd_id; END IF;

  st := public._bfd_status(rec.start_date, rec.end_date);
  IF st = 'Expired' AND NOT is_admin THEN
    RAISE EXCEPTION 'Expired BFDs cannot be edited';
  END IF;

  IF p_end_date < p_start_date THEN
    RAISE EXCEPTION 'end_date cannot be before start_date';
  END IF;

  IF st = 'Active' AND NOT is_admin THEN
    -- Only end date change allowed
    IF p_end_date < rec.start_date THEN
      RAISE EXCEPTION 'end_date cannot be before start_date';
    END IF;
    -- Check new end date doesn't cause overlap with another BFD
    IF EXISTS(
      SELECT 1 FROM public.bfd_discounts d
      WHERE d.id <> rec.id
        AND d.product_id = rec.product_id
        AND coalesce(d.sku,'') = coalesce(rec.sku,'')
        AND d.bfd_type = rec.bfd_type
        AND daterange(d.start_date, d.end_date, '[]') &&
            daterange(rec.start_date, p_end_date, '[]')
    ) THEN
      RAISE EXCEPTION 'new end_date would overlap another % BFD for this product+sku', rec.bfd_type;
    END IF;
    UPDATE public.bfd_discounts
      SET end_date = p_end_date, modified_by = actor, modified_on = now()
      WHERE id = rec.id;
  ELSE
    -- Upcoming or admin: full edit with revalidation
    new_product_id := nullif(btrim(p_product_id), '');
    IF new_product_id IS NULL THEN RAISE EXCEPTION 'product_id required'; END IF;
    new_sku := coalesce(btrim(p_sku), '');
    IF p_discount_type NOT IN ('Percentage','Flat Amount') THEN
      RAISE EXCEPTION 'discount_type must be Percentage or Flat Amount';
    END IF;
    IF p_bfd_type NOT IN ('Normal','Event') THEN
      RAISE EXCEPTION 'bfd_type must be Normal or Event';
    END IF;
    new_value := public._bfd_normalize_value(p_discount_type, p_discount_value);

    -- Re-apply 60-day past rule (admin may override)
    IF p_start_date < current_date - 60 AND NOT is_admin THEN
      RAISE EXCEPTION 'start_date cannot be more than 60 days in the past';
    END IF;

    -- Overlap check against OTHER records (same product+sku+type)
    IF EXISTS(
      SELECT 1 FROM public.bfd_discounts d
      WHERE d.id <> rec.id
        AND d.product_id = new_product_id
        AND coalesce(d.sku,'') = new_sku
        AND d.bfd_type = p_bfd_type
        AND daterange(d.start_date, d.end_date, '[]') &&
            daterange(p_start_date, p_end_date, '[]')
    ) THEN
      RAISE EXCEPTION 'edit would overlap another % BFD for this product+sku', p_bfd_type;
    END IF;

    UPDATE public.bfd_discounts
      SET product_id = new_product_id,
          sku = new_sku,
          discount_type = p_discount_type,
          discount_value = new_value,
          start_date = p_start_date,
          end_date = p_end_date,
          bfd_type = p_bfd_type,
          modified_by = actor,
          modified_on = now()
      WHERE id = rec.id;
  END IF;

  RETURN jsonb_build_object('ok', true, 'bfd_id', p_bfd_id);
END; $$;

-- ─── 5. Rewrite bfd_delete: Upcoming-only + Event cascade restore ──
DROP FUNCTION IF EXISTS public.bfd_delete(text, text, text);
CREATE OR REPLACE FUNCTION public.bfd_delete(p_email text, p_bfd_id text, p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  actor text := lower(btrim(p_email));
  rec public.bfd_discounts%ROWTYPE;
  st text;
  restored text[] := ARRAY[]::text[];
  removed_children text[] := ARRAY[]::text[];
  parent_row public.bfd_deleted%ROWTYPE;
  child record;
BEGIN
  PERFORM public.bfd_identify_user(actor);
  IF p_reason IS NULL OR btrim(p_reason) = '' THEN
    RAISE EXCEPTION 'delete_reason required';
  END IF;
  SELECT * INTO rec FROM public.bfd_discounts WHERE bfd_id = p_bfd_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'BFD % not found', p_bfd_id; END IF;

  st := public._bfd_status(rec.start_date, rec.end_date);
  -- NEW: only Upcoming can be deleted (no admin override)
  IF st <> 'Upcoming' THEN
    RAISE EXCEPTION 'only Upcoming BFDs can be deleted (this is %)', st;
  END IF;

  -- If deleting an Event, clean up its split children and restore any archived parents
  IF rec.bfd_type = 'Event' THEN
    FOR child IN
      SELECT * FROM public.bfd_discounts
      WHERE parent_bfd_id <> '' AND bfd_type = 'Normal'
        AND id IN (
          SELECT c.id FROM public.bfd_discounts c
          WHERE c.product_id = rec.product_id
            AND coalesce(c.sku,'') = coalesce(rec.sku,'')
            AND c.parent_bfd_id IN (
              SELECT d.bfd_id FROM public.bfd_deleted d
              WHERE d.delete_reason = 'split_by_event:' || rec.bfd_id
            )
        )
    LOOP
      removed_children := array_append(removed_children, child.bfd_id);
      DELETE FROM public.bfd_discounts WHERE id = child.id;
    END LOOP;

    -- Restore all parents archived by this event
    FOR parent_row IN
      SELECT * FROM public.bfd_deleted
      WHERE delete_reason = 'split_by_event:' || rec.bfd_id
    LOOP
      INSERT INTO public.bfd_discounts(
        bfd_id, timestamp, uploaded_by, product_id, sku, discount_type, discount_value,
        start_date, end_date, bfd_type, parent_bfd_id
      ) VALUES (
        parent_row.bfd_id, parent_row.timestamp, parent_row.uploaded_by,
        parent_row.product_id, parent_row.sku, parent_row.discount_type, parent_row.discount_value,
        parent_row.start_date, parent_row.end_date, parent_row.bfd_type, parent_row.parent_bfd_id
      );
      restored := array_append(restored, parent_row.bfd_id);
      DELETE FROM public.bfd_deleted WHERE id = parent_row.id;
    END LOOP;
  END IF;

  -- Archive the BFD being deleted
  PERFORM public._bfd_archive_row(rec.id, actor, p_reason, st);

  RETURN jsonb_build_object(
    'ok', true,
    'bfd_id', p_bfd_id,
    'restored_parents', to_jsonb(restored),
    'removed_children', to_jsonb(removed_children)
  );
END; $$;

-- ─── 6. Rewrite bfd_search: fuzzy BFD-ID + ranked results + total count ─
-- Ordering priority (rank_score): exact BFD-ID > fuzzy BFD-ID (digits, leading-zero tolerant)
--   > exact product_id > exact sku > product_id substring. Within each rank, newest first.
DROP FUNCTION IF EXISTS public.bfd_search(text, text);
CREATE OR REPLACE FUNCTION public.bfd_search(p_email text, p_query text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  q text := upper(btrim(p_query));
  q_digits text;
  total int;
  rows_json jsonb;
BEGIN
  PERFORM public.bfd_identify_user(p_email);
  IF q = '' THEN
    RETURN jsonb_build_object('total', 0, 'rows', '[]'::jsonb, 'truncated', false);
  END IF;
  -- Extract digits for fuzzy BFD-ID match (e.g., "27110" matches "BFD-027110")
  q_digits := regexp_replace(q, '[^0-9]', '', 'g');

  WITH hits AS (
    SELECT d.* FROM public.bfd_discounts d
    WHERE upper(d.bfd_id) = q
       OR (q_digits <> '' AND ltrim(regexp_replace(d.bfd_id, '[^0-9]', '', 'g'), '0') = ltrim(q_digits, '0'))
       OR upper(d.product_id) = q
       OR upper(d.product_id) LIKE '%' || q || '%'
       OR upper(d.sku) = q
  )
  SELECT count(*) INTO total FROM hits;

  SELECT coalesce(
           jsonb_agg(x ORDER BY (x->>'rank_score')::int ASC, (x->>'timestamp') DESC),
           '[]'::jsonb
         )
    INTO rows_json
  FROM (
    SELECT jsonb_build_object(
      'bfd_id', d.bfd_id,
      'product_id', d.product_id,
      'sku', d.sku,
      'discount_type', d.discount_type,
      'discount_value', d.discount_value,
      'start_date', d.start_date,
      'end_date', d.end_date,
      'bfd_type', d.bfd_type,
      'parent_bfd_id', d.parent_bfd_id,
      'uploaded_by', d.uploaded_by,
      'timestamp', d.timestamp,
      'status', public._bfd_status(d.start_date, d.end_date),
      'rank_score', CASE
        WHEN upper(d.bfd_id) = q THEN 1
        WHEN q_digits <> '' AND ltrim(regexp_replace(d.bfd_id, '[^0-9]', '', 'g'), '0') = ltrim(q_digits, '0') THEN 2
        WHEN upper(d.product_id) = q THEN 3
        WHEN upper(d.sku) = q THEN 4
        ELSE 5
      END
    ) AS x
    FROM public.bfd_discounts d
    WHERE upper(d.bfd_id) = q
       OR (q_digits <> '' AND ltrim(regexp_replace(d.bfd_id, '[^0-9]', '', 'g'), '0') = ltrim(q_digits, '0'))
       OR upper(d.product_id) = q
       OR upper(d.product_id) LIKE '%' || q || '%'
       OR upper(d.sku) = q
    ORDER BY d.timestamp DESC
    LIMIT 500
  ) t;

  RETURN jsonb_build_object(
    'total', total,
    'rows', rows_json,
    'truncated', total > 500
  );
END; $$;

-- ─── 7. Grants (refresh for new/changed functions) ─────────
GRANT EXECUTE ON FUNCTION
  public.bfd_bulk_create(text, jsonb),
  public.bfd_edit(text, text, text, text, text, text, date, date, text),
  public.bfd_delete(text, text, text),
  public.bfd_search(text, text)
TO anon, authenticated;

-- Ensure no dead RPC grant lingers
REVOKE ALL ON FUNCTION public._bfd_next_id() FROM PUBLIC;
```


### 3.3 `supabase/migrations/20260417_bfd_v43_sku_required.sql`

```sql
-- ============================================================
-- BFD Tool v4.3 — SKU is now a mandatory field
-- ============================================================
-- This migration enforces a non-empty SKU everywhere data enters
-- the system. It is additive and safe to re-run.
--
-- Changes:
--   1. Table constraint: bfd_discounts.sku must be non-empty
--      (added NOT VALID so pre-existing empty-SKU rows don't
--       break; operator can VALIDATE once backfill is complete).
--   2. _bfd_validate_row() now rejects missing/blank SKU.
--   3. bfd_edit() now rejects missing/blank SKU on every path.
--
-- Supersedes: 20260417_bfd_v42_fixes.sql
-- ============================================================

-- ─── 1. Table-level CHECK ──────────────────────────────────
-- NOT VALID lets the constraint apply to future writes without
-- failing on any legacy empty-SKU rows still in the table.
-- After you confirm zero empty SKUs exist, run:
--   ALTER TABLE public.bfd_discounts
--     VALIDATE CONSTRAINT bfd_discounts_sku_nonempty;
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'bfd_discounts_sku_nonempty'
      AND conrelid = 'public.bfd_discounts'::regclass
  ) THEN
    ALTER TABLE public.bfd_discounts
      ADD CONSTRAINT bfd_discounts_sku_nonempty
      CHECK (sku IS NOT NULL AND length(btrim(sku)) > 0) NOT VALID;
  END IF;
END $$;

-- ─── 2. _bfd_validate_row: reject empty SKU ────────────────
CREATE OR REPLACE FUNCTION public._bfd_validate_row(p_row jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  product_id     text := nullif(btrim(p_row->>'product_id'), '');
  sku            text := nullif(btrim(p_row->>'sku'), '');   -- CHANGED: null when blank
  discount_type  text := btrim(p_row->>'discount_type');
  discount_value text := p_row->>'discount_value';
  start_date     date;
  end_date       date;
  bfd_type       text := coalesce(nullif(btrim(p_row->>'bfd_type'), ''), 'Normal');
  sd_raw         text := btrim(p_row->>'start_date');
  ed_raw         text := btrim(p_row->>'end_date');
BEGIN
  IF product_id IS NULL THEN RAISE EXCEPTION 'product_id required'; END IF;
  IF sku        IS NULL THEN RAISE EXCEPTION 'sku required'; END IF;   -- NEW (v4.3)

  IF discount_type NOT IN ('Percentage', 'Flat Amount') THEN
    IF lower(discount_type) IN ('percentage','percent','%') THEN discount_type := 'Percentage';
    ELSIF lower(discount_type) IN ('flat','flat amount','amount') THEN discount_type := 'Flat Amount';
    ELSE RAISE EXCEPTION 'discount_type must be Percentage or Flat Amount'; END IF;
  END IF;
  IF bfd_type NOT IN ('Normal','Event') THEN RAISE EXCEPTION 'bfd_type must be Normal or Event'; END IF;

  BEGIN start_date := sd_raw::date; EXCEPTION WHEN OTHERS THEN
    BEGIN start_date := to_date(sd_raw, 'DD-MM-YYYY'); EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'invalid start_date: %', sd_raw; END;
  END;
  BEGIN end_date := ed_raw::date; EXCEPTION WHEN OTHERS THEN
    BEGIN end_date := to_date(ed_raw, 'DD-MM-YYYY'); EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'invalid end_date: %', ed_raw; END;
  END;

  IF end_date < start_date THEN
    RAISE EXCEPTION 'end_date cannot be before start_date';
  END IF;
  IF start_date < current_date - 60 THEN
    RAISE EXCEPTION 'start_date cannot be more than 60 days in the past';
  END IF;

  RETURN jsonb_build_object(
    'product_id',    product_id,
    'sku',           sku,
    'discount_type', discount_type,
    'discount_value',public._bfd_normalize_value(discount_type, discount_value),
    'start_date',    start_date,
    'end_date',      end_date,
    'bfd_type',      bfd_type
  );
END; $$;

-- ─── 3. bfd_edit: reject empty SKU when the field is touched ─
-- bfd_edit already re-validates dates; here we add SKU.
-- The edit RPC accepts p_sku and applies it regardless of path;
-- therefore SKU must be present whenever an edit changes it.
-- For active-row end-date-only edits we still require that the
-- existing row's SKU is non-empty (it will be, post-migration).
CREATE OR REPLACE FUNCTION public.bfd_edit(
  p_email text, p_bfd_id text,
  p_product_id text, p_sku text,
  p_discount_type text, p_discount_value text,
  p_start_date text,  p_end_date text,
  p_bfd_type text,    p_is_admin_override boolean DEFAULT false
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  actor      text := lower(btrim(p_email));
  rec        public.bfd_discounts%ROWTYPE;
  status     text;
  new_sku    text;
  new_start  date;
  new_end    date;
  who        jsonb;
BEGIN
  who := public.bfd_identify_user(actor);
  SELECT * INTO rec FROM public.bfd_discounts WHERE bfd_id = p_bfd_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'BFD % not found', p_bfd_id; END IF;

  status := public._bfd_status(rec.start_date, rec.end_date);

  -- SKU required on every edit path (v4.3)
  new_sku := nullif(btrim(p_sku), '');
  IF new_sku IS NULL THEN
    RAISE EXCEPTION 'sku required';
  END IF;

  -- Active: only end_date may change
  IF status = 'Active' THEN
    BEGIN new_end := p_end_date::date; EXCEPTION WHEN OTHERS THEN
      BEGIN new_end := to_date(p_end_date, 'DD-MM-YYYY'); EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'invalid end_date: %', p_end_date; END;
    END;
    IF new_end < rec.start_date THEN
      RAISE EXCEPTION 'end_date cannot be before start_date';
    END IF;
    -- Overlap on extended end_date vs other same-product/sku/type rows
    IF EXISTS (
      SELECT 1 FROM public.bfd_discounts d
      WHERE d.bfd_id <> rec.bfd_id
        AND d.product_id = rec.product_id
        AND coalesce(d.sku,'') = coalesce(rec.sku,'')
        AND d.bfd_type = rec.bfd_type
        AND daterange(d.start_date, d.end_date, '[]')
         && daterange(rec.start_date, new_end, '[]')
    ) THEN
      RAISE EXCEPTION 'new end_date would overlap another % BFD for this product+sku', rec.bfd_type;
    END IF;
    UPDATE public.bfd_discounts
      SET end_date = new_end, modified_by = actor, modified_on = now()
      WHERE bfd_id = p_bfd_id;
    RETURN jsonb_build_object('ok', true, 'bfd_id', p_bfd_id, 'mode', 'active-end-only');
  END IF;

  -- Expired: non-admin cannot edit; admins go through override below
  IF status = 'Expired' AND NOT coalesce(p_is_admin_override, false) THEN
    RAISE EXCEPTION 'expired BFDs are read-only';
  END IF;

  -- Upcoming (or admin override): full edit
  BEGIN new_start := p_start_date::date; EXCEPTION WHEN OTHERS THEN
    BEGIN new_start := to_date(p_start_date, 'DD-MM-YYYY'); EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'invalid start_date: %', p_start_date; END;
  END;
  BEGIN new_end := p_end_date::date; EXCEPTION WHEN OTHERS THEN
    BEGIN new_end := to_date(p_end_date, 'DD-MM-YYYY'); EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'invalid end_date: %', p_end_date; END;
  END;
  IF new_end < new_start THEN RAISE EXCEPTION 'end_date cannot be before start_date'; END IF;
  IF new_start < current_date - 60 AND NOT coalesce(p_is_admin_override, false) THEN
    RAISE EXCEPTION 'start_date cannot be more than 60 days in the past';
  END IF;

  -- Overlap check against OTHER records (same product+sku+type)
  IF EXISTS (
    SELECT 1 FROM public.bfd_discounts d
    WHERE d.bfd_id <> rec.bfd_id
      AND d.product_id = coalesce(nullif(btrim(p_product_id),''), rec.product_id)
      AND coalesce(d.sku,'') = new_sku
      AND d.bfd_type = coalesce(nullif(btrim(p_bfd_type),''), rec.bfd_type)
      AND daterange(d.start_date, d.end_date, '[]')
       && daterange(new_start, new_end, '[]')
  ) THEN
    RAISE EXCEPTION 'edit would overlap another % BFD for this product+sku', p_bfd_type;
  END IF;

  UPDATE public.bfd_discounts SET
    product_id     = coalesce(nullif(btrim(p_product_id),''), rec.product_id),
    sku            = new_sku,
    discount_type  = coalesce(nullif(btrim(p_discount_type),''), rec.discount_type),
    discount_value = coalesce(public._bfd_normalize_value(
                        coalesce(nullif(btrim(p_discount_type),''), rec.discount_type),
                        nullif(btrim(p_discount_value),'')), rec.discount_value),
    start_date     = new_start,
    end_date       = new_end,
    bfd_type       = coalesce(nullif(btrim(p_bfd_type),''), rec.bfd_type),
    modified_by    = actor,
    modified_on    = now()
  WHERE bfd_id = p_bfd_id;

  RETURN jsonb_build_object('ok', true, 'bfd_id', p_bfd_id, 'mode',
    CASE WHEN coalesce(p_is_admin_override, false) THEN 'admin-override' ELSE 'upcoming-full' END);
END; $$;

GRANT EXECUTE ON FUNCTION public.bfd_edit(
  text, text, text, text, text, text, text, text, text, boolean
) TO anon, authenticated;

-- ─── 4. Quick sanity ───────────────────────────────────────
-- How many live rows still have empty SKU? (Informational.)
-- SELECT count(*) FROM public.bfd_discounts WHERE coalesce(btrim(sku),'') = '';
```


### 3.4 `supabase/migrations/20260418_bfd_v44_location_and_rejected_rows.sql`

```sql
-- ============================================================
-- BFD Tool v4.4 — mandatory Location + structured rejected_rows
-- ============================================================
-- Two user-requested changes in one re-runnable migration:
--
--   A. Mandatory "location" field. Allowed values:
--        'All Location', 'Hyderabad', 'Bangalore'
--      Applies to bfd_discounts and bfd_deleted. Legacy rows
--      are backfilled to 'All Location' so the NOT NULL add
--      doesn't break existing data. Location is part of the
--      overlap key (same product+sku+location+type).
--
--   B. bfd_bulk_create now returns a STRUCTURED
--        rejected_rows : [
--          { index, row, reason, conflict_bfd_id }
--        ]
--      so the UI can build a "download rejected rows CSV"
--      and show the colliding BFD ID when an overlap rejects.
--      The legacy `errors[]` text array is kept for backwards
--      compatibility.
--
-- Supersedes: 20260417_bfd_v43_sku_required.sql (SKU-required parts
--  are folded in below so this migration is fully standalone).
-- ============================================================

-- ─── 0. Fold-in: SKU non-empty CHECK (from v4.3) ────────────
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conname = 'bfd_discounts_sku_nonempty'
       AND conrelid = 'public.bfd_discounts'::regclass
  ) THEN
    ALTER TABLE public.bfd_discounts
      ADD CONSTRAINT bfd_discounts_sku_nonempty
      CHECK (sku IS NOT NULL AND length(btrim(sku)) > 0) NOT VALID;
  END IF;
END $$;

-- ─── 1. Add `location` column to bfd_discounts ──────────────
-- Use ADD COLUMN ... NOT NULL DEFAULT to leverage Postgres 11+ fast path:
-- no physical row rewrite, no per-row validation (so legacy rows with
-- empty SKU won't trip the v4.3 sku_nonempty CHECK during backfill).
ALTER TABLE public.bfd_discounts
  ADD COLUMN IF NOT EXISTS location text NOT NULL DEFAULT 'All Location';

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conname = 'bfd_discounts_location_valid'
       AND conrelid = 'public.bfd_discounts'::regclass
  ) THEN
    ALTER TABLE public.bfd_discounts
      ADD CONSTRAINT bfd_discounts_location_valid
      CHECK (location IN ('All Location','Hyderabad','Bangalore'));
  END IF;
END $$;

-- ─── 2. Add `location` column to bfd_deleted ────────────────
ALTER TABLE public.bfd_deleted
  ADD COLUMN IF NOT EXISTS location text DEFAULT 'All Location';

-- (no NOT NULL on the archive table — archives from legacy
--  v4.3 rows may predate the column; backfill + CHECK only.)
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conname = 'bfd_deleted_location_valid'
       AND conrelid = 'public.bfd_deleted'::regclass
  ) THEN
    ALTER TABLE public.bfd_deleted
      ADD CONSTRAINT bfd_deleted_location_valid
      CHECK (location IS NULL OR location IN ('All Location','Hyderabad','Bangalore'));
  END IF;
END $$;

-- ─── 3. _bfd_validate_row: require + validate location ─────
CREATE OR REPLACE FUNCTION public._bfd_validate_row(p_row jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  product_id     text := nullif(btrim(p_row->>'product_id'), '');
  sku            text := nullif(btrim(p_row->>'sku'), '');
  loc            text := nullif(btrim(p_row->>'location'), '');
  discount_type  text := btrim(p_row->>'discount_type');
  discount_value text := p_row->>'discount_value';
  start_date     date;
  end_date       date;
  bfd_type       text := coalesce(nullif(btrim(p_row->>'bfd_type'), ''), 'Normal');
  sd_raw         text := btrim(p_row->>'start_date');
  ed_raw         text := btrim(p_row->>'end_date');
BEGIN
  IF product_id IS NULL THEN RAISE EXCEPTION 'product_id required'; END IF;
  IF sku        IS NULL THEN RAISE EXCEPTION 'sku required'; END IF;
  IF loc        IS NULL THEN RAISE EXCEPTION 'location required'; END IF;   -- NEW v4.4
  IF loc NOT IN ('All Location','Hyderabad','Bangalore') THEN
    RAISE EXCEPTION 'location must be one of: All Location, Hyderabad, Bangalore';
  END IF;

  IF discount_type NOT IN ('Percentage', 'Flat Amount') THEN
    IF lower(discount_type) IN ('percentage','percent','%') THEN discount_type := 'Percentage';
    ELSIF lower(discount_type) IN ('flat','flat amount','amount') THEN discount_type := 'Flat Amount';
    ELSE RAISE EXCEPTION 'discount_type must be Percentage or Flat Amount'; END IF;
  END IF;
  IF bfd_type NOT IN ('Normal','Event') THEN RAISE EXCEPTION 'bfd_type must be Normal or Event'; END IF;

  BEGIN start_date := sd_raw::date; EXCEPTION WHEN OTHERS THEN
    BEGIN start_date := to_date(sd_raw, 'DD-MM-YYYY'); EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'invalid start_date: %', sd_raw; END;
  END;
  BEGIN end_date := ed_raw::date; EXCEPTION WHEN OTHERS THEN
    BEGIN end_date := to_date(ed_raw, 'DD-MM-YYYY'); EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'invalid end_date: %', ed_raw; END;
  END;

  IF end_date < start_date THEN
    RAISE EXCEPTION 'end_date cannot be before start_date';
  END IF;
  IF start_date < current_date - 60 THEN
    RAISE EXCEPTION 'start_date cannot be more than 60 days in the past';
  END IF;

  RETURN jsonb_build_object(
    'product_id',    product_id,
    'sku',           sku,
    'location',      loc,
    'discount_type', discount_type,
    'discount_value',public._bfd_normalize_value(discount_type, discount_value),
    'start_date',    start_date,
    'end_date',      end_date,
    'bfd_type',      bfd_type
  );
END; $$;

-- ─── 4. bfd_bulk_create: location-aware + structured rejects ─
DROP FUNCTION IF EXISTS public.bfd_bulk_create(text, jsonb);
CREATE OR REPLACE FUNCTION public.bfd_bulk_create(p_email text, p_rows jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  actor       text := lower(btrim(p_email));
  created     int  := 0;
  split_ct    int  := 0;
  rejected    int  := 0;
  dropped     text[] := ARRAY[]::text[];
  errs        text[] := ARRAY[]::text[];
  rejects     jsonb  := '[]'::jsonb;   -- NEW: structured rejected rows
  p_row       jsonb;
  norm        jsonb;
  new_id      text;
  new_rec     public.bfd_discounts%ROWTYPE;
  overlap     record;
  row_num     int  := 0;
  had_before  bool;
  had_after   bool;
  conflict_id text;
  reason_txt  text;
BEGIN
  PERFORM public.bfd_identify_user(actor);
  IF jsonb_typeof(p_rows) <> 'array' THEN
    RAISE EXCEPTION 'rows must be a JSON array';
  END IF;

  FOR p_row IN SELECT * FROM jsonb_array_elements(p_rows) LOOP
    row_num := row_num + 1;
    conflict_id := NULL;
    reason_txt  := NULL;

    -- (a) Validate: exceptions here mean "bad input", no conflict id.
    BEGIN
      norm := public._bfd_validate_row(p_row);
    EXCEPTION WHEN OTHERS THEN
      rejected := rejected + 1;
      errs     := array_append(errs, format('row %s: %s', row_num, SQLERRM));
      rejects  := rejects || jsonb_build_array(jsonb_build_object(
        'index',           row_num,
        'row',             p_row,
        'reason',          SQLERRM,
        'conflict_bfd_id', NULL
      ));
      CONTINUE;
    END;

    -- (b) Overlap check: same product+sku+location+type.
    SELECT d.bfd_id INTO conflict_id
      FROM public.bfd_discounts d
     WHERE d.product_id = norm->>'product_id'
       AND coalesce(d.sku,'') = coalesce(norm->>'sku','')
       AND coalesce(d.location,'All Location') = norm->>'location'
       AND d.bfd_type = norm->>'bfd_type'
       AND daterange(d.start_date, d.end_date, '[]') &&
           daterange((norm->>'start_date')::date, (norm->>'end_date')::date, '[]')
     LIMIT 1;

    IF conflict_id IS NOT NULL THEN
      reason_txt := format(
        'overlapping %s BFD exists for product %s, sku %s, location %s (conflicts with %s)',
        norm->>'bfd_type', norm->>'product_id',
        norm->>'sku', norm->>'location', conflict_id
      );
      rejected := rejected + 1;
      errs     := array_append(errs, format('row %s: %s', row_num, reason_txt));
      rejects  := rejects || jsonb_build_array(jsonb_build_object(
        'index',           row_num,
        'row',             p_row,
        'reason',          reason_txt,
        'conflict_bfd_id', conflict_id
      ));
      CONTINUE;
    END IF;

    -- (c) Insert (any DB-level exception here also lands structured).
    BEGIN
      new_id := public._bfd_next_id();
      INSERT INTO public.bfd_discounts(
        bfd_id, uploaded_by, product_id, sku, location,
        discount_type, discount_value,
        start_date, end_date, bfd_type, parent_bfd_id
      ) VALUES (
        new_id, actor, norm->>'product_id', norm->>'sku', norm->>'location',
        norm->>'discount_type', norm->>'discount_value',
        (norm->>'start_date')::date, (norm->>'end_date')::date,
        norm->>'bfd_type', ''
      ) RETURNING * INTO new_rec;
      created := created + 1;

      -- (d) Event split vs same product+sku+location Normals.
      IF new_rec.bfd_type = 'Event' THEN
        FOR overlap IN
          SELECT * FROM public.bfd_discounts d
           WHERE d.product_id = new_rec.product_id
             AND coalesce(d.sku,'') = coalesce(new_rec.sku,'')
             AND coalesce(d.location,'All Location') = new_rec.location
             AND d.bfd_type = 'Normal'
             AND d.bfd_id <> new_rec.bfd_id
             AND daterange(d.start_date, d.end_date, '[]') &&
                 daterange(new_rec.start_date, new_rec.end_date, '[]')
        LOOP
          had_before := overlap.start_date < new_rec.start_date;
          had_after  := overlap.end_date   > new_rec.end_date;

          IF had_before THEN
            INSERT INTO public.bfd_discounts(
              bfd_id, uploaded_by, product_id, sku, location,
              discount_type, discount_value,
              start_date, end_date, bfd_type, parent_bfd_id
            ) VALUES (
              public._bfd_next_id(), overlap.uploaded_by, overlap.product_id,
              overlap.sku, overlap.location,
              overlap.discount_type, overlap.discount_value,
              overlap.start_date, new_rec.start_date - 1,
              'Normal', overlap.bfd_id
            );
            split_ct := split_ct + 1;
          END IF;

          IF had_after THEN
            INSERT INTO public.bfd_discounts(
              bfd_id, uploaded_by, product_id, sku, location,
              discount_type, discount_value,
              start_date, end_date, bfd_type, parent_bfd_id
            ) VALUES (
              public._bfd_next_id(), overlap.uploaded_by, overlap.product_id,
              overlap.sku, overlap.location,
              overlap.discount_type, overlap.discount_value,
              new_rec.end_date + 1, overlap.end_date,
              'Normal', overlap.bfd_id
            );
            split_ct := split_ct + 1;
          END IF;

          IF NOT had_before AND NOT had_after THEN
            dropped := array_append(dropped, overlap.bfd_id);
          END IF;

          PERFORM public._bfd_archive_row(
            overlap.id, actor, 'split_by_event:' || new_rec.bfd_id,
            public._bfd_status(overlap.start_date, overlap.end_date)
          );
        END LOOP;
      END IF;
    EXCEPTION WHEN OTHERS THEN
      rejected := rejected + 1;
      errs     := array_append(errs, format('row %s: %s', row_num, SQLERRM));
      rejects  := rejects || jsonb_build_array(jsonb_build_object(
        'index',           row_num,
        'row',             p_row,
        'reason',          SQLERRM,
        'conflict_bfd_id', NULL
      ));
    END;
  END LOOP;

  RETURN jsonb_build_object(
    'created',         created,
    'split',           split_ct,
    'rejected',        rejected,
    'dropped_normals', to_jsonb(dropped),
    'errors',          to_jsonb(errs),
    'rejected_rows',   rejects
  );
END; $$;

GRANT EXECUTE ON FUNCTION public.bfd_bulk_create(text, jsonb)
  TO anon, authenticated;

-- ─── 5. bfd_edit: accept p_location, validate, overlap-aware ─
DROP FUNCTION IF EXISTS public.bfd_edit(
  text, text, text, text, text, text, text, text, text, boolean
);
CREATE OR REPLACE FUNCTION public.bfd_edit(
  p_email text, p_bfd_id text,
  p_product_id text, p_sku text,
  p_discount_type text, p_discount_value text,
  p_start_date text,  p_end_date text,
  p_bfd_type text,    p_location text,
  p_is_admin_override boolean DEFAULT false
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  actor        text := lower(btrim(p_email));
  rec          public.bfd_discounts%ROWTYPE;
  status       text;
  new_sku      text;
  new_loc      text;
  new_start    date;
  new_end      date;
  conflict_id  text;
  who          jsonb;
BEGIN
  who := public.bfd_identify_user(actor);
  SELECT * INTO rec FROM public.bfd_discounts WHERE bfd_id = p_bfd_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'BFD % not found', p_bfd_id; END IF;

  status := public._bfd_status(rec.start_date, rec.end_date);

  -- SKU + location required on every edit path (v4.3/v4.4)
  new_sku := nullif(btrim(p_sku), '');
  IF new_sku IS NULL THEN RAISE EXCEPTION 'sku required'; END IF;
  new_loc := nullif(btrim(p_location), '');
  IF new_loc IS NULL THEN RAISE EXCEPTION 'location required'; END IF;
  IF new_loc NOT IN ('All Location','Hyderabad','Bangalore') THEN
    RAISE EXCEPTION 'location must be one of: All Location, Hyderabad, Bangalore';
  END IF;

  -- Active: only end_date may change
  IF status = 'Active' THEN
    BEGIN new_end := p_end_date::date; EXCEPTION WHEN OTHERS THEN
      BEGIN new_end := to_date(p_end_date, 'DD-MM-YYYY'); EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'invalid end_date: %', p_end_date; END;
    END;
    IF new_end < rec.start_date THEN
      RAISE EXCEPTION 'end_date cannot be before start_date';
    END IF;
    SELECT d.bfd_id INTO conflict_id
      FROM public.bfd_discounts d
     WHERE d.bfd_id <> rec.bfd_id
       AND d.product_id = rec.product_id
       AND coalesce(d.sku,'') = coalesce(rec.sku,'')
       AND coalesce(d.location,'All Location') = coalesce(rec.location,'All Location')
       AND d.bfd_type = rec.bfd_type
       AND daterange(d.start_date, d.end_date, '[]')
        && daterange(rec.start_date, new_end, '[]')
     LIMIT 1;
    IF conflict_id IS NOT NULL THEN
      RAISE EXCEPTION 'new end_date would overlap another % BFD for this product+sku+location (conflicts with %)', rec.bfd_type, conflict_id;
    END IF;
    UPDATE public.bfd_discounts
       SET end_date = new_end, modified_by = actor, modified_on = now()
     WHERE bfd_id = p_bfd_id;
    RETURN jsonb_build_object('ok', true, 'bfd_id', p_bfd_id, 'mode', 'active-end-only');
  END IF;

  IF status = 'Expired' AND NOT coalesce(p_is_admin_override, false) THEN
    RAISE EXCEPTION 'expired BFDs are read-only';
  END IF;

  -- Upcoming (or admin override): full edit
  BEGIN new_start := p_start_date::date; EXCEPTION WHEN OTHERS THEN
    BEGIN new_start := to_date(p_start_date, 'DD-MM-YYYY'); EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'invalid start_date: %', p_start_date; END;
  END;
  BEGIN new_end := p_end_date::date; EXCEPTION WHEN OTHERS THEN
    BEGIN new_end := to_date(p_end_date, 'DD-MM-YYYY'); EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'invalid end_date: %', p_end_date; END;
  END;
  IF new_end < new_start THEN RAISE EXCEPTION 'end_date cannot be before start_date'; END IF;
  IF new_start < current_date - 60 AND NOT coalesce(p_is_admin_override, false) THEN
    RAISE EXCEPTION 'start_date cannot be more than 60 days in the past';
  END IF;

  SELECT d.bfd_id INTO conflict_id
    FROM public.bfd_discounts d
   WHERE d.bfd_id <> rec.bfd_id
     AND d.product_id = coalesce(nullif(btrim(p_product_id),''), rec.product_id)
     AND coalesce(d.sku,'') = new_sku
     AND coalesce(d.location,'All Location') = new_loc
     AND d.bfd_type = coalesce(nullif(btrim(p_bfd_type),''), rec.bfd_type)
     AND daterange(d.start_date, d.end_date, '[]')
      && daterange(new_start, new_end, '[]')
   LIMIT 1;
  IF conflict_id IS NOT NULL THEN
    RAISE EXCEPTION 'edit would overlap another % BFD for this product+sku+location (conflicts with %)', p_bfd_type, conflict_id;
  END IF;

  UPDATE public.bfd_discounts SET
    product_id     = coalesce(nullif(btrim(p_product_id),''), rec.product_id),
    sku            = new_sku,
    location       = new_loc,
    discount_type  = coalesce(nullif(btrim(p_discount_type),''), rec.discount_type),
    discount_value = coalesce(public._bfd_normalize_value(
                        coalesce(nullif(btrim(p_discount_type),''), rec.discount_type),
                        nullif(btrim(p_discount_value),'')), rec.discount_value),
    start_date     = new_start,
    end_date       = new_end,
    bfd_type       = coalesce(nullif(btrim(p_bfd_type),''), rec.bfd_type),
    modified_by    = actor,
    modified_on    = now()
  WHERE bfd_id = p_bfd_id;

  RETURN jsonb_build_object('ok', true, 'bfd_id', p_bfd_id, 'mode',
    CASE WHEN coalesce(p_is_admin_override, false) THEN 'admin-override' ELSE 'upcoming-full' END);
END; $$;

GRANT EXECUTE ON FUNCTION public.bfd_edit(
  text, text, text, text, text, text, text, text, text, text, boolean
) TO anon, authenticated;

-- ─── 6. _bfd_archive_row: also carry location into bfd_deleted ─
CREATE OR REPLACE FUNCTION public._bfd_archive_row(
  p_id uuid, p_actor text, p_reason text, p_original_status text
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO public.bfd_deleted(
    bfd_id, timestamp, uploaded_by, product_id, sku, location,
    discount_type, discount_value, start_date, end_date,
    bfd_type, parent_bfd_id,
    original_status, deleted_by, deleted_on, delete_reason
  )
  SELECT
    bfd_id, timestamp, uploaded_by, product_id, sku, location,
    discount_type, discount_value, start_date, end_date,
    bfd_type, parent_bfd_id,
    p_original_status, p_actor, now(), p_reason
  FROM public.bfd_discounts WHERE id = p_id;

  DELETE FROM public.bfd_discounts WHERE id = p_id;
END; $$;

-- ─── 7. bfd_export_all: emit location ──────────────────────
CREATE OR REPLACE FUNCTION public.bfd_export_all()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  RETURN jsonb_build_object(
    'generated_at', now(),
    'discounts', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
        'bfd_id', bfd_id, 'timestamp', timestamp, 'uploaded_by', uploaded_by,
        'product_id', product_id, 'sku', sku, 'location', location,
        'discount_type', discount_type, 'discount_value', discount_value,
        'start_date', start_date, 'end_date', end_date,
        'bfd_type', bfd_type, 'parent_bfd_id', parent_bfd_id,
        'status', public._bfd_status(start_date, end_date),
        'modified_by', modified_by, 'modified_on', modified_on
      ) ORDER BY bfd_id), '[]'::jsonb)
      FROM public.bfd_discounts
    ),
    'deleted', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
        'bfd_id', bfd_id, 'timestamp', timestamp, 'uploaded_by', uploaded_by,
        'product_id', product_id, 'sku', sku, 'location', location,
        'discount_type', discount_type, 'discount_value', discount_value,
        'start_date', start_date, 'end_date', end_date,
        'bfd_type', bfd_type, 'parent_bfd_id', parent_bfd_id,
        'original_status', original_status, 'deleted_by', deleted_by,
        'deleted_on', deleted_on, 'delete_reason', delete_reason
      ) ORDER BY deleted_on DESC), '[]'::jsonb)
      FROM public.bfd_deleted
    ),
    'admins', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
        'email', email, 'added_by', added_by, 'added_on', added_on
      ) ORDER BY added_on), '[]'::jsonb)
      FROM public.bfd_admins
    )
  );
END; $$;

GRANT EXECUTE ON FUNCTION public.bfd_export_all() TO anon, authenticated;

-- ─── 8. Quick sanity ───────────────────────────────────────
-- SELECT count(*) FROM public.bfd_discounts WHERE location IS NULL;      -- expect 0
-- SELECT count(*) FROM public.bfd_discounts WHERE location NOT IN
--   ('All Location','Hyderabad','Bangalore');                           -- expect 0
```


### 3.5 `supabase/migrations/20260418_bfd_v45_location_uniqueness_and_search.sql`

```sql
-- ─────────────────────────────────────────────────────────────────────────────
-- BFD v4.5: Location in uniqueness key + location in read RPCs (search / list)
--
-- Context: v4.4 added location support to writes (bulk_create, edit, validate,
-- archive, export), but three things were missed:
--   1) The unique business-key index `ux_bfd_discounts_business_key` did NOT
--      include location, so a Hyderabad BFD for the same product/sku/dates
--      as an existing Bangalore BFD would fail on the unique constraint and
--      be rejected even though they are NOT really duplicates.
--   2) bfd_search() did not include location in its returned jsonb rows.
--   3) bfd_admin_list() did not include location in its returned jsonb rows.
--
-- This migration fixes all three and also adds a helpful btree index on
-- location for range scans. No data change is required — every existing
-- row already has location = 'All Location' from v4.4's backfill.
-- ─────────────────────────────────────────────────────────────────────────────

BEGIN;

-- 1. Fix the unique business-key index so location is part of the key.
DROP INDEX IF EXISTS public.ux_bfd_discounts_business_key;
CREATE UNIQUE INDEX ux_bfd_discounts_business_key
  ON public.bfd_discounts USING btree (
    COALESCE(product_id, ''),
    COALESCE(sku, ''),
    COALESCE(location, 'All Location'),
    COALESCE(discount_type, ''),
    discount_value,
    start_date,
    end_date,
    COALESCE(bfd_type, ''),
    COALESCE(parent_bfd_id, '')
  );

-- 2. Add a performance index on location for dashboards and location-filtered queries.
CREATE INDEX IF NOT EXISTS idx_bfd_location
  ON public.bfd_discounts(location);

-- 3. bfd_search: include location in the jsonb rows.
DROP FUNCTION IF EXISTS public.bfd_search(text, text) CASCADE;
CREATE FUNCTION public.bfd_search(p_email text, p_query text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $fn$
DECLARE
  q         text := upper(btrim(coalesce(p_query,'')));
  rows_json jsonb;
  total_ct  int  := 0;
  trunc     bool := false;
BEGIN
  PERFORM public.bfd_identify_user(p_email);

  SELECT count(*) INTO total_ct
    FROM public.bfd_discounts d
   WHERE q = ''
      OR upper(d.bfd_id)              = q
      OR upper(d.product_id)          = q
      OR upper(d.product_id)          LIKE '%' || q || '%'
      OR upper(coalesce(d.sku,''))    = q
      OR upper(coalesce(d.sku,''))    LIKE '%' || q || '%';

  IF total_ct > 200 THEN trunc := true; END IF;

  SELECT coalesce(jsonb_agg(r ORDER BY ts DESC), '[]'::jsonb)
    INTO rows_json
    FROM (
      SELECT d.timestamp AS ts,
             jsonb_build_object(
               'bfd_id',         d.bfd_id,
               'product_id',     d.product_id,
               'sku',            d.sku,
               'location',       coalesce(d.location, 'All Location'),
               'discount_type',  d.discount_type,
               'discount_value', d.discount_value,
               'start_date',     d.start_date,
               'end_date',       d.end_date,
               'bfd_type',       d.bfd_type,
               'parent_bfd_id',  d.parent_bfd_id,
               'uploaded_by',    d.uploaded_by,
               'timestamp',      d.timestamp,
               'status',         public._bfd_status(d.start_date, d.end_date)
             ) AS r
        FROM public.bfd_discounts d
       WHERE q = ''
          OR upper(d.bfd_id)              = q
          OR upper(d.product_id)          = q
          OR upper(d.product_id)          LIKE '%' || q || '%'
          OR upper(coalesce(d.sku,''))    = q
          OR upper(coalesce(d.sku,''))    LIKE '%' || q || '%'
       ORDER BY d.timestamp DESC
       LIMIT 200
    ) t;

  RETURN jsonb_build_object(
    'rows',      rows_json,
    'total',     total_ct,
    'truncated', trunc
  );
END;
$fn$;
GRANT EXECUTE ON FUNCTION public.bfd_search(text, text) TO anon, authenticated;

-- 4. bfd_admin_list: include location in the jsonb rows.
DROP FUNCTION IF EXISTS public.bfd_admin_list(text, integer, integer) CASCADE;
CREATE FUNCTION public.bfd_admin_list(
  p_email     text,
  p_page      integer,
  p_page_size integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $fn$
DECLARE
  v_page  int := greatest(coalesce(p_page, 1), 1);
  v_size  int := least(greatest(coalesce(p_page_size, 50), 1), 500);
  v_off   int := (v_page - 1) * v_size;
  v_total int;
  v_rows  jsonb;
BEGIN
  PERFORM public.bfd_identify_user(p_email);

  SELECT count(*) INTO v_total FROM public.bfd_discounts;

  SELECT coalesce(jsonb_agg(r ORDER BY ts DESC), '[]'::jsonb)
    INTO v_rows
    FROM (
      SELECT d.timestamp AS ts,
             jsonb_build_object(
               'bfd_id',         d.bfd_id,
               'product_id',     d.product_id,
               'sku',            d.sku,
               'location',       coalesce(d.location, 'All Location'),
               'discount_type',  d.discount_type,
               'discount_value', d.discount_value,
               'start_date',     d.start_date,
               'end_date',       d.end_date,
               'bfd_type',       d.bfd_type,
               'parent_bfd_id',  d.parent_bfd_id,
               'uploaded_by',    d.uploaded_by,
               'timestamp',      d.timestamp,
               'status',         public._bfd_status(d.start_date, d.end_date)
             ) AS r
        FROM public.bfd_discounts d
       ORDER BY d.timestamp DESC
       OFFSET v_off LIMIT v_size
    ) t;

  RETURN jsonb_build_object(
    'page',      v_page,
    'page_size', v_size,
    'total',     v_total,
    'rows',      v_rows
  );
END;
$fn$;
GRANT EXECUTE ON FUNCTION public.bfd_admin_list(text, integer, integer)
  TO anon, authenticated;

COMMIT;
```


## 4. Frontend (Vercel static SPA)


No build step. The browser imports `@supabase/supabase-js` from esm.sh. `config.js` holds the public anon key + project URL. All logic is in `app.js`.

**Tabs rendered by `app.js`:** Manual Entry · CSV Upload · Manage BFDs · Admin Panel (admins only) · Settings (admins only).

**CSV parser contract** (in `app.js`):
- Accepts these headers (case-insensitive, many aliases): `product_id` / `product id` / `product`, `sku`, `location`, `discount_type` / `type`, `discount_value` / `value`, `start_date` / `start`, `end_date` / `end`, `bfd_type`.
- Lines starting with `#` are ignored.
- Location must be one of: `All Location`, `Bangalore`, `Hyderabad`, `Mumbai`, `Delhi NCR`, `Chennai`, `Pune`, `Kolkata`.

### 4.1 `index.html`

```html
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Brand Discount Tool-FC — FirstClub</title>
  <link rel="preconnect" href="https://fonts.googleapis.com" />
  <link rel="preconnect" href="https://fonts.gstatic.com" crossorigin />
  <link href="https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700&display=swap" rel="stylesheet" />
  <link rel="stylesheet" href="./styles.css" />
</head>
<body>
  <!-- Email gate: shown until user saves a @firstclub.co.in email -->
  <div id="gate" class="gate hidden">
    <form id="gateForm" class="gate-card">
      <div class="gate-brand">FirstClub</div>
      <h1>Brand Discount Tool-FC</h1>
      <p class="gate-sub">Brand discount management. Enter your work email to continue — we'll remember it on this device.</p>
      <label for="gateEmail">Work email</label>
      <input id="gateEmail" type="email" placeholder="you@firstclub.co.in" autocomplete="email" required />
      <button type="submit" class="btn btn-primary btn-block">Continue</button>
      <p id="gateError" class="gate-error hidden"></p>
    </form>
  </div>

  <!-- Main app shell -->
  <div id="app" class="app hidden">
    <header class="topbar">
      <div class="topbar-left">
        <div class="brand-logo" aria-label="FirstClub">
          <svg viewBox="0 0 180 40" width="144" height="32" role="img" aria-label="FIRSTCLUB" xmlns="http://www.w3.org/2000/svg">
            <rect width="180" height="40" fill="#17382F" rx="6" />
            <polygon points="16,8 24,20 16,32 8,20" fill="#D12F42" />
            <text x="32" y="27" font-family="Inter, Arial, sans-serif" font-weight="800" font-size="17" fill="#FFFFFF" letter-spacing="1.2">FIRSTCLUB</text>
          </svg>
        </div>
        <div class="brand-text">
          <div class="brand-title">Brand Discount Tool-FC</div>
          <div class="brand-sub">v4.4</div>
        </div>
      </div>
      <nav class="tabs" id="tabs" role="tablist">
        <button class="tab active" data-tab="manual" type="button">Manual</button>
        <button class="tab" data-tab="upload" type="button">CSV Upload</button>
        <button class="tab" data-tab="manage" type="button">Manage</button>
        <button class="tab admin-only hidden" data-tab="admin" type="button">Admin</button>
        <button class="tab admin-only hidden" data-tab="settings" type="button">Settings</button>
      </nav>
      <div class="topbar-right">
        <span class="user-chip" id="userChip">—</span>
        <button id="signOutButton" class="btn btn-ghost" type="button" title="Clear saved email">Switch user</button>
      </div>
    </header>

    <div id="banner" class="banner hidden"></div>

    <main class="content">
      <!-- MANUAL ENTRY -->
      <section class="panel active" data-panel="manual">
        <div class="panel-head">
          <div>
            <h2>Manual Entry</h2>
            <p class="panel-sub">Add multiple rows, then submit them in one batch.</p>
          </div>
          <div class="panel-actions-head">
            <button id="addRowButton" class="btn btn-secondary" type="button">+ Row</button>
            <button id="submitManualButton" class="btn btn-primary" type="button">Submit</button>
          </div>
        </div>
        <div class="table-wrap">
          <table class="data-table compact">
            <thead>
              <tr>
                <th>Product ID *</th>
                <th>SKU *</th>
                <th>Location *</th>
                <th>Type *</th>
                <th>Value *</th>
                <th>Start *</th>
                <th>End *</th>
                <th>BFD Type *</th>
                <th></th>
              </tr>
            </thead>
            <tbody id="manualRows"></tbody>
          </table>
        </div>
      </section>

      <!-- CSV UPLOAD -->
      <section class="panel" data-panel="upload">
        <div class="panel-head">
          <div>
            <h2>CSV Upload</h2>
            <p class="panel-sub">Bulk import. Lines starting with <code>#</code> are ignored.</p>
          </div>
          <button id="downloadTemplateButton" class="btn btn-secondary" type="button">Download Template</button>
        </div>
        <div class="upload-card" id="dropZone">
          <div class="upload-icon">⇡</div>
          <div class="upload-text">Drop CSV here or click to browse</div>
          <div class="upload-sub">Columns: product_id *, sku *, location *, discount_type *, discount_value *, start_date *, end_date *, bfd_type (* = required). Location must be one of: All Location, Hyderabad, Bangalore.</div>
          <input id="csvFile" type="file" accept=".csv,text/csv" hidden />
        </div>
        <div class="upload-actions">
          <button id="uploadCsvButton" class="btn btn-primary" type="button" disabled>Process CSV</button>
          <span id="csvFileName" class="muted">No file selected</span>
        </div>
      </section>

      <!-- MANAGE -->
      <section class="panel" data-panel="manage">
        <div class="panel-head">
          <div>
            <h2>Manage BFDs</h2>
            <p class="panel-sub">Search by BFD ID or Product ID. Edit active/upcoming; expired are read-only.</p>
          </div>
        </div>
        <div class="search-row">
          <input id="manageSearch" type="text" placeholder="BFD-0001 or product ID…" />
          <button id="manageSearchButton" class="btn btn-primary" type="button">Search</button>
          <button id="manageClearButton" class="btn btn-ghost" type="button">Clear</button>
        </div>
        <div class="table-wrap">
          <table class="data-table compact">
            <thead>
              <tr>
                <th>BFD ID</th>
                <th>Product</th>
                <th>SKU</th>
                <th>Location</th>
                <th>Discount</th>
                <th>Start</th>
                <th>End</th>
                <th>Type</th>
                <th>Status</th>
                <th></th>
              </tr>
            </thead>
            <tbody id="manageTableBody">
              <tr><td colspan="10" class="empty-cell">Search to load results.</td></tr>
            </tbody>
          </table>
        </div>
      </section>

      <!-- ADMIN -->
      <section class="panel admin-only hidden" data-panel="admin">
        <div class="panel-head">
          <div>
            <h2>Admin Panel</h2>
            <p class="panel-sub">All BFDs with pagination. Edit or delete any record.</p>
          </div>
          <button id="refreshAdminButton" class="btn btn-secondary" type="button">↻ Refresh</button>
        </div>
        <div class="search-row">
          <input id="adminFilter" type="text" placeholder="Filter on this page…" />
          <select id="adminStatusFilter">
            <option value="">All statuses</option>
            <option value="Active">Active</option>
            <option value="Upcoming">Upcoming</option>
            <option value="Expired">Expired</option>
          </select>
        </div>
        <div class="table-wrap">
          <table class="data-table compact">
            <thead>
              <tr>
                <th>BFD ID</th>
                <th>Product</th>
                <th>SKU</th>
                <th>Location</th>
                <th>Discount</th>
                <th>Start</th>
                <th>End</th>
                <th>Type</th>
                <th>Status</th>
                <th>Uploaded By</th>
                <th></th>
              </tr>
            </thead>
            <tbody id="adminTableBody">
              <tr><td colspan="11" class="empty-cell">Admin data will load here.</td></tr>
            </tbody>
          </table>
        </div>
        <div class="pager">
          <button id="prevAdminPage" class="btn btn-ghost" type="button">← Previous</button>
          <span id="adminPagerLabel" class="pager-label">Page 1</span>
          <button id="nextAdminPage" class="btn btn-ghost" type="button">Next →</button>
        </div>
      </section>

      <!-- SETTINGS -->
      <section class="panel admin-only hidden" data-panel="settings">
        <div class="panel-head">
          <div>
            <h2>Settings · Admins</h2>
            <p class="panel-sub">Grant admin rights to a @firstclub.co.in user. Super admin cannot be removed.</p>
          </div>
        </div>
        <div class="search-row">
          <input id="newAdminEmail" type="email" placeholder="new-admin@firstclub.co.in" />
          <button id="addAdminButton" class="btn btn-primary" type="button">Add Admin</button>
        </div>
        <div class="table-wrap">
          <table class="data-table compact">
            <thead>
              <tr><th>Email</th><th>Added By</th><th>Added On</th><th></th></tr>
            </thead>
            <tbody id="adminListBody">
              <tr><td colspan="4" class="empty-cell">Admin list will load here.</td></tr>
            </tbody>
          </table>
        </div>
      </section>
    </main>
  </div>

  <!-- EDIT / DELETE DIALOG -->
  <dialog id="editDialog" class="modal">
    <form method="dialog" class="modal-card" id="editForm">
      <div class="modal-head">
        <div>
          <div class="modal-eyebrow">Edit BFD</div>
          <h3 id="editTitle">BFD-0000</h3>
        </div>
        <button class="icon-button" value="cancel" type="submit" aria-label="Close">×</button>
      </div>
      <div class="modal-grid">
        <label>Product ID *<input id="editProductId" type="text" required /></label>
        <label>SKU *<input id="editSku" type="text" required /></label>
        <label>Location *
          <select id="editLocation" required>
            <option value="All Location">All Location</option>
            <option value="Hyderabad">Hyderabad</option>
            <option value="Bangalore">Bangalore</option>
          </select>
        </label>
        <label>Type
          <select id="editDiscountType">
            <option value="Percentage">Percentage</option>
            <option value="Flat Amount">Flat Amount</option>
          </select>
        </label>
        <label>Value<input id="editDiscountValue" type="text" placeholder="e.g. 25% or 499" /></label>
        <label>Start Date<input id="editStartDate" type="date" /></label>
        <label>End Date<input id="editEndDate" type="date" /></label>
        <label>BFD Type
          <select id="editBfdType">
            <option value="Normal">Normal</option>
            <option value="Event">Event</option>
          </select>
        </label>
        <label>Delete reason
          <input id="deleteReason" type="text" placeholder="Required only when deleting" />
        </label>
      </div>
      <p id="editHelp" class="muted"></p>
      <div class="modal-actions">
        <button id="deleteRecordButton" class="btn btn-danger" type="button">Delete</button>
        <button id="saveRecordButton" class="btn btn-primary" type="button">Save</button>
      </div>
    </form>
  </dialog>

  <!-- Toast -->
  <div id="toast" class="toast hidden"></div>

  <script type="module" src="./app.js"></script>
</body>
</html>
```


### 4.2 `styles.css`

```css
/* BFD Tool v4.1 — dark blue, single-screen UX */
:root {
  --bg: #06111f;
  --bg-elev: #0b1b30;
  --surface: #102541;
  --surface-2: #143056;
  --border: #1e3a5f;
  --border-strong: #2b4c7a;
  --text: #e6edf7;
  --text-muted: #8fa4c2;
  --primary: #3b82f6;
  --primary-hover: #2563eb;
  --primary-dim: #1d4ed8;
  --accent: #60a5fa;
  --danger: #ef4444;
  --danger-dim: #b91c1c;
  --success: #22c55e;
  --warning: #f59e0b;
  --radius: 10px;
  --radius-sm: 6px;
  --shadow: 0 6px 24px rgba(0, 0, 0, 0.35);
  --font: "Inter", -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
}

* { box-sizing: border-box; }
html, body { height: 100%; }
body {
  margin: 0;
  font-family: var(--font);
  color: var(--text);
  background:
    radial-gradient(1200px 700px at 20% -10%, rgba(59, 130, 246, 0.18), transparent 60%),
    radial-gradient(900px 600px at 90% 110%, rgba(96, 165, 250, 0.10), transparent 60%),
    var(--bg);
  font-size: 14px;
  line-height: 1.45;
  -webkit-font-smoothing: antialiased;
  overflow: hidden;
}

.hidden { display: none !important; }
.muted { color: var(--text-muted); font-size: 12px; }
code { background: var(--surface); padding: 1px 6px; border-radius: 4px; font-size: 12px; color: var(--accent); }

/* ===== Email Gate ===== */
.gate {
  position: fixed; inset: 0; display: flex; align-items: center; justify-content: center;
  padding: 16px; z-index: 50;
}
.gate-card {
  width: min(420px, 100%);
  background: linear-gradient(180deg, var(--surface) 0%, var(--bg-elev) 100%);
  border: 1px solid var(--border);
  border-radius: 16px;
  padding: 28px 28px 24px;
  box-shadow: var(--shadow);
}
.gate-brand { font-size: 12px; letter-spacing: 2px; color: var(--accent); font-weight: 600; text-transform: uppercase; }
.gate-card h1 { margin: 6px 0 4px; font-size: 28px; }
.gate-sub { color: var(--text-muted); margin: 0 0 20px; font-size: 13px; }
.gate-card label { display: block; font-size: 12px; color: var(--text-muted); margin-bottom: 6px; }
.gate-card input { width: 100%; margin-bottom: 14px; }
.gate-error { color: var(--danger); font-size: 12px; margin: 8px 0 0; }

/* ===== Layout ===== */
.app { display: grid; grid-template-rows: 56px auto 1fr; height: 100vh; }

.topbar {
  display: grid;
  grid-template-columns: 1fr auto 1fr;
  align-items: center;
  padding: 0 18px;
  background: rgba(11, 27, 48, 0.9);
  backdrop-filter: blur(10px);
  border-bottom: 1px solid var(--border);
  height: 56px;
}
.topbar-left { display: flex; align-items: center; gap: 10px; }
.brand-mark {
  width: 32px; height: 32px; border-radius: 8px;
  background: linear-gradient(135deg, var(--primary), var(--accent));
  display: grid; place-items: center;
  font-weight: 700; color: white; font-size: 13px;
}
.brand-title { font-weight: 600; font-size: 14px; }
.brand-sub { font-size: 11px; color: var(--text-muted); }

.tabs { display: flex; gap: 4px; background: var(--bg-elev); padding: 4px; border-radius: 10px; border: 1px solid var(--border); }
.tab {
  background: transparent; border: 0; color: var(--text-muted);
  padding: 6px 14px; border-radius: 7px; cursor: pointer; font-family: var(--font); font-size: 13px; font-weight: 500;
  transition: all 120ms ease;
}
.tab:hover { color: var(--text); }
.tab.active { background: var(--primary); color: white; }

.topbar-right { display: flex; align-items: center; gap: 8px; justify-self: end; }
.user-chip {
  background: var(--surface); border: 1px solid var(--border);
  padding: 5px 10px; border-radius: 6px; font-size: 12px; color: var(--text);
  max-width: 240px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
}

/* ===== Banner / Toast ===== */
.banner {
  padding: 10px 18px; font-size: 13px; border-bottom: 1px solid var(--border);
  background: var(--surface);
}
.banner.success { background: rgba(34, 197, 94, 0.12); color: #86efac; }
.banner.error { background: rgba(239, 68, 68, 0.12); color: #fca5a5; }
.banner.info { background: rgba(59, 130, 246, 0.12); color: var(--accent); }

.toast {
  position: fixed; bottom: 20px; right: 20px;
  background: var(--surface-2); border: 1px solid var(--border-strong);
  padding: 10px 14px; border-radius: 8px; font-size: 13px;
  box-shadow: var(--shadow); z-index: 60;
  transition: opacity 180ms, transform 180ms;
}

/* ===== Content area ===== */
.content { overflow: hidden; padding: 16px 18px; display: flex; flex-direction: column; min-height: 0; }

.panel { display: none; flex-direction: column; min-height: 0; height: 100%; }
.panel.active { display: flex; }

.panel-head {
  display: flex; justify-content: space-between; align-items: flex-end;
  margin-bottom: 12px; gap: 10px; flex-shrink: 0;
}
.panel-head h2 { margin: 0; font-size: 18px; font-weight: 600; }
.panel-sub { margin: 2px 0 0; color: var(--text-muted); font-size: 12px; }
.panel-actions-head { display: flex; gap: 8px; }

/* ===== Search row ===== */
.search-row {
  display: flex; gap: 8px; margin-bottom: 10px; flex-shrink: 0;
}
.search-row input, .search-row select { flex: 1; min-width: 0; }
.search-row button { flex: 0 0 auto; }

/* ===== Form controls ===== */
input[type="text"], input[type="email"], input[type="date"], input[type="number"], select {
  width: 100%; padding: 8px 10px;
  background: var(--bg-elev); color: var(--text);
  border: 1px solid var(--border); border-radius: var(--radius-sm);
  font-family: var(--font); font-size: 13px;
  transition: border-color 120ms;
}
input:focus, select:focus {
  outline: none; border-color: var(--primary);
  box-shadow: 0 0 0 3px rgba(59, 130, 246, 0.2);
}

/* ===== Buttons ===== */
.btn {
  font-family: var(--font); font-size: 13px; font-weight: 500;
  padding: 8px 14px; border-radius: var(--radius-sm);
  cursor: pointer; border: 1px solid transparent;
  transition: all 120ms;
}
.btn:disabled { opacity: 0.45; cursor: not-allowed; }
.btn-primary { background: var(--primary); color: white; }
.btn-primary:hover:not(:disabled) { background: var(--primary-hover); }
.btn-secondary { background: var(--surface); color: var(--text); border-color: var(--border-strong); }
.btn-secondary:hover:not(:disabled) { background: var(--surface-2); }
.btn-ghost { background: transparent; color: var(--text-muted); border-color: var(--border); }
.btn-ghost:hover:not(:disabled) { color: var(--text); border-color: var(--border-strong); }
.btn-danger { background: var(--danger); color: white; }
.btn-danger:hover:not(:disabled) { background: var(--danger-dim); }
.btn-block { width: 100%; padding: 10px; }

/* ===== Tables ===== */
.table-wrap {
  flex: 1 1 auto; min-height: 0; overflow: auto;
  border: 1px solid var(--border); border-radius: var(--radius);
  background: var(--bg-elev);
}
.data-table { width: 100%; border-collapse: collapse; font-size: 13px; }
.data-table thead th {
  position: sticky; top: 0; z-index: 1;
  background: var(--surface); color: var(--accent);
  text-align: left; font-weight: 600; font-size: 11px;
  padding: 8px 10px; text-transform: uppercase; letter-spacing: 0.5px;
  border-bottom: 1px solid var(--border);
}
.data-table tbody td {
  padding: 7px 10px; border-bottom: 1px solid rgba(30, 58, 95, 0.5);
  vertical-align: middle;
}
.data-table tbody tr:hover { background: rgba(59, 130, 246, 0.06); }
.data-table.compact tbody td { padding: 6px 10px; }
.data-table tbody td input, .data-table tbody td select {
  padding: 5px 8px; font-size: 12px;
}
.empty-cell { text-align: center; color: var(--text-muted); padding: 28px !important; font-style: italic; }

.badge {
  display: inline-block; padding: 2px 8px; font-size: 11px; border-radius: 999px; font-weight: 500;
}
.badge-active { background: rgba(34, 197, 94, 0.15); color: #86efac; }
.badge-upcoming { background: rgba(245, 158, 11, 0.15); color: #fcd34d; }
.badge-expired { background: rgba(148, 163, 184, 0.15); color: var(--text-muted); }
.badge-normal { background: rgba(59, 130, 246, 0.15); color: var(--accent); }
.badge-event { background: rgba(217, 70, 239, 0.15); color: #e879f9; }

.row-actions { display: flex; gap: 4px; justify-content: flex-end; }
.icon-btn {
  background: transparent; border: 1px solid var(--border);
  color: var(--text-muted); cursor: pointer;
  padding: 3px 8px; border-radius: 4px; font-size: 12px;
}
.icon-btn:hover { color: var(--text); border-color: var(--border-strong); }

/* ===== Upload zone ===== */
.upload-card {
  border: 2px dashed var(--border-strong); border-radius: var(--radius);
  padding: 32px 20px; text-align: center; cursor: pointer;
  background: var(--bg-elev); transition: all 120ms;
  margin-bottom: 12px;
}
.upload-card:hover, .upload-card.dragover { border-color: var(--primary); background: var(--surface); }
.upload-icon { font-size: 32px; color: var(--accent); margin-bottom: 6px; }
.upload-text { font-weight: 500; font-size: 14px; }
.upload-sub { color: var(--text-muted); font-size: 11px; margin-top: 4px; }
.upload-actions { display: flex; align-items: center; gap: 12px; }

/* ===== Pager ===== */
.pager {
  display: flex; align-items: center; justify-content: center; gap: 12px;
  margin-top: 10px; flex-shrink: 0;
}
.pager-label { color: var(--text-muted); font-size: 12px; }

/* ===== Modal ===== */
dialog.modal {
  background: transparent; border: 0; padding: 0; margin: auto;
  max-width: 560px; width: 90%;
}
dialog.modal::backdrop { background: rgba(6, 17, 31, 0.7); backdrop-filter: blur(4px); }
.modal-card {
  background: linear-gradient(180deg, var(--surface) 0%, var(--bg-elev) 100%);
  border: 1px solid var(--border-strong);
  border-radius: 14px; padding: 20px;
  box-shadow: var(--shadow); color: var(--text);
}
.modal-head { display: flex; justify-content: space-between; align-items: center; margin-bottom: 16px; }
.modal-eyebrow { color: var(--accent); font-size: 11px; text-transform: uppercase; letter-spacing: 1.5px; font-weight: 600; }
.modal-head h3 { margin: 4px 0 0; font-size: 20px; }
.icon-button {
  background: transparent; border: 0; color: var(--text-muted);
  font-size: 22px; cursor: pointer; padding: 0 6px; line-height: 1;
}
.icon-button:hover { color: var(--text); }
.modal-grid { display: grid; grid-template-columns: 1fr 1fr; gap: 12px; }
.modal-grid label { font-size: 12px; color: var(--text-muted); display: block; }
.modal-grid label input, .modal-grid label select { margin-top: 4px; }
.modal-actions { display: flex; justify-content: flex-end; gap: 8px; margin-top: 16px; }

/* ===== Responsive ===== */
@media (max-width: 960px) {
  .topbar { grid-template-columns: auto 1fr auto; gap: 10px; }
  .brand-text { display: none; }
  .tabs { overflow-x: auto; }
  .modal-grid { grid-template-columns: 1fr; }
}
```


### 4.3 `config.js`

```js
// BFD Tool v4.4 — Supabase client config
export const APP_NAME = "Brand Discount Tool-FC";
export const APP_VERSION = "4.4";
export const ALLOWED_EMAIL_DOMAIN = "firstclub.co.in";
export const SUPER_ADMIN = "malam@firstclub.co.in";

// Supabase project: zoloimrouvalyobzoeia
export const SUPABASE_URL = "https://zoloimrouvalyobzoeia.supabase.co";
export const SUPABASE_ANON_KEY = "sb_publishable__t09BgyMJWz8CqDBnelllg_T8yPVzPf";
```


### 4.4 `app.js`

```js
// BFD Tool v4.1 — Frontend logic
// Local-only email capture (localStorage), Supabase RPC-powered backend

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
import {
  APP_VERSION,
  ALLOWED_EMAIL_DOMAIN,
  SUPER_ADMIN,
  SUPABASE_URL,
  SUPABASE_ANON_KEY,
} from "./config.js";

const supabase = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
  auth: { persistSession: false },
});

const LS_EMAIL_KEY = "bfd.user.email";
const PAGE_SIZE = 50;

const state = {
  email: null,
  isAdmin: false,
  adminPage: 1,
  adminRows: [],
  adminTotal: 0,
  editRecord: null,
  lastRejected: [], // v4.4: cached from the last bfd_bulk_create for CSV download
};

document.addEventListener("DOMContentLoaded", init);

async function init() {
  bindGate();
  bindApp();
  addManualRow();

  const saved = localStorage.getItem(LS_EMAIL_KEY);
  if (saved && isValidEmail(saved)) {
    await signInWithEmail(saved, true);
  } else {
    showGate();
  }
}

// ============================================================
// Email gate
// ============================================================
function bindGate() {
  $("#gateForm").addEventListener("submit", async (e) => {
    e.preventDefault();
    const email = $("#gateEmail").value.trim().toLowerCase();
    const err = $("#gateError");
    if (!isValidEmail(email)) {
      err.textContent = `Only @${ALLOWED_EMAIL_DOMAIN} emails are allowed.`;
      err.classList.remove("hidden");
      return;
    }
    err.classList.add("hidden");
    await signInWithEmail(email, false);
  });
}

function isValidEmail(email) {
  if (!email || typeof email !== "string") return false;
  const parts = email.toLowerCase().split("@");
  if (parts.length !== 2) return false;
  return parts[1] === ALLOWED_EMAIL_DOMAIN;
}

async function signInWithEmail(email, silent) {
  try {
    const { data, error } = await supabase.rpc("bfd_identify_user", { p_email: email });
    if (error) throw error;
    state.email = email;
    state.isAdmin = !!data?.is_admin;
    localStorage.setItem(LS_EMAIL_KEY, email);
    showApp();
  } catch (err) {
    console.error("signIn failed", err);
    if (!silent) showGateError(err.message || "Failed to sign in.");
    else showGate();
  }
}

function showGateError(msg) {
  const err = $("#gateError");
  err.textContent = msg;
  err.classList.remove("hidden");
}

function showGate() {
  $("#gate").classList.remove("hidden");
  $("#app").classList.add("hidden");
}

function showApp() {
  $("#gate").classList.add("hidden");
  $("#app").classList.remove("hidden");
  $("#userChip").textContent = state.email + (state.isAdmin ? "  ·  admin" : "");
  $$(".admin-only").forEach((el) => el.classList.toggle("hidden", !state.isAdmin));
  switchTab("manual");
}

// ============================================================
// App wiring
// ============================================================
function bindApp() {
  $("#signOutButton").addEventListener("click", () => {
    localStorage.removeItem(LS_EMAIL_KEY);
    state.email = null;
    state.isAdmin = false;
    showGate();
  });

  $$("#tabs .tab").forEach((btn) => {
    btn.addEventListener("click", () => switchTab(btn.dataset.tab));
  });

  $("#addRowButton").addEventListener("click", () => addManualRow());
  $("#submitManualButton").addEventListener("click", submitManualEntries);

  const dropZone = $("#dropZone");
  const csvInput = $("#csvFile");
  dropZone.addEventListener("click", () => csvInput.click());
  dropZone.addEventListener("dragover", (e) => { e.preventDefault(); dropZone.classList.add("dragover"); });
  dropZone.addEventListener("dragleave", () => dropZone.classList.remove("dragover"));
  dropZone.addEventListener("drop", (e) => {
    e.preventDefault(); dropZone.classList.remove("dragover");
    if (e.dataTransfer.files && e.dataTransfer.files[0]) {
      csvInput.files = e.dataTransfer.files;
      onCsvSelected();
    }
  });
  csvInput.addEventListener("change", onCsvSelected);
  $("#uploadCsvButton").addEventListener("click", processCsvUpload);
  $("#downloadTemplateButton").addEventListener("click", downloadTemplate);

  $("#manageSearchButton").addEventListener("click", runManageSearch);
  $("#manageClearButton").addEventListener("click", () => {
    $("#manageSearch").value = "";
    renderManage([]);
  });
  $("#manageSearch").addEventListener("keyup", (e) => { if (e.key === "Enter") runManageSearch(); });

  $("#refreshAdminButton").addEventListener("click", () => loadAdminPage(state.adminPage));
  $("#prevAdminPage").addEventListener("click", () => loadAdminPage(Math.max(1, state.adminPage - 1)));
  $("#nextAdminPage").addEventListener("click", () => loadAdminPage(state.adminPage + 1));
  $("#adminFilter").addEventListener("input", renderAdminTable);
  $("#adminStatusFilter").addEventListener("change", renderAdminTable);

  $("#addAdminButton").addEventListener("click", addAdmin);

  $("#saveRecordButton").addEventListener("click", saveEdit);
  $("#deleteRecordButton").addEventListener("click", deleteEdit);
}

function switchTab(tab) {
  $$("#tabs .tab").forEach((el) => el.classList.toggle("active", el.dataset.tab === tab));
  $$(".panel").forEach((el) => el.classList.toggle("active", el.dataset.panel === tab));
  if (tab === "admin" && state.isAdmin) loadAdminPage(1);
  if (tab === "settings" && state.isAdmin) loadAdminList();
}

// ============================================================
// Banner / toast
// ============================================================
function banner(msg, kind = "info") {
  const el = $("#banner");
  el.className = "banner " + kind;
  el.textContent = msg;
  el.classList.remove("hidden");
  clearTimeout(banner._t);
  banner._t = setTimeout(() => el.classList.add("hidden"), 6000);
}

function toast(msg) {
  const el = $("#toast");
  el.textContent = msg;
  el.classList.remove("hidden");
  clearTimeout(toast._t);
  toast._t = setTimeout(() => el.classList.add("hidden"), 3000);
}

// ============================================================
// Manual entry
// ============================================================
function addManualRow(prefill = {}) {
  const tbody = $("#manualRows");
  const tr = document.createElement("tr");
  tr.innerHTML = `
    <td><input type="text" data-k="product_id" value="${esc(prefill.product_id || "")}" required /></td>
    <td><input type="text" data-k="sku" value="${esc(prefill.sku || "")}" required /></td>
    <td>
      <select data-k="location" required>
        <option value="All Location"${(prefill.location || "All Location") === "All Location" ? " selected" : ""}>All Location</option>
        <option value="Hyderabad"${prefill.location === "Hyderabad" ? " selected" : ""}>Hyderabad</option>
        <option value="Bangalore"${prefill.location === "Bangalore" ? " selected" : ""}>Bangalore</option>
      </select>
    </td>
    <td>
      <select data-k="discount_type">
        <option value="Percentage">Percentage</option>
        <option value="Flat Amount">Flat Amount</option>
      </select>
    </td>
    <td><input type="text" data-k="discount_value" placeholder="25% or 499" /></td>
    <td><input type="date" data-k="start_date" /></td>
    <td><input type="date" data-k="end_date" /></td>
    <td>
      <select data-k="bfd_type">
        <option value="Normal">Normal</option>
        <option value="Event">Event</option>
      </select>
    </td>
    <td><button class="icon-btn" type="button" data-action="remove">×</button></td>
  `;
  tr.querySelector('[data-action="remove"]').addEventListener("click", () => tr.remove());
  tbody.appendChild(tr);
}

function readManualRows() {
  const rows = [];
  $$("#manualRows tr").forEach((tr) => {
    const row = {};
    tr.querySelectorAll("[data-k]").forEach((el) => {
      row[el.dataset.k] = el.value.trim();
    });
    if (row.product_id || row.discount_value || row.start_date) rows.push(row);
  });
  return rows;
}

async function submitManualEntries() {
  const rows = readManualRows();
  if (rows.length === 0) return banner("Add at least one row.", "error");
  // v4.3: SKU mandatory — reject the whole submit if any row is missing it.
  const missingSkuAt = rows.findIndex((r) => !r.sku || !r.sku.trim());
  if (missingSkuAt >= 0) {
    return banner(`SKU is required (row ${missingSkuAt + 1} is missing a SKU).`, "error");
  }
  // v4.4: Location mandatory and must be one of the three allowed values.
  const badLocAt = rows.findIndex(
    (r) => !["All Location", "Hyderabad", "Bangalore"].includes((r.location || "").trim())
  );
  if (badLocAt >= 0) {
    return banner(
      `Location is required on row ${badLocAt + 1} (must be All Location, Hyderabad, or Bangalore).`,
      "error"
    );
  }
  const { data, error } = await supabase.rpc("bfd_bulk_create", {
    p_email: state.email,
    p_rows: rows,
  });
  if (error) return banner(error.message, "error");
  const summary = data || {};
  handleBulkSummary(summary, "manual-entries");
  if ((summary.created || 0) > 0) {
    $("#manualRows").innerHTML = "";
    addManualRow();
  }
}

// ============================================================
// CSV Upload
// ============================================================
function onCsvSelected() {
  const f = $("#csvFile").files[0];
  if (!f) return;
  $("#csvFileName").textContent = f.name;
  $("#uploadCsvButton").disabled = false;
}

async function processCsvUpload() {
  const f = $("#csvFile").files[0];
  if (!f) return;
  const text = await f.text();
  const rows = parseCsv(text);
  if (!rows.length) return banner("CSV had no valid rows.", "error");
  const { data, error } = await supabase.rpc("bfd_bulk_create", {
    p_email: state.email,
    p_rows: rows,
  });
  if (error) return banner(error.message, "error");
  handleBulkSummary(data || {}, "csv-upload");
  $("#csvFile").value = "";
  $("#csvFileName").textContent = "No file selected";
  $("#uploadCsvButton").disabled = true;
}

function parseCsv(text) {
  const lines = text.split(/\r?\n/).filter((l) => l.trim() && !l.trim().startsWith("#"));
  if (lines.length === 0) return [];
  const header = splitCsvLine(lines[0]).map(normalizeHeader);
  const idx = {
    product_id: findIdx(header, ["product_id", "product id", "product", "pid"]),
    sku: findIdx(header, ["sku"]),
    location: findIdx(header, ["location", "loc", "city"]),
    discount_type: findIdx(header, ["discount_type", "discount type", "type"]),
    discount_value: findIdx(header, ["discount_value", "discount value", "value"]),
    start_date: findIdx(header, ["start_date", "start date", "start"]),
    end_date: findIdx(header, ["end_date", "end date", "end"]),
    bfd_type: findIdx(header, ["bfd_type", "bfd type"]),
  };
  const rows = [];
  for (let i = 1; i < lines.length; i++) {
    const parts = splitCsvLine(lines[i]);
    const row = {
      product_id: parts[idx.product_id] || "",
      sku: idx.sku >= 0 ? parts[idx.sku] || "" : "",
      location: idx.location >= 0 ? parts[idx.location] || "" : "",
      discount_type: parts[idx.discount_type] || "",
      discount_value: parts[idx.discount_value] || "",
      start_date: parts[idx.start_date] || "",
      end_date: parts[idx.end_date] || "",
      bfd_type: idx.bfd_type >= 0 ? parts[idx.bfd_type] || "Normal" : "Normal",
    };
    // v4.3/v4.4: product_id, sku, and location are all required.
    // Rows missing any of them are still pushed so the server can
    // reject them with a reason (keeps the rejected-rows CSV useful).
    if (row.product_id || row.sku || row.location || row.discount_value) {
      rows.push(row);
    }
  }
  return rows;
}

function splitCsvLine(line) {
  const out = [];
  let cur = "";
  let inQ = false;
  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (inQ) {
      if (ch === '"' && line[i + 1] === '"') { cur += '"'; i++; }
      else if (ch === '"') inQ = false;
      else cur += ch;
    } else {
      if (ch === ",") { out.push(cur); cur = ""; }
      else if (ch === '"') inQ = true;
      else cur += ch;
    }
  }
  out.push(cur);
  return out.map((s) => s.trim());
}

function normalizeHeader(h) { return (h || "").trim().toLowerCase(); }
function findIdx(arr, candidates) {
  for (const c of candidates) { const i = arr.indexOf(c); if (i >= 0) return i; }
  return -1;
}

// ============================================================
// Bulk-create summary + rejected-rows CSV download (v4.4)
// ============================================================
/**
 * Surface a summary banner after bfd_bulk_create. If any rows were
 * rejected, also expose a one-click "Download rejected rows CSV"
 * that includes the original row fields + reason + conflict_bfd_id
 * (filled in when the rejection was an overlap with an existing BFD).
 */
function handleBulkSummary(summary, sourceLabel) {
  const created = summary.created || 0;
  const split = summary.split || 0;
  const rejected = summary.rejected || 0;
  const rejectedRows = Array.isArray(summary.rejected_rows) ? summary.rejected_rows : [];

  const preview = (summary.errors || []).slice(0, 3).join("; ");
  banner(
    `${sourceLabel === "csv-upload" ? "CSV" : "Submitted"}: ${created} created · ${split} split · ${rejected} rejected${preview ? " — " + preview : ""}`,
    rejected ? "error" : "success"
  );

  if (rejected > 0 && rejectedRows.length) {
    state.lastRejected = rejectedRows;
    ensureRejectedDownloadButton(sourceLabel);
  } else {
    removeRejectedDownloadButton();
  }
}

function ensureRejectedDownloadButton(/* sourceLabel */) {
  // Render a "Download rejected rows (CSV)" button in a dedicated slot
  // right below the banner. Using a sibling (not a banner child) keeps
  // the button alive even when banner() later rewrites its textContent.
  const banner = $("#banner");
  if (!banner || !banner.parentNode) return;
  let slot = document.getElementById("rejectedSlot");
  if (!slot) {
    slot = document.createElement("div");
    slot.id = "rejectedSlot";
    slot.style.margin = "8px 24px 0";
    banner.parentNode.insertBefore(slot, banner.nextSibling);
  }
  slot.innerHTML = "";
  const count = (state.lastRejected || []).length;
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "btn btn-secondary";
  btn.textContent = `Download rejected rows (${count}) as CSV`;
  btn.addEventListener("click", downloadRejectedCsv);
  slot.appendChild(btn);
}

function removeRejectedDownloadButton() {
  const slot = document.getElementById("rejectedSlot");
  if (slot) slot.remove();
}

function downloadRejectedCsv() {
  const rows = state.lastRejected || [];
  if (!rows.length) return banner("No rejected rows to download.", "error");
  const headers = [
    "row_index",
    "product_id",
    "sku",
    "location",
    "discount_type",
    "discount_value",
    "start_date",
    "end_date",
    "bfd_type",
    "conflict_bfd_id",
    "reason",
  ];
  const csvLines = [headers.join(",")];
  for (const r of rows) {
    const src = r.row || {};
    csvLines.push(
      [
        r.index ?? "",
        src.product_id ?? "",
        src.sku ?? "",
        src.location ?? "",
        src.discount_type ?? "",
        src.discount_value ?? "",
        src.start_date ?? "",
        src.end_date ?? "",
        src.bfd_type ?? "",
        r.conflict_bfd_id ?? "",
        r.reason ?? "",
      ]
        .map(csvCell)
        .join(",")
    );
  }
  const blob = new Blob([csvLines.join("\n")], { type: "text/csv" });
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  const stamp = new Date().toISOString().slice(0, 19).replace(/[:T]/g, "-");
  a.href = url;
  a.download = `bfd_rejected_${stamp}.csv`;
  a.click();
  URL.revokeObjectURL(url);
}

function csvCell(v) {
  const s = v == null ? "" : String(v);
  // Quote if it contains comma, quote, or newline.
  if (/[",\n\r]/.test(s)) return `"${s.replace(/"/g, '""')}"`;
  return s;
}

function downloadTemplate() {
  const csv = [
    "# BFD Tool CSV template. Lines starting with # are ignored.",
    "# product_id, sku, location are all required.",
    "# location must be one of: All Location, Hyderabad, Bangalore.",
    "product_id,sku,location,discount_type,discount_value,start_date,end_date,bfd_type",
    "P-1001,SKU-A,All Location,Percentage,25%,2026-05-01,2026-05-15,Normal",
    "P-1002,SKU-B,Hyderabad,Flat Amount,499,2026-05-10,2026-05-20,Event",
    "P-1003,SKU-C,Bangalore,Percentage,15%,2026-06-01,2026-06-07,Normal",
  ].join("\n");
  const blob = new Blob([csv], { type: "text/csv" });
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url; a.download = "bfd_template.csv"; a.click();
  URL.revokeObjectURL(url);
}

// ============================================================
// Manage (search / edit / delete)
// ============================================================
async function runManageSearch() {
  const q = $("#manageSearch").value.trim();
  if (!q) return;
  const { data, error } = await supabase.rpc("bfd_search", { p_email: state.email, p_query: q });
  if (error) return banner(error.message, "error");
  renderManage(data || []);
}

function renderManage(rows) {
  const tbody = $("#manageTableBody");
  if (!rows.length) {
    tbody.innerHTML = `<tr><td colspan="10" class="empty-cell">No records found.</td></tr>`;
    return;
  }
  tbody.innerHTML = rows.map((r) => rowHtml(r, false)).join("");
  bindRowActions(tbody, rows);
}

function rowHtml(r, showUploader) {
  const status = r.status || "Expired";
  const type = r.bfd_type || "Normal";
  const canEdit = status !== "Expired" || state.isAdmin;
  return `<tr>
    <td><strong>${esc(r.bfd_id)}</strong></td>
    <td>${esc(r.product_id)}</td>
    <td>${esc(r.sku || "")}</td>
    <td>${esc(r.location || "")}</td>
    <td>${esc(formatDiscount(r))}</td>
    <td>${esc(fmtDate(r.start_date))}</td>
    <td>${esc(fmtDate(r.end_date))}</td>
    <td><span class="badge badge-${type.toLowerCase()}">${esc(type)}</span></td>
    <td><span class="badge badge-${status.toLowerCase()}">${esc(status)}</span></td>
    ${showUploader ? `<td>${esc(r.uploaded_by || "")}</td>` : ""}
    <td class="row-actions">
      <button class="icon-btn" data-a="edit" data-id="${esc(r.bfd_id)}" ${canEdit ? "" : "disabled"}>Edit</button>
      <button class="icon-btn" data-a="delete" data-id="${esc(r.bfd_id)}" ${canEdit ? "" : "disabled"}>Del</button>
    </td>
  </tr>`;
}

function bindRowActions(tbody, rows) {
  tbody.querySelectorAll("[data-a]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const id = btn.dataset.id;
      const rec = rows.find((r) => r.bfd_id === id);
      if (!rec) return;
      if (btn.dataset.a === "edit") openEdit(rec, false);
      else openEdit(rec, true);
    });
  });
}

function formatDiscount(r) {
  if (r.discount_type === "Percentage") return `${r.discount_value}`.includes("%") ? r.discount_value : r.discount_value + "%";
  return "₹" + (r.discount_value || "");
}

function fmtDate(d) {
  if (!d) return "";
  const dt = typeof d === "string" ? d.slice(0, 10) : new Date(d).toISOString().slice(0, 10);
  const parts = dt.split("-");
  if (parts.length !== 3) return dt;
  return `${parts[2]}-${parts[1]}-${parts[0]}`;
}

// ============================================================
// Edit / Delete modal
// ============================================================
function openEdit(rec, focusDelete) {
  state.editRecord = rec;
  $("#editTitle").textContent = rec.bfd_id;
  $("#editProductId").value = rec.product_id || "";
  $("#editSku").value = rec.sku || "";
  $("#editLocation").value = ["All Location", "Hyderabad", "Bangalore"].includes(rec.location)
    ? rec.location
    : "All Location";
  $("#editDiscountType").value = rec.discount_type || "Percentage";
  $("#editDiscountValue").value = stripPct(rec.discount_value);
  $("#editStartDate").value = toInputDate(rec.start_date);
  $("#editEndDate").value = toInputDate(rec.end_date);
  $("#editBfdType").value = rec.bfd_type || "Normal";
  $("#deleteReason").value = "";

  const status = rec.status || "Expired";
  const canEditAll = status === "Upcoming" || state.isAdmin;
  const canEditEnd = status === "Active" || state.isAdmin;

  ["editProductId", "editSku", "editLocation", "editDiscountType", "editDiscountValue", "editStartDate", "editBfdType"].forEach((id) => {
    $("#" + id).disabled = !canEditAll;
  });
  $("#editEndDate").disabled = !(canEditAll || canEditEnd);

  $("#editHelp").textContent = canEditAll
    ? "Upcoming BFD — all fields editable."
    : canEditEnd
    ? "Active BFD — only End Date can be changed."
    : "Expired BFD — read only.";

  $("#saveRecordButton").disabled = status === "Expired" && !state.isAdmin;
  $("#deleteRecordButton").disabled = status === "Expired" && !state.isAdmin;

  $("#editDialog").showModal();
  if (focusDelete) setTimeout(() => $("#deleteReason").focus(), 50);
}

async function saveEdit() {
  const r = state.editRecord;
  const sku = $("#editSku").value.trim();
  const location = $("#editLocation").value;
  // v4.3: SKU is mandatory on every edit path.
  if (!sku) return banner("SKU is required.", "error");
  // v4.4: Location mandatory and must be one of the three allowed values.
  if (!["All Location", "Hyderabad", "Bangalore"].includes(location)) {
    return banner("Location is required (All Location, Hyderabad, or Bangalore).", "error");
  }
  const payload = {
    p_email: state.email,
    p_bfd_id: r.bfd_id,
    p_product_id: $("#editProductId").value.trim(),
    p_sku: sku,
    p_discount_type: $("#editDiscountType").value,
    p_discount_value: $("#editDiscountValue").value.trim(),
    p_start_date: $("#editStartDate").value,
    p_end_date: $("#editEndDate").value,
    p_bfd_type: $("#editBfdType").value,
    p_location: location,
  };
  const { error } = await supabase.rpc("bfd_edit", payload);
  if (error) return banner(error.message, "error");
  $("#editDialog").close();
  banner(`Saved ${r.bfd_id}.`, "success");
  runManageSearch();
  if (state.isAdmin) loadAdminPage(state.adminPage);
}

async function deleteEdit() {
  const r = state.editRecord;
  const reason = $("#deleteReason").value.trim();
  if (!reason) return banner("Please enter a delete reason.", "error");
  const { error } = await supabase.rpc("bfd_delete", {
    p_email: state.email,
    p_bfd_id: r.bfd_id,
    p_reason: reason,
  });
  if (error) return banner(error.message, "error");
  $("#editDialog").close();
  banner(`Deleted ${r.bfd_id}.`, "success");
  runManageSearch();
  if (state.isAdmin) loadAdminPage(state.adminPage);
}

// ============================================================
// Admin panel
// ============================================================
async function loadAdminPage(page) {
  state.adminPage = page;
  const { data, error } = await supabase.rpc("bfd_admin_list", {
    p_email: state.email,
    p_page: page,
    p_page_size: PAGE_SIZE,
  });
  if (error) return banner(error.message, "error");
  state.adminRows = data?.rows || [];
  state.adminTotal = data?.total || 0;
  $("#adminPagerLabel").textContent = `Page ${page} of ${Math.max(1, Math.ceil(state.adminTotal / PAGE_SIZE))} · ${state.adminTotal} records`;
  renderAdminTable();
}

function renderAdminTable() {
  const q = $("#adminFilter").value.trim().toLowerCase();
  const stFilter = $("#adminStatusFilter").value;
  const tbody = $("#adminTableBody");
  const filtered = state.adminRows.filter((r) => {
    if (stFilter && r.status !== stFilter) return false;
    if (!q) return true;
    const blob = `${r.bfd_id} ${r.product_id} ${r.sku} ${r.uploaded_by}`.toLowerCase();
    return blob.includes(q);
  });
  if (!filtered.length) {
    tbody.innerHTML = `<tr><td colspan="10" class="empty-cell">No records on this page match.</td></tr>`;
    return;
  }
  tbody.innerHTML = filtered.map((r) => rowHtml(r, true)).join("");
  bindRowActions(tbody, filtered);
}

// ============================================================
// Admin settings
// ============================================================
async function loadAdminList() {
  const { data, error } = await supabase.rpc("bfd_admin_users_list", { p_email: state.email });
  if (error) return banner(error.message, "error");
  const tbody = $("#adminListBody");
  if (!data?.length) {
    tbody.innerHTML = `<tr><td colspan="4" class="empty-cell">No admins configured.</td></tr>`;
    return;
  }
  tbody.innerHTML = data.map((a) => {
    const isSuper = a.email === SUPER_ADMIN;
    return `<tr>
      <td>${esc(a.email)}${isSuper ? ' <span class="badge badge-normal">super</span>' : ""}</td>
      <td>${esc(a.added_by || "")}</td>
      <td>${esc(fmtDate(a.added_on))}</td>
      <td class="row-actions">
        <button class="icon-btn" data-a="rm" data-email="${esc(a.email)}" ${isSuper ? "disabled" : ""}>Remove</button>
      </td>
    </tr>`;
  }).join("");
  tbody.querySelectorAll("[data-a='rm']").forEach((btn) => {
    btn.addEventListener("click", () => removeAdmin(btn.dataset.email));
  });
}

async function addAdmin() {
  const email = $("#newAdminEmail").value.trim().toLowerCase();
  if (!isValidEmail(email)) return banner("Only @" + ALLOWED_EMAIL_DOMAIN + " emails.", "error");
  const { error } = await supabase.rpc("bfd_admin_add", { p_email: state.email, p_new_admin: email });
  if (error) return banner(error.message, "error");
  $("#newAdminEmail").value = "";
  banner(`Added admin ${email}.`, "success");
  loadAdminList();
}

async function removeAdmin(email) {
  if (!confirm(`Remove admin ${email}?`)) return;
  const { error } = await supabase.rpc("bfd_admin_remove", { p_email: state.email, p_target: email });
  if (error) return banner(error.message, "error");
  banner(`Removed admin ${email}.`, "success");
  loadAdminList();
}

// ============================================================
// Utils
// ============================================================
function $(s) { return document.querySelector(s); }
function $$(s) { return Array.from(document.querySelectorAll(s)); }
function esc(s) { return String(s == null ? "" : s).replace(/[&<>"']/g, (c) => ({"&":"&amp;","<":"&lt;",">":"&gt;","\"":"&quot;","'":"&#39;"}[c])); }
function stripPct(v) { return String(v || "").replace(/%\s*$/, ""); }
function toInputDate(d) {
  if (!d) return "";
  if (typeof d === "string") return d.slice(0, 10);
  try { return new Date(d).toISOString().slice(0, 10); } catch { return ""; }
}
```


### 4.5 `vercel.json`

```json
{
  "$schema": "https://openapi.vercel.sh/vercel.json",
  "cleanUrls": true,
  "trailingSlash": false,
  "headers": [
    {
      "source": "/(.*)",
      "headers": [
        {
          "key": "X-Content-Type-Options",
          "value": "nosniff"
        },
        {
          "key": "Referrer-Policy",
          "value": "strict-origin-when-cross-origin"
        }
      ]
    }
  ]
}
```


### 4.6 `package.json`

```json
{"name":"bfd-tool-deploy","private":true,"version":"4.1.0","dependencies":{"supabase":"^2.92.1","vercel":"^51.6.1"}}
```


## 5. Google Apps Script (bound to the master sheet)


This script is **bound** to the master sheet. It is not deployed by the Vercel or Supabase CLIs; edits are made in the Apps Script editor. The local `apps-script/Code.gs` is a record of the live code; Drive is the source of truth.

If the bound project is ever lost, re-bootstrap it:
1. Open the master sheet → **Extensions → Apps Script**.
2. Paste `apps-script/Code.gs` into `Code.gs` and save.
3. Reload the sheet. A **BFD Sync** menu appears.
4. Menu → **Set up tabs**.
5. Menu → **Install 5-min trigger**.

The script exposes three user-callable functions via the menu and one trigger handler (`syncFromSupabase`). It never writes back to Supabase — it is a read-only mirror.

### 5.1 `apps-script/Code.gs`

```javascript
/**
 * BFD Tool v4.5 — Google Apps Script sync
 * --------------------------------------------------------
 * Bound to the "BFD Tool v4.1 - Master" Google Sheet.
 * Script ID: 10nEwNEadeouYRABXLd6-Z95DRMX9RgJXudEO7veGKR-6xH91dU_jTJGI
 *
 * Pulls bfd_export_all() from Supabase on a 5-minute trigger
 * and mirrors three tabs: Discounts, BFD Deleted, Admins.
 *
 * Entry points:
 *   - setup()            : create/refresh the three tabs.
 *   - syncFromSupabase() : pull + rewrite tabs (used by trigger).
 *   - installTrigger()   : install the 5-minute time-based trigger.
 *   - onOpen()           : attach "BFD Sync" menu to the sheet.
 *
 * SECURITY: the admin email + anon key are embedded. Do not share
 * this Apps Script file outside FirstClub.
 */

// ============ CONFIG ============
var SUPABASE_URL  = 'https://zoloimrouvalyobzoeia.supabase.co';
var SUPABASE_ANON = 'sb_publishable__t09BgyMJWz8CqDBnelllg_T8yPVzPf';
var ADMIN_EMAIL   = 'malam@firstclub.co.in';

var TAB_DISCOUNTS = 'Discounts';
var TAB_DELETED   = 'BFD Deleted';
var TAB_ADMINS    = 'Admins';

var HEADERS_DISCOUNTS = [
  'BFD ID','Timestamp','Uploaded By','Product ID','SKU',
  'Discount Type','Discount Value','Start Date','End Date',
  'BFD Type','Parent BFD ID','Status','Modified By','Modified On','Location'
];
var HEADERS_DELETED = [
  'BFD ID','Timestamp','Uploaded By','Product ID','SKU',
  'Discount Type','Discount Value','Start Date','End Date',
  'BFD Type','Parent BFD ID','Original Status',
  'Deleted By','Deleted On','Delete Reason','Location'
];
var HEADERS_ADMINS = ['Email','Added By','Added On'];

// ============ SETUP ============
function setup() {
  var ss = SpreadsheetApp.getActive();
  ensureTab_(ss, TAB_DISCOUNTS, HEADERS_DISCOUNTS);
  ensureTab_(ss, TAB_DELETED,   HEADERS_DELETED);
  ensureTab_(ss, TAB_ADMINS,    HEADERS_ADMINS);
  SpreadsheetApp.getUi().alert('Tabs created. Run installTrigger() to start 5-minute sync.');
}

function ensureTab_(ss, name, headers) {
  var sh = ss.getSheetByName(name);
  if (!sh) sh = ss.insertSheet(name);
  sh.clear();
  sh.getRange(1, 1, 1, headers.length).setValues([headers])
    .setBackground('#0b1b30').setFontColor('#ffffff').setFontWeight('bold');
  sh.setFrozenRows(1);
  return sh;
}

// ============ SYNC ============
function syncFromSupabase() {
  var payload = rpc_('bfd_export_all', {});
  var ss = SpreadsheetApp.getActive();
  writeSheet_(ss, TAB_DISCOUNTS, HEADERS_DISCOUNTS, (payload.discounts || []).map(mapDiscount_));
  writeSheet_(ss, TAB_DELETED,   HEADERS_DELETED,   (payload.deleted   || []).map(mapDeleted_));
  writeSheet_(ss, TAB_ADMINS,    HEADERS_ADMINS,    (payload.admins    || []).map(mapAdmin_));
}

function mapDiscount_(r) {
  return [
    r.bfd_id, fmtTs_(r.timestamp), r.uploaded_by, r.product_id, r.sku || '',
    r.discount_type, r.discount_value, fmtDate_(r.start_date), fmtDate_(r.end_date),
    r.bfd_type, r.parent_bfd_id || '', r.status,
    r.modified_by || '', fmtTs_(r.modified_on),
    r.location || 'All Location'
  ];
}
function mapDeleted_(r) {
  return [
    r.bfd_id, fmtTs_(r.timestamp), r.uploaded_by, r.product_id, r.sku || '',
    r.discount_type, r.discount_value, fmtDate_(r.start_date), fmtDate_(r.end_date),
    r.bfd_type, r.parent_bfd_id || '', r.original_status,
    r.deleted_by, fmtTs_(r.deleted_on), r.delete_reason,
    r.location || 'All Location'
  ];
}
function mapAdmin_(r) { return [r.email, r.added_by || '', fmtTs_(r.added_on)]; }

function writeSheet_(ss, name, headers, rows) {
  var sh = ss.getSheetByName(name);
  if (!sh) sh = ensureTab_(ss, name, headers);
  sh.clearContents();
  sh.getRange(1, 1, 1, headers.length).setValues([headers])
    .setBackground('#0b1b30').setFontColor('#ffffff').setFontWeight('bold');
  if (rows.length) {
    sh.getRange(2, 1, rows.length, headers.length).setValues(rows);
  }
}

// ============ TRIGGER ============
function installTrigger() {
  var triggers = ScriptApp.getProjectTriggers();
  triggers.forEach(function (t) {
    if (t.getHandlerFunction() === 'syncFromSupabase') ScriptApp.deleteTrigger(t);
  });
  ScriptApp.newTrigger('syncFromSupabase').timeBased().everyMinutes(5).create();
  SpreadsheetApp.getUi().alert('5-minute sync trigger installed.');
}

// ============ HELPERS ============
function rpc_(fn, body) {
  var res = UrlFetchApp.fetch(SUPABASE_URL + '/rest/v1/rpc/' + fn, {
    method: 'post',
    contentType: 'application/json',
    headers: {
      'apikey': SUPABASE_ANON,
      'Authorization': 'Bearer ' + SUPABASE_ANON,
      'Content-Profile': 'public'
    },
    payload: JSON.stringify(body || {}),
    muteHttpExceptions: true
  });
  var code = res.getResponseCode();
  var text = res.getContentText();
  if (code >= 300) throw new Error('Supabase RPC ' + fn + ' ' + code + ': ' + text);
  try { return JSON.parse(text); } catch (e) { return text; }
}

function fmtDate_(v) {
  if (!v) return '';
  var s = String(v).substring(0, 10);
  var m = s.match(/^(\d{4})-(\d{2})-(\d{2})$/);
  return m ? (m[3] + '-' + m[2] + '-' + m[1]) : s;
}
function fmtTs_(v) {
  if (!v) return '';
  try { return Utilities.formatDate(new Date(v), Session.getScriptTimeZone(), 'yyyy-MM-dd HH:mm'); } catch (e) { return String(v); }
}

// ============ MENU ============
function onOpen() {
  SpreadsheetApp.getUi()
    .createMenu('BFD Sync')
    .addItem('Set up tabs', 'setup')
    .addItem('Sync now', 'syncFromSupabase')
    .addItem('Install 5-min trigger', 'installTrigger')
    .addToUi();
}
```


### 5.2 `apps-script/CHANGES_v4.3_location.md`

```markdown
# Apps Script v4.3 — Location column

**Script project:** bound to `BFD Tool v4.1 - Master` Google Sheet
**Script ID:** `10nEwNEadeouYRABXLd6-Z95DRMX9RgJXudEO7veGKR-6xH91dU_jTJGI`
**Source before edit:** 5,314 chars
**Source after edit:**  5,407 chars  (Δ +93 chars, 4 edits)

## What changed

The bound Apps Script (`Code.gs`) runs every 5 minutes, pulls `bfd_export_all()`
from Supabase, and rewrites three tabs of the master sheet: **Discounts**,
**BFD Deleted**, **Admins**.

v4.4 of the backend added a `location` field to every BFD row (backfilled to
`'All Location'` for all legacy rows). The Apps Script had to be updated so the
sync writes this new field into a new `Location` column on the sheet.

## Patches applied (exact string replacements)

### 1 · `HEADERS_DISCOUNTS` — append `'Location'`

```diff
- 'BFD Type','Parent BFD ID','Status','Modified By','Modified On'
+ 'BFD Type','Parent BFD ID','Status','Modified By','Modified On','Location'
```

### 2 · `HEADERS_DELETED` — append `'Location'`

```diff
- 'BFD Type','Parent BFD ID','Original Status',
- 'Deleted By','Deleted On','Delete Reason'
+ 'BFD Type','Parent BFD ID','Original Status',
+ 'Deleted By','Deleted On','Delete Reason','Location'
```

### 3 · `mapDiscount_` — append `r.location || 'All Location'`

```diff
  function mapDiscount_(r) {
    return [
      r.bfd_id, fmtTs_(r.timestamp), r.uploaded_by, r.product_id, r.sku || '',
      r.discount_type, r.discount_value, fmtDate_(r.start_date), fmtDate_(r.end_date),
      r.bfd_type, r.parent_bfd_id || '', r.status,
-     r.modified_by || '', fmtTs_(r.modified_on)
+     r.modified_by || '', fmtTs_(r.modified_on),
+     r.location || 'All Location'
    ];
  }
```

### 4 · `mapDeleted_` — append `r.location || 'All Location'` at end

The same fallback is appended at the very end of the `mapDeleted_` return array
(just before the closing `];`).

## Behaviour on legacy rows

- The backend migration (v4.4) already filled `location = 'All Location'` on
  every existing row in Supabase.
- The Apps Script also uses `r.location || 'All Location'` as a safety net,
  so any row whose `location` is null/empty for any reason still shows as
  `All Location` in the sheet.
- **No other columns are touched.** Column values for legacy rows are written
  back exactly as before; only the new `Location` column is added at the end.

## How to apply immediately

The 5-minute trigger will pick up the new code automatically on its next run.
To force an immediate refresh:

1. Open the sheet → **Extensions → Apps Script**.
2. In the function picker next to the Run button, choose **syncFromSupabase**.
3. Click **Run**. Grant any prompted permissions. This rewrites all three tabs
   with 15- / 16- / 3-column headers and data (Discounts / Deleted / Admins).

## Rollback

If anything looks off, revert the four string replacements above. No schema
change is required; the backend keeps working either way because it already
stores `location` regardless of the sheet shape.
```


## 6. Deployment


**Routine deploy** (backend + frontend):
- macOS/Linux: `chmod +x deploy.sh && ./deploy.sh`
- Windows: `.\deploy.ps1` (or double-click `RUN-ME.bat`)

Both scripts install the Vercel + Supabase CLIs if missing, link the Supabase project, `supabase db push --include-all`, drop the existing `bfd-tool` Vercel project, and redeploy as production.

**Tokens are embedded in the deploy scripts** for convenience; rotate them after each first-time run from a new machine. The Supabase **anon key** in `config.js` is the intended public key for a SPA — every RPC re-validates the caller's email server-side.

**Apps Script is not redeployed by these scripts.** Edit it in the Apps Script editor. The 5-minute trigger picks up changes automatically.

### 6.1 `deploy.sh`

```bash
#!/usr/bin/env bash
# BFD Tool — one-shot deploy script (macOS / Linux)
# Usage:
#   1. Copy .env.example to .env and fill in real secret values.
#   2. cd to this folder, then `./deploy.sh`
#
# All secrets are read from .env (gitignored). Never paste tokens into this file.

set -euo pipefail

# ────── Load .env ──────
if [ ! -f .env ]; then
  echo "ERROR: .env not found. Copy .env.example to .env and fill in real values." >&2
  exit 1
fi
set -a
. ./.env
set +a

: "${VERCEL_TOKEN:?VERCEL_TOKEN missing in .env}"
: "${SUPABASE_ACCESS_TOKEN:?SUPABASE_ACCESS_TOKEN missing in .env}"
: "${SUPABASE_DB_PASSWORD:?SUPABASE_DB_PASSWORD missing in .env}"
: "${SUPABASE_PROJECT_REF:=zoloimrouvalyobzoeia}"
: "${VERCEL_PROJECT_NAME:=bfd-tool}"
export VERCEL_TOKEN SUPABASE_ACCESS_TOKEN

blue()  { printf "\033[36m%s\033[0m\n" "$*"; }
green() { printf "\033[32m%s\033[0m\n" "$*"; }
yellow() { printf "\033[33m%s\033[0m\n" "$*"; }

# ────── Tool install ──────
blue "→ Checking CLIs"
if ! command -v vercel >/dev/null; then npm install -g vercel; fi
if ! command -v supabase >/dev/null; then
  if command -v brew >/dev/null; then
    brew install supabase/tap/supabase
  else
    echo "Install Supabase CLI first: https://supabase.com/docs/guides/cli/getting-started"
    exit 1
  fi
fi

# ────── Supabase: wipe + push ──────
blue "→ Linking Supabase project $SUPABASE_PROJECT_REF"
supabase link --project-ref "$SUPABASE_PROJECT_REF" --password "$SUPABASE_DB_PASSWORD"

blue "→ Applying migration (wipes old BFD data)"
supabase db push --password "$SUPABASE_DB_PASSWORD" --include-all

# ────── Vercel: fresh deploy ──────
blue "→ Removing any existing $VERCEL_PROJECT_NAME Vercel project"
vercel projects rm "$VERCEL_PROJECT_NAME" --token "$VERCEL_TOKEN" --yes 2>/dev/null || true

blue "→ Creating fresh production deployment"
vercel deploy --prod --name "$VERCEL_PROJECT_NAME" --token "$VERCEL_TOKEN" --yes

green "✓ Deploy complete."
cat <<EOF

Apps Script (one-time, already done on production):
  The master sheet "BFD Tool v4.1 - Master" has apps-script/Code.gs bound to it
  (script id 10nEwNEadeouYRABXLd6-Z95DRMX9RgJXudEO7veGKR-6xH91dU_jTJGI) and a
  5-minute time-based trigger installed. If you ever re-bootstrap it:
    1. Open the sheet → Extensions → Apps Script.
    2. Paste apps-script/Code.gs into Code.gs, save.
    3. Reload the sheet and use the "BFD Sync" menu:
         Set up tabs → Install 5-min trigger.

EOF
yellow "⚠ Rotate your Vercel + Supabase tokens now that the deploy is done."
```


### 6.2 `deploy.ps1`

```powershell
#requires -Version 5
# BFD Tool - Windows deploy script
# Usage:
#   1. Copy .env.example to .env and fill in real secret values.
#   2. Double-click RUN-ME.bat (or run: .\deploy.ps1)
#
# All secrets are read from .env (gitignored). Never paste tokens into this file.

$ErrorActionPreference = 'Continue'
$ProgressPreference      = 'SilentlyContinue'

# --- Load .env ---
$envFile = Join-Path $PSScriptRoot '.env'
if (-not (Test-Path $envFile)) {
    Write-Host 'ERROR: .env not found. Copy .env.example to .env and fill in real values.' -ForegroundColor Red
    exit 1
}
Get-Content $envFile | ForEach-Object {
    if ($_ -match '^\s*#') { return }
    if ($_ -match '^\s*$')  { return }
    if ($_ -match '^\s*([^=\s]+)\s*=\s*(.*)\s*$') {
        $name = $matches[1]
        $value = $matches[2].Trim('"').Trim("'")
        Set-Item -Path ("Env:" + $name) -Value $value
    }
}

foreach ($k in 'VERCEL_TOKEN','SUPABASE_ACCESS_TOKEN','SUPABASE_DB_PASSWORD') {
    if (-not (Get-Item -Path ("Env:" + $k) -ErrorAction SilentlyContinue).Value) {
        Write-Host "ERROR: $k missing in .env" -ForegroundColor Red
        exit 1
    }
}
if (-not $env:SUPABASE_PROJECT_REF) { $env:SUPABASE_PROJECT_REF = 'zoloimrouvalyobzoeia' }
if (-not $env:VERCEL_PROJECT_NAME)  { $env:VERCEL_PROJECT_NAME  = 'bfd-tool' }
$SUPABASE_PROJECT_REF = $env:SUPABASE_PROJECT_REF
$VERCEL_PROJECT_NAME  = $env:VERCEL_PROJECT_NAME

# --- Node.js check ---
if (-not (Get-Command node -ErrorAction SilentlyContinue)) {
    Write-Host ''
    Write-Host '==========================================================' -ForegroundColor Red
    Write-Host ' Node.js is not installed on this computer.' -ForegroundColor Red
    Write-Host ''
    Write-Host ' 1. Open your browser and go to:  https://nodejs.org/' -ForegroundColor Yellow
    Write-Host ' 2. Click the big green LTS download button.' -ForegroundColor Yellow
    Write-Host ' 3. Run the downloaded .msi installer.' -ForegroundColor Yellow
    Write-Host '    Click Next, Next, Install, Finish.' -ForegroundColor Yellow
    Write-Host ' 4. CLOSE this window, then double-click RUN-ME.bat again.' -ForegroundColor Yellow
    Write-Host '==========================================================' -ForegroundColor Red
    Write-Host ''
    Read-Host 'Press Enter to exit'
    exit 1
}

Write-Host ''
Write-Host '========================================' -ForegroundColor Cyan
Write-Host ' BFD Tool v4.1 - Deploying now' -ForegroundColor Cyan
Write-Host '========================================' -ForegroundColor Cyan

Push-Location $PSScriptRoot
try {
    if (-not (Test-Path 'package.json')) {
        '{ "name": "bfd-tool-deploy", "private": true, "version": "4.1.0" }' | Set-Content -Encoding ASCII 'package.json'
    }

    Write-Host ''
    Write-Host '[1 of 5] Installing Vercel + Supabase CLIs locally (first run takes about 1 minute)...' -ForegroundColor Cyan
    npm install --no-fund --no-audit vercel@latest supabase@latest
    if ($LASTEXITCODE -ne 0) { throw 'npm install failed.' }

    $binDir   = Join-Path $PSScriptRoot 'node_modules\.bin'
    $vercel   = Join-Path $binDir 'vercel.cmd'
    $supabase = Join-Path $binDir 'supabase.cmd'
    if (-not (Test-Path $vercel))   { throw 'vercel CLI did not install. Check npm output above.' }
    if (-not (Test-Path $supabase)) { throw 'supabase CLI did not install. Check npm output above.' }

    Write-Host ''
    Write-Host "[2 of 5] Linking Supabase project $SUPABASE_PROJECT_REF..." -ForegroundColor Cyan
    & $supabase link --project-ref $SUPABASE_PROJECT_REF --password "$env:SUPABASE_DB_PASSWORD"
    if ($LASTEXITCODE -ne 0) { throw 'supabase link failed.' }

    Write-Host ''
    Write-Host '[3 of 5] Repairing remote migration history, then applying migration...' -ForegroundColor Cyan
    $staleVersions = @('20260417002800','20260417005900','20260417013000','20260417014800','20260417023000')
    foreach ($v in $staleVersions) {
        Write-Host ('    Reverting stale migration ' + $v + ' ...') -ForegroundColor DarkGray
        & $supabase migration repair --status reverted $v --password "$env:SUPABASE_DB_PASSWORD" 2>&1 | Out-Null
    }
    Write-Host '    Running db push...' -ForegroundColor DarkGray
    'Y' | & $supabase db push --password "$env:SUPABASE_DB_PASSWORD" --include-all
    if ($LASTEXITCODE -ne 0) { throw 'supabase db push failed.' }

    Write-Host ''
    Write-Host "[4 of 5] Removing old $VERCEL_PROJECT_NAME Vercel project (if any)..." -ForegroundColor Cyan
    & $vercel projects rm $VERCEL_PROJECT_NAME --token $env:VERCEL_TOKEN --yes 2>$null
    # ignore errors - the project may not exist yet

    Write-Host ''
    Write-Host '[5 of 5] Creating fresh production deployment on Vercel...' -ForegroundColor Cyan
    & $vercel deploy --prod --name $VERCEL_PROJECT_NAME --token $env:VERCEL_TOKEN --yes
    if ($LASTEXITCODE -ne 0) { throw 'vercel deploy failed.' }
}
finally {
    Pop-Location
}

Write-Host ''
Write-Host '========================================' -ForegroundColor Green
Write-Host ' Deploy complete!' -ForegroundColor Green
Write-Host '========================================' -ForegroundColor Green
Write-Host ''
Write-Host 'What to do next:' -ForegroundColor White
Write-Host '  1. Copy the Vercel production URL printed above.'
Write-Host '  2. Open it in your browser and sign in with your firstclub.co.in email.'
Write-Host ''
Write-Host 'Apps Script is already bound to the master sheet on production.'
Write-Host 'If you ever need to re-bootstrap it: open the master sheet,'
Write-Host 'Extensions > Apps Script, paste apps-script\Code.gs into Code.gs, save.'
Write-Host 'Reload the sheet and use the "BFD Sync" menu:'
Write-Host '  Set up tabs  >  Install 5-min trigger.'
Write-Host ''
Write-Host 'Security: rotate your Vercel + Supabase tokens now that this ran.' -ForegroundColor Yellow
Write-Host ''
Read-Host 'Press Enter to close this window'
```


## 7. RPC reference (quick lookup)


| RPC | Signature | Purpose |
|---|---|---|
| `bfd_identify_user` | `(p_email text) → jsonb` | Domain check → `{ is_admin, is_super }`. |
| `bfd_bulk_create` | `(p_email, p_rows jsonb) → jsonb` | Insert one or many rows; runs validation, overlap, event-split; returns `{ created, split, rejected, dropped_normals, errors }`. |
| `bfd_edit` | `(p_email, p_bfd_id, p_patch jsonb) → jsonb` | Status-aware update. Enforces past-date rule, overlap protection, SKU-required, location-required. |
| `bfd_delete` | `(p_email, p_bfd_id, p_reason) → jsonb` | Soft delete + restore archived parent Normals when an Event is deleted. |
| `bfd_search` | `(p_email, p_query) → jsonb` | Ranked search over BFD ID / Product ID / SKU. Returns up to 200 rows with `truncated` flag and `location` on each row. |
| `bfd_admin_list` | `(p_email, p_page, p_page_size) → jsonb` | Paginated view of all live rows (admin only). Includes `location`. |
| `bfd_admin_users_list` | `(p_email) → jsonb` | List admins. |
| `bfd_admin_add` | `(p_email, p_new_admin) → jsonb` | Add admin (`@firstclub.co.in` only). |
| `bfd_admin_remove` | `(p_email, p_target) → jsonb` | Remove admin; super admin is protected. |
| `bfd_export_all` | `(p_email) → jsonb` | `{ discounts, deleted, admins }`; used only by Apps Script. |

## 8. Data model (as of v4.5)


**Table `bfd_discounts`**

| Column | Type | Notes |
|---|---|---|
| `id` | uuid PK | defaulted |
| `bfd_id` | text unique | `BFD-000001` … via `_bfd_next_id()` |
| `timestamp` | timestamptz | insert time |
| `uploaded_by` | text | caller email |
| `product_id` | text NOT NULL |  |
| `sku` | text NOT NULL | `CHECK length(btrim(sku)) > 0` |
| `location` | text NOT NULL | one of the 8 enum values; default `'All Location'` |
| `discount_type` | text | `Percentage` or `Flat Amount` |
| `discount_value` | numeric |  |
| `start_date` | date |  |
| `end_date` | date | `CHECK end_date >= start_date` |
| `bfd_type` | text | `Normal` or `Event` |
| `parent_bfd_id` | text | link from a split-child back to its Event |
| `modified_by`, `modified_on` | text / timestamptz |  |

**Unique business-key index (v4.5)**

```sql
CREATE UNIQUE INDEX ux_bfd_discounts_business_key
  ON public.bfd_discounts USING btree (
    COALESCE(product_id, ''),
    COALESCE(sku, ''),
    COALESCE(location, 'All Location'),
    COALESCE(discount_type, ''),
    discount_value,
    start_date,
    end_date,
    COALESCE(bfd_type, ''),
    COALESCE(parent_bfd_id, '')
  );
```

**Table `bfd_deleted`**: same columns as `bfd_discounts` plus `original_status`, `deleted_by`, `deleted_on`, `delete_reason`.

**Table `bfd_admins`**: `email PK, added_by, added_on`. Super admin seeded and protected.

**Sequence `bfd_id_seq`** via `_bfd_next_id()` (`SECURITY DEFINER`, 6-digit padding, EXECUTE revoked from anon).

## 9. Runbook


**Uploader sees an error they don't understand**
- Pull the rejected-rows CSV from the Upload tab. The `reason` column names the field.
- For ad-hoc checks: run `select * from bfd_discounts where bfd_id = 'BFD-xxxxxx'` in the Supabase SQL editor.

**Sheet is stale**
- Open the master sheet → **Extensions → Apps Script** → pick `syncFromSupabase` → Run. This forces an immediate mirror.
- If the trigger was removed: in the sheet → **BFD Sync → Install 5-min trigger**.

**Need to add a location**
- Update the enum `CHECK` in `bfd_discounts.location` and the list in `app.js`'s location validator. No data migration needed — `'All Location'` remains the default for legacy rows.

**Rotating tokens**
- Vercel: https://vercel.com/account/tokens
- Supabase: https://supabase.com/dashboard/account/tokens
- Supabase anon key: **do not rotate casually** — it is embedded in the SPA. If you do, update `config.js`, redeploy, and update the Apps Script `SUPABASE_ANON` constant.

**Adding a field**
1. Migration: `ALTER TABLE bfd_discounts ADD COLUMN …`
2. Update every touching RPC (`bfd_bulk_create`, `bfd_edit`, `bfd_search`, `bfd_admin_list`, `bfd_export_all`) to read/write/return the new column.
3. Frontend: add the input + CSV header alias, add to validators, add to the table render.
4. Apps Script: append the header and append the field to `mapDiscount_` (and `mapDeleted_` if applicable).
5. Bump the PRD version.

## 10. Security notes


- The Supabase anon key in `config.js` is the intended public key. Every RPC calls `bfd_identify_user(p_email)` to re-check the `@firstclub.co.in` constraint server-side.
- No raw table reads or writes are granted to `anon`; only EXECUTE on RPCs. `_bfd_next_id` is internal (`SECURITY DEFINER`, EXECUTE revoked from anon).
- `localStorage` is a session convenience, not an auth mechanism. Treat the tool as internal-only.
- Super admin `malam@firstclub.co.in` is protected from removal by `bfd_admin_remove`.
- Apps Script has the same anon key embedded. Do not share the bound Apps Script project outside FirstClub.

## 11. Out of scope / open items


**Intentionally out of scope:** multi-tenant isolation, per-user RLS (admins see everything; non-admins share a flat search space), scheduled/recurring event promotions, in-UI audit log viewer.

**Nice-to-haves on the backlog:** in-UI "view deleted" panel for admins (currently readable only via the sheet), per-column filters in the Admin Panel, Slack/email notification when a CSV upload is rejected.
