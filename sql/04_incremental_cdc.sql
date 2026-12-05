-- ============================================================================
-- File: sql/04_incremental_cdc.sql
-- Branch: feat/02-etl-pipeline
-- Covers: Checklist 3.7 (Incremental CDC MERGE), Checklist 3.8 (Schema Check),
--         Checklist 3.9 (Two-Case Idempotent Rerun Check)
-- Run AFTER source/02_library_changes.sql has been applied once.
-- ============================================================================

\set ON_ERROR_STOP on

-- ----------------------------------------------------------------------------
-- Part A (Checklist 3.8): Live src vs. stg schema-change check (FULL OUTER JOIN)
-- Immediately surfaces added, dropped, or re-typed columns for Long Test 4.
-- ----------------------------------------------------------------------------
WITH src_cols AS (
    SELECT
        table_name AS entity_name,
        column_name,
        ordinal_position,
        data_type
    FROM information_schema.columns
    WHERE table_schema = 'src'
      AND table_name IN ('facilities', 'facility_daily', 'library_visits')
),
stg_cols AS (
    SELECT
        REGEXP_REPLACE(table_name, '^stg_', '') AS entity_name,
        column_name,
        ordinal_position,
        data_type
    FROM information_schema.columns
    WHERE table_schema = 'stg'
      AND table_name IN ('stg_facilities', 'stg_facility_daily', 'stg_library_visits')
)
SELECT
    COALESCE(s.entity_name, g.entity_name) AS entity_name,
    COALESCE(s.column_name, g.column_name) AS column_name,
    s.data_type AS src_data_type,
    g.data_type AS stg_data_type,
    CASE
        WHEN g.column_name IS NULL THEN 'NEW_IN_SRC (missing in stg)'
        WHEN s.column_name IS NULL THEN 'DROPPED_FROM_SRC (extra in stg)'
        WHEN s.data_type IS DISTINCT FROM g.data_type THEN 'DATA_TYPE_MISMATCH'
        ELSE 'OK'
    END AS schema_status
FROM src_cols s
FULL OUTER JOIN stg_cols g
  ON s.entity_name = g.entity_name
 AND s.column_name = g.column_name
ORDER BY
    CASE WHEN g.column_name IS NULL OR s.column_name IS NULL OR s.data_type IS DISTINCT FROM g.data_type THEN 0 ELSE 1 END,
    entity_name,
    COALESCE(s.ordinal_position, g.ordinal_position);

-- ----------------------------------------------------------------------------
-- Part B: Inspect watermarks & corrected row BEFORE incremental CDC
-- ----------------------------------------------------------------------------
SELECT 'BEFORE_CDC' AS checkpoint, source_name, last_value
FROM audit.etl_watermark
ORDER BY source_name;

SELECT
    'BEFORE_CDC' AS checkpoint,
    df.facility_code,
    dd.full_date AS usage_date,
    f.visits,
    f.bookings,
    f.hours_open,
    f.peak_occupancy,
    f.source_updated_at
FROM mart.fct_facility_day f
JOIN mart.dim_facility df ON f.facility_key = df.facility_key
JOIN shared.dim_date dd   ON f.date_key = dd.date_key
WHERE df.facility_code = 'LIB-GEN'
  AND dd.full_date = DATE '2026-04-23';

-- ----------------------------------------------------------------------------
-- Part C (Checklist 3.7): Transactional Incremental CDC + MERGE INTO
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pg_temp.safe_parse_date(p_raw TEXT)
RETURNS DATE
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    v_clean TEXT := TRIM(p_raw);
BEGIN
    IF v_clean IS NULL OR v_clean = '' THEN
        RETURN NULL;
    END IF;

    IF v_clean ~ '^\d{4}-\d{2}-\d{2}$' THEN
        RETURN TO_DATE(v_clean, 'YYYY-MM-DD');
    ELSIF v_clean ~ '^\d{2}/\d{2}/\d{4}$' THEN
        RETURN TO_DATE(v_clean, 'MM/DD/YYYY');
    ELSIF v_clean ~ '^\d{2}-[A-Za-z]{3}-\d{4}$' THEN
        RETURN TO_DATE(v_clean, 'DD-Mon-YYYY');
    ELSE
        RETURN NULL;
    END IF;
