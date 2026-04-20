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
