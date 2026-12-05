-- ============================================================================
-- File: sql/02_load_mart.sql
-- Branch: feat/02-etl-pipeline
-- Covers: Checklist 3.3 (Dimension & Fact Loads + Zero Missing/Orphan Keys)
-- ============================================================================

\set ON_ERROR_STOP on

BEGIN;

-- ----------------------------------------------------------------------------
-- Step 1: Load mart.dim_facility idempotently (no duplicates on rerun)
-- Type 1 on facility_name and building; Type 2 on capacity and facility_type
-- ----------------------------------------------------------------------------
-- 1A. Expire current row when Type 2 attributes (capacity, facility_type) change
UPDATE mart.dim_facility AS tgt
SET valid_to   = CURRENT_DATE,
    is_current = FALSE
FROM int.int_facilities AS src
WHERE tgt.facility_code = src.facility_code
  AND tgt.is_current = TRUE
  AND (
       tgt.capacity      IS DISTINCT FROM src.capacity
    OR tgt.facility_type IS DISTINCT FROM src.facility_type
  );

-- 1B. Update Type 1 attributes in place or insert new current rows
MERGE INTO mart.dim_facility AS tgt
USING int.int_facilities AS src
   ON tgt.facility_code = src.facility_code
  AND tgt.is_current = TRUE
WHEN MATCHED AND (
       tgt.facility_name IS DISTINCT FROM src.facility_name
    OR tgt.building      IS DISTINCT FROM src.building
) THEN
    UPDATE SET
        facility_name = src.facility_name,
        building      = src.building
WHEN NOT MATCHED THEN
    INSERT (
        facility_code,
        facility_name,
        facility_type,
        capacity,
        building,
        valid_from,
        valid_to,
        is_current
    )
    VALUES (
        src.facility_code,
        src.facility_name,
        src.facility_type,
        src.capacity,
        src.building,
        CASE
            WHEN EXISTS (SELECT 1 FROM mart.dim_facility d WHERE d.facility_code = src.facility_code)
            THEN CURRENT_DATE
            ELSE DATE '1900-01-01'
        END,
        DATE '9999-12-31',
        TRUE
    );

-- ----------------------------------------------------------------------------
-- Step 2: Load mart.fct_facility_day (1,713 rows on File 01)
-- Joins mart.dim_facility (current row) and shared.dim_date (date_key, term_key)
-- ----------------------------------------------------------------------------
WITH prepared_fd AS (
    SELECT
        df.facility_key,
        dd.date_key,
        dd.term_key,
        i.visits,
        i.bookings,
        i.hours_open,
        i.peak_occupancy,
        i.updated_at AS source_updated_at
    FROM int.int_facility_daily i
    JOIN mart.dim_facility df
      ON df.facility_code = i.facility_code
     AND df.is_current = TRUE
    JOIN shared.dim_date dd
      ON dd.full_date = i.usage_date
)
MERGE INTO mart.fct_facility_day AS tgt
USING prepared_fd AS src
   ON tgt.facility_key = src.facility_key
  AND tgt.date_key     = src.date_key
WHEN MATCHED AND (
       tgt.term_key          IS DISTINCT FROM src.term_key
    OR tgt.visits            IS DISTINCT FROM src.visits
    OR tgt.bookings          IS DISTINCT FROM src.bookings
    OR tgt.hours_open        IS DISTINCT FROM src.hours_open
    OR tgt.peak_occupancy    IS DISTINCT FROM src.peak_occupancy
    OR tgt.source_updated_at IS DISTINCT FROM src.source_updated_at
) THEN
    UPDATE SET
        term_key          = src.term_key,
        visits            = src.visits,
        bookings          = src.bookings,
        hours_open        = src.hours_open,
        peak_occupancy    = src.peak_occupancy,
        source_updated_at = src.source_updated_at
WHEN NOT MATCHED THEN
    INSERT (
        facility_key,
        date_key,
        term_key,
        visits,
        bookings,
        hours_open,
        peak_occupancy,
        source_updated_at
    )
    VALUES (
        src.facility_key,
        src.date_key,
        src.term_key,
        src.visits,
        src.bookings,
        src.hours_open,
        src.peak_occupancy,
        src.source_updated_at
    );

-- ----------------------------------------------------------------------------
-- Step 3: Load mart.fct_library_attendance (6,714 rows on File 01)
-- Temporal SCD2 join on shared.dim_student + 12-row mart.dim_visit_context
-- ----------------------------------------------------------------------------
WITH prepared_lv AS (
    SELECT
        lv.visit_id,
        dd.date_key,
        dd.term_key,
        ds.student_key,
        df.facility_key,
        vc.visit_context_key,
        lv.time_in,
        lv.recorded_at AS source_recorded_at
    FROM int.int_library_visits lv
    JOIN shared.dim_date dd
      ON dd.full_date = lv.visit_date
    JOIN mart.dim_facility df
      ON df.facility_code = lv.facility_code
     AND df.is_current = TRUE
    JOIN shared.dim_student ds
      ON ds.student_id = lv.student_id
     AND ds.valid_from <= lv.visit_date
     AND lv.visit_date < ds.valid_to
    JOIN mart.dim_visit_context vc
      ON vc.time_of_day_band = CASE
            WHEN lv.time_in >= TIME '08:00:00' AND lv.time_in < TIME '12:00:00' THEN 'Morning'
            WHEN lv.time_in >= TIME '12:00:00' AND lv.time_in < TIME '17:00:00' THEN 'Afternoon'
            WHEN lv.time_in >= TIME '17:00:00' AND lv.time_in < TIME '20:00:00' THEN 'Evening'
         END
     AND vc.day_type = CASE
            WHEN EXTRACT(ISODOW FROM lv.visit_date) = 6 THEN 'Saturday'
            ELSE 'Weekday'
         END
     AND vc.is_exam_week = dd.is_exam_week
)
MERGE INTO mart.fct_library_attendance AS tgt
USING prepared_lv AS src
   ON tgt.visit_id = src.visit_id