EXCEPTION
    WHEN OTHERS THEN
        RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION pg_temp.safe_parse_time(p_raw TEXT)
RETURNS TIME
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    v_clean TEXT := TRIM(p_raw);
BEGIN
    IF v_clean IS NULL OR v_clean = '' THEN
        RETURN NULL;
    END IF;

    RETURN v_clean::TIME;
EXCEPTION
    WHEN OTHERS THEN
        RETURN NULL;
END;
$$;

BEGIN;

-- Keep stg.* synchronized with live src.*
TRUNCATE TABLE stg.stg_facility_daily, stg.stg_library_visits;
INSERT INTO stg.stg_facility_daily SELECT * FROM src.facility_daily;
INSERT INTO stg.stg_library_visits SELECT * FROM src.library_visits;

-- 1. Incremental facility_daily (updated_at > watermark)
--    Audit Gate Target: +63 inserted, 8 updated -> 1,776 total loaded
--    New watermark: 2026-05-18 10:28:00
CREATE TEMP TABLE tmp_fd_cdc_stats (
    delta_raw_cnt   INTEGER,
    dedup_cnt       INTEGER,
    inserted_cnt    INTEGER,
    updated_cnt     INTEGER,
    rejected_cnt    INTEGER
) ON COMMIT DROP;

