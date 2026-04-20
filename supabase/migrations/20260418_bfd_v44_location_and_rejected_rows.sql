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