WHEN MATCHED AND (
       tgt.date_key           IS DISTINCT FROM src.date_key
    OR tgt.term_key           IS DISTINCT FROM src.term_key
    OR tgt.student_key        IS DISTINCT FROM src.student_key
    OR tgt.facility_key       IS DISTINCT FROM src.facility_key
    OR tgt.visit_context_key  IS DISTINCT FROM src.visit_context_key
    OR tgt.time_in            IS DISTINCT FROM src.time_in
    OR tgt.source_recorded_at IS DISTINCT FROM src.source_recorded_at
) THEN
    UPDATE SET
        date_key           = src.date_key,
        term_key           = src.term_key,
        student_key        = src.student_key,
        facility_key       = src.facility_key,
        visit_context_key  = src.visit_context_key,
        time_in            = src.time_in,
        source_recorded_at = src.source_recorded_at
WHEN NOT MATCHED THEN
    INSERT (
        visit_id,
        date_key,
        term_key,
        student_key,
        facility_key,
        visit_context_key,
        time_in,
        source_recorded_at
    )
    VALUES (
        src.visit_id,
        src.date_key,
        src.term_key,
        src.student_key,
        src.facility_key,
        src.visit_context_key,
        src.time_in,
        src.source_recorded_at
    );

-- ----------------------------------------------------------------------------
-- Step 4: Save initial TIMESTAMP watermarks in audit.etl_watermark
-- Targets:
--   facility_daily -> 2026-05-09 21:00:00
--   library_visits -> 2026-05-09 14:21:00
-- ----------------------------------------------------------------------------
MERGE INTO audit.etl_watermark AS tgt
USING (
    SELECT
        'facility_daily'::TEXT AS source_name,
        MAX(updated_at)        AS last_value
    FROM int.int_facility_daily
    UNION ALL
    SELECT
        'library_visits'::TEXT AS source_name,
        MAX(recorded_at)       AS last_value
    FROM int.int_library_visits
) AS src
   ON tgt.source_name = src.source_name
WHEN MATCHED THEN
    UPDATE SET last_value = src.last_value
WHEN NOT MATCHED THEN
    INSERT (source_name, last_value)
    VALUES (src.source_name, src.last_value);

COMMIT;

-- ----------------------------------------------------------------------------
-- Step 5 (Checklist 3.3): Zero NULL keys & zero orphan foreign keys check
-- ----------------------------------------------------------------------------
SELECT
    'mart.fct_facility_day' AS fact_table,
    COUNT(*) AS total_rows,
    COUNT(*) FILTER (WHERE f.facility_key IS NULL OR f.date_key IS NULL OR f.term_key IS NULL) AS null_key_rows,
    COUNT(*) FILTER (WHERE df.facility_key IS NULL) AS orphan_facility_keys,
    COUNT(*) FILTER (WHERE dd.date_key IS NULL)     AS orphan_date_keys,
    0 AS orphan_student_keys,
    0 AS orphan_context_keys
FROM mart.fct_facility_day f
LEFT JOIN mart.dim_facility df ON f.facility_key = df.facility_key
LEFT JOIN shared.dim_date dd   ON f.date_key = dd.date_key

UNION ALL

SELECT
    'mart.fct_library_attendance' AS fact_table,
    COUNT(*) AS total_rows,
    COUNT(*) FILTER (
        WHERE a.date_key IS NULL
           OR a.term_key IS NULL
           OR a.facility_key IS NULL
           OR a.student_key IS NULL
           OR a.visit_context_key IS NULL
    ) AS null_key_rows,
    COUNT(*) FILTER (WHERE df.facility_key IS NULL)      AS orphan_facility_keys,
    COUNT(*) FILTER (WHERE dd.date_key IS NULL)          AS orphan_date_keys,
    COUNT(*) FILTER (WHERE ds.student_key IS NULL)       AS orphan_student_keys,
    COUNT(*) FILTER (WHERE vc.visit_context_key IS NULL) AS orphan_context_keys
FROM mart.fct_library_attendance a
LEFT JOIN mart.dim_facility df      ON a.facility_key = df.facility_key
LEFT JOIN shared.dim_date dd        ON a.date_key = dd.date_key
LEFT JOIN shared.dim_student ds     ON a.student_key = ds.student_key
LEFT JOIN mart.dim_visit_context vc ON a.visit_context_key = vc.visit_context_key;

SELECT source_name, last_value
FROM audit.etl_watermark
ORDER BY source_name;