WITH wm AS (
    SELECT last_value AS last_wm
    FROM audit.etl_watermark
    WHERE source_name = 'facility_daily'
),
delta_raw AS (
    SELECT s.*
    FROM stg.stg_facility_daily s
    CROSS JOIN wm
    WHERE TRIM(s.updated_at)::TIMESTAMP > wm.last_wm
),
dedup_delta AS (
    SELECT DISTINCT *
    FROM delta_raw
),
staged_delta AS (
    SELECT
        d.*,
        REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g') AS clean_facility_code,
        pg_temp.safe_parse_date(d.usage_date) AS parsed_date,
        TRIM(d.visits) AS raw_visits,
        COALESCE(NULLIF(TRIM(d.bookings), ''), '0') AS raw_bookings,
        TRIM(d.hours_open) AS raw_hours_open,
        TRIM(d.peak_occupancy) AS raw_peak_occupancy,
        f.facility_type
    FROM dedup_delta d
    LEFT JOIN int.int_facilities f
      ON f.facility_code = REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g')
),
classified_delta AS (
    SELECT
        s.*,
        CASE
            WHEN s.parsed_date IS NULL
                THEN 'invalid_date'
            WHEN s.clean_facility_code IS NULL OR s.facility_type IS NULL
                THEN 'unknown_facility_code'
            WHEN s.raw_visits IS NULL
              OR s.raw_visits !~ '^-?[0-9]+$'
              OR s.raw_visits::INTEGER < 0
                THEN 'invalid_visits'
            WHEN s.raw_bookings !~ '^-?[0-9]+$'
              OR s.raw_bookings::INTEGER < 0
                THEN 'invalid_bookings'
            WHEN s.raw_hours_open IS NULL
              OR s.raw_hours_open !~ '^-?[0-9]+(\.[0-9]+)?$'
              OR s.raw_hours_open::NUMERIC <= 0
                THEN 'invalid_hours_open'
            WHEN s.raw_peak_occupancy IS NULL
              OR s.raw_peak_occupancy !~ '^-?[0-9]+$'
              OR s.raw_peak_occupancy::INTEGER < 0
                THEN 'invalid_peak_occupancy'
            WHEN EXTRACT(ISODOW FROM s.parsed_date) = 7
                THEN 'closed_sunday'
            WHEN (s.facility_type = 'LIBRARY' OR s.clean_facility_code LIKE 'LIB-%')
             AND s.raw_bookings::INTEGER > 0
                THEN 'library_bookings_not_allowed'
            ELSE NULL
        END AS reject_reason
    FROM staged_delta s
),
ins_rej AS (
    INSERT INTO rej.rej_facility_daily (
        facility_code, usage_date, visits, bookings,
        hours_open, peak_occupancy, updated_at, reject_reason
    )
    SELECT
        facility_code, usage_date, visits, bookings,
        hours_open, peak_occupancy, updated_at, reject_reason
    FROM classified_delta
    WHERE reject_reason IS NOT NULL
    RETURNING 1
),
clean_latest AS (
    SELECT DISTINCT ON (clean_facility_code, parsed_date)
        clean_facility_code              AS facility_code,
        parsed_date                      AS usage_date,
        raw_visits::INTEGER              AS visits,
        raw_bookings::INTEGER            AS bookings,
        raw_hours_open::NUMERIC(5,2)     AS hours_open,
        raw_peak_occupancy::INTEGER      AS peak_occupancy,
        TRIM(updated_at)::TIMESTAMP      AS updated_at
    FROM classified_delta
    WHERE reject_reason IS NULL
    ORDER BY clean_facility_code, parsed_date, TRIM(updated_at)::TIMESTAMP DESC
),
upsert_int AS (
    MERGE INTO int.int_facility_daily AS tgt
    USING clean_latest AS src
       ON tgt.facility_code = src.facility_code
      AND tgt.usage_date    = src.usage_date
    WHEN MATCHED THEN
        UPDATE SET
            visits         = src.visits,
            bookings       = src.bookings,
            hours_open     = src.hours_open,
            peak_occupancy = src.peak_occupancy,
            updated_at     = src.updated_at
    WHEN NOT MATCHED THEN
        INSERT (facility_code, usage_date, visits, bookings, hours_open, peak_occupancy, updated_at)
        VALUES (src.facility_code, src.usage_date, src.visits, src.bookings, src.hours_open, src.peak_occupancy, src.updated_at)
    RETURNING 1
),
mart_source AS (
    SELECT
        df.facility_key,
        dd.date_key,
        dd.term_key,
        c.visits,
        c.bookings,
        c.hours_open,
        c.peak_occupancy,
        c.updated_at AS source_updated_at
    FROM clean_latest c
    JOIN mart.dim_facility df
      ON df.facility_code = c.facility_code
     AND df.is_current = TRUE
    JOIN shared.dim_date dd
      ON dd.full_date = c.usage_date
),
split_counts AS (
    SELECT
        COUNT(*) FILTER (WHERE tgt.facility_key IS NULL)     AS ins_cnt,
        COUNT(*) FILTER (WHERE tgt.facility_key IS NOT NULL) AS upd_cnt
    FROM mart_source s
    LEFT JOIN mart.fct_facility_day tgt
      ON tgt.facility_key = s.facility_key
     AND tgt.date_key     = s.date_key
),
merge_mart AS (
    MERGE INTO mart.fct_facility_day AS tgt
    USING mart_source AS src
       ON tgt.facility_key = src.facility_key
      AND tgt.date_key     = src.date_key
    WHEN MATCHED THEN
        UPDATE SET
            term_key          = src.term_key,
            visits            = src.visits,
            bookings          = src.bookings,
            hours_open        = src.hours_open,
            peak_occupancy    = src.peak_occupancy,
            source_updated_at = src.source_updated_at
    WHEN NOT MATCHED THEN
        INSERT (facility_key, date_key, term_key, visits, bookings, hours_open, peak_occupancy, source_updated_at)
        VALUES (src.facility_key, src.date_key, src.term_key, src.visits, src.bookings, src.hours_open, src.peak_occupancy, src.source_updated_at)
    RETURNING 1
),
adv_wm AS (
    UPDATE audit.etl_watermark
    SET last_value = COALESCE((SELECT MAX(updated_at) FROM clean_latest), last_value)
    WHERE source_name = 'facility_daily'
    RETURNING last_value
)
INSERT INTO tmp_fd_cdc_stats (delta_raw_cnt, dedup_cnt, inserted_cnt, updated_cnt, rejected_cnt)
SELECT
    (SELECT COUNT(*) FROM delta_raw),
    (SELECT COUNT(*) FROM dedup_delta),
    sc.ins_cnt,
    sc.upd_cnt,
    (SELECT COUNT(*) FROM ins_rej)
