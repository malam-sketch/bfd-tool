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
