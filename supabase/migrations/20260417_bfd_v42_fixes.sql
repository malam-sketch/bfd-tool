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