FROM split_counts sc
CROSS JOIN adv_wm
WHERE (SELECT COUNT(*) FROM merge_mart) >= 0
  AND (SELECT COUNT(*) FROM upsert_int) >= 0;

INSERT INTO audit.load_log (
    source_name,
    load_type,
    load_date,
    source_rows,
    loaded_rows,
    rejected_rows,
    duplicates_removed
)
SELECT
    'facility_daily',
    'INCREMENTAL',
    CURRENT_DATE,
    delta_raw_cnt,
    inserted_cnt + updated_cnt,
    rejected_cnt,
    delta_raw_cnt - dedup_cnt
FROM tmp_fd_cdc_stats;

-- 2. Incremental library_visits (recorded_at > watermark)
--    Audit Gate Target: +342 inserted, 0 updated -> 7,056 total loaded
--    New watermark: 2026-05-16 19:57:00
CREATE TEMP TABLE tmp_lv_cdc_stats (
    delta_raw_cnt   INTEGER,
    dedup_cnt       INTEGER,
    inserted_cnt    INTEGER,
    updated_cnt     INTEGER,
    rejected_cnt    INTEGER
) ON COMMIT DROP;

WITH wm AS (
    SELECT last_value AS last_wm
    FROM audit.etl_watermark
    WHERE source_name = 'library_visits'
),
delta_raw AS (
    SELECT s.*
    FROM stg.stg_library_visits s
    CROSS JOIN wm
    WHERE TRIM(s.recorded_at)::TIMESTAMP > wm.last_wm
),
dedup_delta AS (
    SELECT DISTINCT *
    FROM delta_raw
),
staged_delta AS (
    SELECT
        d.*,
        REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g') AS clean_facility_code,
        UPPER(TRIM(d.student_id)) AS clean_student_id,
        pg_temp.safe_parse_date(d.visit_date) AS parsed_visit_date,
        pg_temp.safe_parse_time(d.time_in) AS parsed_time_in,
        f.facility_type
    FROM dedup_delta d
    LEFT JOIN int.int_facilities f
      ON f.facility_code = REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g')
),
classified_delta AS (
    SELECT
        s.*,
        CASE
            WHEN s.parsed_visit_date IS NULL
                THEN 'invalid_date'
            WHEN s.parsed_time_in IS NULL
                THEN 'invalid_time_in'
            WHEN s.clean_facility_code IS NULL OR s.facility_type IS NULL
                THEN 'unknown_facility_code'
            WHEN s.clean_student_id IS NULL
              OR s.clean_student_id = ''
              OR NOT EXISTS (
                  SELECT 1
                  FROM shared.dim_student ds
                  WHERE ds.student_id = s.clean_student_id
              )
                THEN 'unknown_student_id'
            WHEN EXTRACT(ISODOW FROM s.parsed_visit_date) = 7
                THEN 'closed_sunday'
            ELSE NULL
        END AS reject_reason
    FROM staged_delta s
),
ins_rej AS (
    INSERT INTO rej.rej_library_visits (
        visit_id, student_id, facility_code, visit_date, time_in, recorded_at, reject_reason
    )
    SELECT
        visit_id, student_id, facility_code, visit_date, time_in, recorded_at, reject_reason
    FROM classified_delta
    WHERE reject_reason IS NOT NULL
    RETURNING 1
),
clean_latest AS (
    SELECT DISTINCT ON (TRIM(visit_id))
        TRIM(visit_id)                AS visit_id,
        clean_student_id              AS student_id,
        clean_facility_code           AS facility_code,
        parsed_visit_date             AS visit_date,
        parsed_time_in                AS time_in,
        TRIM(recorded_at)::TIMESTAMP  AS recorded_at
    FROM classified_delta
    WHERE reject_reason IS NULL
    ORDER BY TRIM(visit_id), TRIM(recorded_at)::TIMESTAMP DESC
),
upsert_int AS (
    MERGE INTO int.int_library_visits AS tgt
    USING clean_latest AS src
       ON tgt.visit_id = src.visit_id
    WHEN MATCHED THEN
        UPDATE SET
            student_id    = src.student_id,
            facility_code = src.facility_code,
            visit_date    = src.visit_date,
            time_in       = src.time_in,
            recorded_at   = src.recorded_at
    WHEN NOT MATCHED THEN
        INSERT (visit_id, student_id, facility_code, visit_date, time_in, recorded_at)
        VALUES (src.visit_id, src.student_id, src.facility_code, src.visit_date, src.time_in, src.recorded_at)
    RETURNING 1
),
mart_source AS (
    SELECT
        c.visit_id,
        dd.date_key,
        dd.term_key,
        ds.student_key,
        df.facility_key,
        vc.visit_context_key,
        c.time_in,
        c.recorded_at AS source_recorded_at
    FROM clean_latest c
    JOIN shared.dim_date dd
      ON dd.full_date = c.visit_date
    JOIN mart.dim_facility df
      ON df.facility_code = c.facility_code
     AND df.is_current = TRUE
    JOIN shared.dim_student ds
      ON ds.student_id = c.student_id
     AND ds.valid_from <= c.visit_date
     AND c.visit_date < ds.valid_to
    JOIN mart.dim_visit_context vc
      ON vc.time_of_day_band = CASE
            WHEN c.time_in >= TIME '08:00:00' AND c.time_in < TIME '12:00:00' THEN 'Morning'
            WHEN c.time_in >= TIME '12:00:00' AND c.time_in < TIME '17:00:00' THEN 'Afternoon'
            WHEN c.time_in >= TIME '17:00:00' AND c.time_in < TIME '20:00:00' THEN 'Evening'
         END
     AND vc.day_type = CASE
            WHEN EXTRACT(ISODOW FROM c.visit_date) = 6 THEN 'Saturday'
            ELSE 'Weekday'
         END
     AND vc.is_exam_week = dd.is_exam_week
),
split_counts AS (
    SELECT
        COUNT(*) FILTER (WHERE tgt.visit_id IS NULL)     AS ins_cnt,
        COUNT(*) FILTER (WHERE tgt.visit_id IS NOT NULL) AS upd_cnt
    FROM mart_source s
    LEFT JOIN mart.fct_library_attendance tgt
      ON tgt.visit_id = s.visit_id
),
merge_mart AS (
    MERGE INTO mart.fct_library_attendance AS tgt
    USING mart_source AS src
       ON tgt.visit_id = src.visit_id
    WHEN MATCHED THEN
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
            visit_id, date_key, term_key, student_key,
            facility_key, visit_context_key, time_in, source_recorded_at
        )
        VALUES (
            src.visit_id, src.date_key, src.term_key, src.student_key,
            src.facility_key, src.visit_context_key, src.time_in, src.source_recorded_at
        )
    RETURNING 1
),
adv_wm AS (
    UPDATE audit.etl_watermark
    SET last_value = COALESCE((SELECT MAX(recorded_at) FROM clean_latest), last_value)
    WHERE source_name = 'library_visits'
    RETURNING last_value
)
INSERT INTO tmp_lv_cdc_stats (delta_raw_cnt, dedup_cnt, inserted_cnt, updated_cnt, rejected_cnt)
SELECT
    (SELECT COUNT(*) FROM delta_raw),
    (SELECT COUNT(*) FROM dedup_delta),
    sc.ins_cnt,
    sc.upd_cnt,
    (SELECT COUNT(*) FROM ins_rej)
