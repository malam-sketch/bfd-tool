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
