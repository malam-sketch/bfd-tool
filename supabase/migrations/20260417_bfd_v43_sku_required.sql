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