FROM split_counts sc
CROSS JOIN adv_wm
WHERE (SELECT COUNT(*) FROM merge_mart) >= 0
  AND (SELECT COUNT(*) FROM upsert_int) >= 0;

INSERT INTO audit.load_log (
    source_name,
    load_type,
    load_date,
    source_rows,
    loaded_rows,
    rejected_rows,
    duplicates_removed
)
SELECT
    'library_visits',
    'INCREMENTAL',
    CURRENT_DATE,
    delta_raw_cnt,
    inserted_cnt + updated_cnt,
    rejected_cnt,
    delta_raw_cnt - dedup_cnt
FROM tmp_lv_cdc_stats;

-- Print split of inserted vs. updated rows for this CDC run
SELECT
    'mart.fct_facility_day' AS target_table,
    inserted_cnt AS inserted_rows,
    updated_cnt  AS updated_rows,
    rejected_cnt AS rejected_rows
FROM tmp_fd_cdc_stats
UNION ALL
SELECT
    'mart.fct_library_attendance',
    inserted_cnt,
    updated_cnt,
    rejected_cnt
FROM tmp_lv_cdc_stats;

COMMIT;

-- ----------------------------------------------------------------------------
-- Part D: Post-CDC Watermarks & Corrected Row Proof
-- ----------------------------------------------------------------------------
SELECT 'AFTER_CDC' AS checkpoint, source_name, last_value
FROM audit.etl_watermark
ORDER BY source_name;

SELECT
    'AFTER_CDC' AS checkpoint,
    df.facility_code,
    dd.full_date AS usage_date,
    f.visits,
    f.bookings,
    f.hours_open,
    f.peak_occupancy,
    f.source_updated_at
FROM mart.fct_facility_day f
JOIN mart.dim_facility df ON f.facility_key = df.facility_key
JOIN shared.dim_date dd   ON f.date_key = dd.date_key
WHERE df.facility_code = 'LIB-GEN'
  AND dd.full_date = DATE '2026-04-23';

-- End-to-End Audit Gate Check (File 01 + File 02)
SELECT
    'facility_daily' AS entity,
    (SELECT COUNT(*) FROM src.facility_daily) AS src_rows,
    (SELECT COUNT(*) FROM mart.fct_facility_day) AS mart_rows,
    (SELECT COUNT(*) FROM rej.rej_facility_daily) AS rej_rows,
    (SELECT COUNT(*) FROM src.facility_daily) - (SELECT COUNT(*) FROM (SELECT DISTINCT * FROM src.facility_daily) d) AS dup_removed,
    (SELECT COUNT(*) FROM src.facility_daily)
      - ((SELECT COUNT(*) FROM mart.fct_facility_day)
       + (SELECT COUNT(*) FROM rej.rej_facility_daily)
       + ((SELECT COUNT(*) FROM src.facility_daily) - (SELECT COUNT(*) FROM (SELECT DISTINCT * FROM src.facility_daily) d))) AS gap
UNION ALL
SELECT
    'library_visits',
    (SELECT COUNT(*) FROM src.library_visits),
    (SELECT COUNT(*) FROM mart.fct_library_attendance),
    (SELECT COUNT(*) FROM rej.rej_library_visits),
    (SELECT COUNT(*) FROM src.library_visits) - (SELECT COUNT(*) FROM (SELECT DISTINCT * FROM src.library_visits) d),
    (SELECT COUNT(*) FROM src.library_visits)
      - ((SELECT COUNT(*) FROM mart.fct_library_attendance)
       + (SELECT COUNT(*) FROM rej.rej_library_visits)
       + ((SELECT COUNT(*) FROM src.library_visits) - (SELECT COUNT(*) FROM (SELECT DISTINCT * FROM src.library_visits) d)));

-- ----------------------------------------------------------------------------
-- Part E (Checklist 3.9): Two-Case Idempotent Rerun Check
-- Case 1: Immediate rerun -> 0 candidate rows picked up, 0 changes
-- Case 2: Reset-watermark rerun -> identical row counts and SUM(visits)
-- ----------------------------------------------------------------------------

-- Case 1 Check: Pending rows at current watermark (must return 0 and 0)
SELECT
    'CASE_1_IMMEDIATE_RERUN' AS check_case,
    (SELECT COUNT(*)
     FROM src.facility_daily
     WHERE TRIM(updated_at)::TIMESTAMP > (SELECT last_value FROM audit.etl_watermark WHERE source_name = 'facility_daily')
    ) AS pending_facility_daily,
    (SELECT COUNT(*)
     FROM src.library_visits
     WHERE TRIM(recorded_at)::TIMESTAMP > (SELECT last_value FROM audit.etl_watermark WHERE source_name = 'library_visits')
    ) AS pending_library_visits;

-- Case 2 Check: Snapshot before reset -> reset watermarks -> re-merge -> compare
CREATE TEMP TABLE tmp_rerun_baseline AS
SELECT
    (SELECT COUNT(*) FROM mart.fct_facility_day)       AS fd_rows_before,
    (SELECT SUM(visits) FROM mart.fct_facility_day)    AS fd_sum_visits_before,
    (SELECT COUNT(*) FROM mart.fct_library_attendance) AS lv_rows_before;

BEGIN;

UPDATE audit.etl_watermark
SET last_value = TIMESTAMP '2026-05-09 21:00:00'
WHERE source_name = 'facility_daily';

UPDATE audit.etl_watermark
SET last_value = TIMESTAMP '2026-05-09 14:21:00'
WHERE source_name = 'library_visits';

-- Re-execute idempotent MERGE for facility_daily
WITH wm AS (
    SELECT last_value AS last_wm
    FROM audit.etl_watermark
    WHERE source_name = 'facility_daily'
),
clean_latest AS (
    SELECT DISTINCT ON (
        REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g'),
        pg_temp.safe_parse_date(d.usage_date)
    )
        REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g') AS facility_code,
        pg_temp.safe_parse_date(d.usage_date) AS usage_date,
        TRIM(d.visits)::INTEGER AS visits,
        COALESCE(NULLIF(TRIM(d.bookings), ''), '0')::INTEGER AS bookings,
        TRIM(d.hours_open)::NUMERIC(5,2) AS hours_open,
        TRIM(d.peak_occupancy)::INTEGER AS peak_occupancy,
        TRIM(d.updated_at)::TIMESTAMP AS source_updated_at
    FROM (SELECT DISTINCT * FROM src.facility_daily) d
    JOIN int.int_facilities f
      ON f.facility_code = REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g')
    CROSS JOIN wm
    WHERE TRIM(d.updated_at)::TIMESTAMP > wm.last_wm
      AND pg_temp.safe_parse_date(d.usage_date) IS NOT NULL
      AND EXTRACT(ISODOW FROM pg_temp.safe_parse_date(d.usage_date)) <> 7
      AND TRIM(d.visits) ~ '^-?[0-9]+$'
      AND TRIM(d.visits)::INTEGER >= 0
      AND NOT ((f.facility_type = 'LIBRARY' OR f.facility_code LIKE 'LIB-%')
               AND COALESCE(NULLIF(TRIM(d.bookings), ''), '0')::INTEGER > 0)
    ORDER BY
        REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g'),
        pg_temp.safe_parse_date(d.usage_date),
        TRIM(d.updated_at)::TIMESTAMP DESC
),
mart_source AS (
    SELECT
        df.facility_key,
        dd.date_key,
        dd.term_key,
        c.visits,
        c.bookings,
        c.hours_open,
        c.peak_occupancy,
        c.source_updated_at
    FROM clean_latest c
    JOIN mart.dim_facility df ON df.facility_code = c.facility_code AND df.is_current = TRUE
    JOIN shared.dim_date dd   ON dd.full_date = c.usage_date
)
MERGE INTO mart.fct_facility_day AS tgt
USING mart_source AS src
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
    INSERT (facility_key, date_key, term_key, visits, bookings, hours_open, peak_occupancy, source_updated_at)
    VALUES (src.facility_key, src.date_key, src.term_key, src.visits, src.bookings, src.hours_open, src.peak_occupancy, src.source_updated_at);

-- Re-execute idempotent MERGE for library_visits
WITH wm AS (
    SELECT last_value AS last_wm
    FROM audit.etl_watermark
    WHERE source_name = 'library_visits'
),
clean_latest AS (
    SELECT DISTINCT ON (TRIM(d.visit_id))
        TRIM(d.visit_id) AS visit_id,
        UPPER(TRIM(d.student_id)) AS student_id,
        REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g') AS facility_code,
        pg_temp.safe_parse_date(d.visit_date) AS visit_date,
        pg_temp.safe_parse_time(d.time_in) AS time_in,
        TRIM(d.recorded_at)::TIMESTAMP AS source_recorded_at
    FROM (SELECT DISTINCT * FROM src.library_visits) d
    JOIN int.int_facilities f
      ON f.facility_code = REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g')
    CROSS JOIN wm
    WHERE TRIM(d.recorded_at)::TIMESTAMP > wm.last_wm
      AND pg_temp.safe_parse_date(d.visit_date) IS NOT NULL
      AND pg_temp.safe_parse_time(d.time_in) IS NOT NULL
      AND EXTRACT(ISODOW FROM pg_temp.safe_parse_date(d.visit_date)) <> 7
      AND EXISTS (SELECT 1 FROM shared.dim_student ds WHERE ds.student_id = UPPER(TRIM(d.student_id)))
    ORDER BY TRIM(d.visit_id), TRIM(d.recorded_at)::TIMESTAMP DESC
),
mart_source AS (
    SELECT
        c.visit_id,
        dd.date_key,
        dd.term_key,
        ds.student_key,
        df.facility_key,
        vc.visit_context_key,
        c.time_in,
        c.source_recorded_at
    FROM clean_latest c
    JOIN shared.dim_date dd     ON dd.full_date = c.visit_date
    JOIN mart.dim_facility df   ON df.facility_code = c.facility_code AND df.is_current = TRUE
    JOIN shared.dim_student ds  ON ds.student_id = c.student_id
                               AND ds.valid_from <= c.visit_date
                               AND c.visit_date < ds.valid_to
    JOIN mart.dim_visit_context vc
      ON vc.time_of_day_band = CASE
            WHEN c.time_in >= TIME '08:00:00' AND c.time_in < TIME '12:00:00' THEN 'Morning'
            WHEN c.time_in >= TIME '12:00:00' AND c.time_in < TIME '17:00:00' THEN 'Afternoon'
            WHEN c.time_in >= TIME '17:00:00' AND c.time_in < TIME '20:00:00' THEN 'Evening'
         END
     AND vc.day_type = CASE WHEN EXTRACT(ISODOW FROM c.visit_date) = 6 THEN 'Saturday' ELSE 'Weekday' END
     AND vc.is_exam_week = dd.is_exam_week
)
MERGE INTO mart.fct_library_attendance AS tgt
USING mart_source AS src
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
    INSERT (visit_id, date_key, term_key, student_key, facility_key, visit_context_key, time_in, source_recorded_at)
    VALUES (src.visit_id, src.date_key, src.term_key, src.student_key, src.facility_key, src.visit_context_key, src.time_in, src.source_recorded_at);

-- Restore watermarks to post-File-02 high-water marks
UPDATE audit.etl_watermark
SET last_value = (SELECT MAX(updated_at) FROM int.int_facility_daily)
WHERE source_name = 'facility_daily';

UPDATE audit.etl_watermark
SET last_value = (SELECT MAX(recorded_at) FROM int.int_library_visits)
WHERE source_name = 'library_visits';

COMMIT;

-- Assert Case 2 Idempotency: Row counts and SUM(visits) must match 100%
SELECT
    'CASE_2_RESET_WM_RERUN' AS check_case,
    b.fd_rows_before,
    (SELECT COUNT(*) FROM mart.fct_facility_day) AS fd_rows_after,
    b.fd_sum_visits_before,
    (SELECT SUM(visits) FROM mart.fct_facility_day) AS fd_sum_visits_after,
    b.lv_rows_before,
    (SELECT COUNT(*) FROM mart.fct_library_attendance) AS lv_rows_after
FROM tmp_rerun_baseline b;