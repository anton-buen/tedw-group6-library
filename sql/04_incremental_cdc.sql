-- Group 6: Library and facilities use
-- Runs Checklist 3.8 schema-drift check, applies File 02 incremental CDC updates
-- via PostgreSQL 16 TEMP TABLE + top-level MERGE INTO inside BEGIN ... COMMIT,
-- advances audit.etl_watermark, and verifies Checklist 3.9 two-case idempotency.
-- Run after source/02_library_changes.sql has been applied once.

\set ON_ERROR_STOP on

-- Part A (Checklist 3.8): Live src vs. stg schema-change check (FULL OUTER JOIN)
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

-- Part B: Print watermarks and corrected row before incremental CDC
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

-- Part C (Checklist 3.7): Transactional incremental CDC + top-level MERGE INTO
BEGIN;

-- Synchronize stg.* with live src.*
TRUNCATE TABLE stg.stg_facility_daily, stg.stg_library_visits;
INSERT INTO stg.stg_facility_daily SELECT * FROM src.facility_daily;
INSERT INTO stg.stg_library_visits SELECT * FROM src.library_visits;

-- 1. Stage, deduplicate, and classify facility_daily rows past watermark
CREATE TEMP TABLE tmp_fd_delta_raw ON COMMIT DROP AS
SELECT s.*
FROM stg.stg_facility_daily s
CROSS JOIN (
    SELECT last_value AS last_wm
    FROM audit.etl_watermark
    WHERE source_name = 'facility_daily'
) wm
WHERE CASE
    WHEN TRIM(s.updated_at) ~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])[ T]([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9](\.[0-9]+)?)?$' THEN
        CASE
            WHEN SUBSTRING(TRIM(s.updated_at), 6, 2) IN ('01','03','05','07','08','10','12')
              OR (SUBSTRING(TRIM(s.updated_at), 6, 2) IN ('04','06','09','11') AND SUBSTRING(TRIM(s.updated_at), 9, 2)::int <= 30)
              OR (
                  SUBSTRING(TRIM(s.updated_at), 6, 2) = '02'
                  AND SUBSTRING(TRIM(s.updated_at), 9, 2)::int <= CASE
                      WHEN (SUBSTRING(TRIM(s.updated_at), 1, 4)::int % 4 = 0
                        AND (SUBSTRING(TRIM(s.updated_at), 1, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(s.updated_at), 1, 4)::int % 400 = 0))
                      THEN 29 ELSE 28
                  END
              )
            THEN TRIM(s.updated_at)::timestamp
            ELSE NULL
        END
    ELSE NULL
END > wm.last_wm;

CREATE TEMP TABLE tmp_fd_dedup ON COMMIT DROP AS
SELECT DISTINCT *
FROM tmp_fd_delta_raw;

CREATE TEMP TABLE tmp_fd_classified ON COMMIT DROP AS
WITH staged_delta AS (
    SELECT
        d.*,
        REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g') AS clean_facility_code,
        CASE
            WHEN TRIM(d.usage_date) ~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$' THEN
                CASE
                    WHEN SUBSTRING(TRIM(d.usage_date), 6, 2) IN ('01','03','05','07','08','10','12')
                      OR (SUBSTRING(TRIM(d.usage_date), 6, 2) IN ('04','06','09','11') AND SUBSTRING(TRIM(d.usage_date), 9, 2)::int <= 30)
                      OR (
                          SUBSTRING(TRIM(d.usage_date), 6, 2) = '02'
                          AND SUBSTRING(TRIM(d.usage_date), 9, 2)::int <= CASE
                              WHEN (SUBSTRING(TRIM(d.usage_date), 1, 4)::int % 4 = 0
                                AND (SUBSTRING(TRIM(d.usage_date), 1, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(d.usage_date), 1, 4)::int % 400 = 0))
                              THEN 29 ELSE 28
                          END
                      )
                    THEN to_date(TRIM(d.usage_date), 'YYYY-MM-DD')
                    ELSE NULL
                END
            WHEN TRIM(d.usage_date) ~ '^(0[1-9]|1[0-2])/(0[1-9]|[12]\d|3[01])/\d{4}$' THEN
                CASE
                    WHEN SUBSTRING(TRIM(d.usage_date), 1, 2) IN ('01','03','05','07','08','10','12')
                      OR (SUBSTRING(TRIM(d.usage_date), 1, 2) IN ('04','06','09','11') AND SUBSTRING(TRIM(d.usage_date), 4, 2)::int <= 30)
                      OR (
                          SUBSTRING(TRIM(d.usage_date), 1, 2) = '02'
                          AND SUBSTRING(TRIM(d.usage_date), 4, 2)::int <= CASE
                              WHEN (SUBSTRING(TRIM(d.usage_date), 7, 4)::int % 4 = 0
                                AND (SUBSTRING(TRIM(d.usage_date), 7, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(d.usage_date), 7, 4)::int % 400 = 0))
                              THEN 29 ELSE 28
                          END
                      )
                    THEN to_date(TRIM(d.usage_date), 'MM/DD/YYYY')
                    ELSE NULL
                END
            WHEN TRIM(d.usage_date) ~* '^(0[1-9]|[12]\d|3[01])-(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)-\d{4}$' THEN
                CASE
                    WHEN LOWER(SUBSTRING(TRIM(d.usage_date), 4, 3)) IN ('jan','mar','may','jul','aug','oct','dec')
                      OR (LOWER(SUBSTRING(TRIM(d.usage_date), 4, 3)) IN ('apr','jun','sep','nov') AND SUBSTRING(TRIM(d.usage_date), 1, 2)::int <= 30)
                      OR (
                          LOWER(SUBSTRING(TRIM(d.usage_date), 4, 3)) = 'feb'
                          AND SUBSTRING(TRIM(d.usage_date), 1, 2)::int <= CASE
                              WHEN (SUBSTRING(TRIM(d.usage_date), 8, 4)::int % 4 = 0
                                AND (SUBSTRING(TRIM(d.usage_date), 8, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(d.usage_date), 8, 4)::int % 400 = 0))
                              THEN 29 ELSE 28
                          END
                      )
                    THEN to_date(INITCAP(TRIM(d.usage_date)), 'DD-Mon-YYYY')
                    ELSE NULL
                END
            ELSE NULL
        END AS parsed_date,
        CASE
            WHEN TRIM(d.visits) ~ '^[0-9]+$' THEN TRIM(d.visits)::integer
            ELSE NULL
        END AS parsed_visits,
        CASE
            WHEN COALESCE(NULLIF(TRIM(d.bookings), ''), '0') ~ '^[0-9]+$'
            THEN COALESCE(NULLIF(TRIM(d.bookings), ''), '0')::integer
            ELSE NULL
        END AS parsed_bookings,
        CASE
            WHEN TRIM(d.hours_open) ~ '^[0-9]+(\.[0-9]+)?$'
            THEN TRIM(d.hours_open)::numeric(5,2)
            ELSE NULL
        END AS parsed_hours_open,
        CASE
            WHEN TRIM(d.peak_occupancy) ~ '^[0-9]+$'
            THEN TRIM(d.peak_occupancy)::integer
            ELSE NULL
        END AS parsed_peak_occupancy,
        CASE
            WHEN TRIM(d.updated_at) ~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])[ T]([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9](\.[0-9]+)?)?$' THEN
                CASE
                    WHEN SUBSTRING(TRIM(d.updated_at), 6, 2) IN ('01','03','05','07','08','10','12')
                      OR (SUBSTRING(TRIM(d.updated_at), 6, 2) IN ('04','06','09','11') AND SUBSTRING(TRIM(d.updated_at), 9, 2)::int <= 30)
                      OR (
                          SUBSTRING(TRIM(d.updated_at), 6, 2) = '02'
                          AND SUBSTRING(TRIM(d.updated_at), 9, 2)::int <= CASE
                              WHEN (SUBSTRING(TRIM(d.updated_at), 1, 4)::int % 4 = 0
                                AND (SUBSTRING(TRIM(d.updated_at), 1, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(d.updated_at), 1, 4)::int % 400 = 0))
                              THEN 29 ELSE 28
                          END
                      )
                    THEN TRIM(d.updated_at)::timestamp
                    ELSE NULL
                END
            ELSE NULL
        END AS parsed_updated_at,
        f.facility_type
    FROM tmp_fd_dedup d
    LEFT JOIN int.int_facilities f
      ON f.facility_code = REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g')
)
SELECT
    s.*,
    CASE
        WHEN s.parsed_date IS NULL
            THEN 'invalid_date'
        WHEN NOT EXISTS (
            SELECT 1
            FROM shared.dim_date dd
            WHERE dd.full_date = s.parsed_date
        )
            THEN 'date_out_of_range'
        WHEN s.parsed_updated_at IS NULL
            THEN 'invalid_updated_at'
        WHEN s.clean_facility_code IS NULL OR s.facility_type IS NULL
            THEN 'unknown_facility_code'
        WHEN s.parsed_visits IS NULL
            THEN 'invalid_visits'
        WHEN s.parsed_bookings IS NULL
            THEN 'invalid_bookings'
        WHEN s.parsed_hours_open IS NULL OR s.parsed_hours_open <= 0
            THEN 'invalid_hours_open'
        WHEN s.parsed_peak_occupancy IS NULL
            THEN 'invalid_peak_occupancy'
        WHEN EXTRACT(ISODOW FROM s.parsed_date) = 7
            THEN 'closed_sunday'
        WHEN (s.facility_type = 'LIBRARY' OR s.clean_facility_code LIKE 'LIB-%')
         AND s.parsed_bookings > 0
            THEN 'library_bookings_not_allowed'
        ELSE NULL
    END AS reject_reason
FROM staged_delta s;

INSERT INTO rej.rej_facility_daily (
    facility_code,
    usage_date,
    visits,
    bookings,
    hours_open,
    peak_occupancy,
    updated_at,
    reject_reason
)
SELECT
    facility_code,
    usage_date,
    visits,
    bookings,
    hours_open,
    peak_occupancy,
    updated_at,
    reject_reason
FROM tmp_fd_classified
WHERE reject_reason IS NOT NULL;

CREATE TEMP TABLE tmp_fd_clean ON COMMIT DROP AS
SELECT DISTINCT ON (clean_facility_code, parsed_date)
    clean_facility_code   AS facility_code,
    parsed_date           AS usage_date,
    parsed_visits         AS visits,
    parsed_bookings       AS bookings,
    parsed_hours_open     AS hours_open,
    parsed_peak_occupancy AS peak_occupancy,
    parsed_updated_at     AS updated_at
FROM tmp_fd_classified
WHERE reject_reason IS NULL
ORDER BY clean_facility_code, parsed_date, parsed_updated_at DESC;

CREATE TEMP TABLE tmp_fd_mart_ready ON COMMIT DROP AS
SELECT
    df.facility_key,
    dd.date_key,
    dd.term_key,
    c.visits,
    c.bookings,
    c.hours_open,
    c.peak_occupancy,
    c.updated_at AS source_updated_at
FROM tmp_fd_clean c
JOIN mart.dim_facility df
  ON df.facility_code = c.facility_code
 AND df.is_current = TRUE
JOIN shared.dim_date dd
  ON dd.full_date = c.usage_date;

CREATE TEMP TABLE tmp_fd_cdc_stats ON COMMIT DROP AS
SELECT
    (SELECT COUNT(*) FROM tmp_fd_delta_raw) AS delta_raw_cnt,
    (SELECT COUNT(*) FROM tmp_fd_dedup)     AS dedup_cnt,
    COUNT(*) FILTER (WHERE tgt.facility_key IS NULL)     AS inserted_cnt,
    COUNT(*) FILTER (WHERE tgt.facility_key IS NOT NULL) AS updated_cnt,
    (SELECT COUNT(*) FROM tmp_fd_classified WHERE reject_reason IS NOT NULL) AS rejected_cnt
FROM tmp_fd_mart_ready s
LEFT JOIN mart.fct_facility_day tgt
  ON tgt.facility_key = s.facility_key
 AND tgt.date_key     = s.date_key;

MERGE INTO int.int_facility_daily AS tgt
USING tmp_fd_clean AS src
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
    VALUES (src.facility_code, src.usage_date, src.visits, src.bookings, src.hours_open, src.peak_occupancy, src.updated_at);

MERGE INTO mart.fct_facility_day AS tgt
USING tmp_fd_mart_ready AS src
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
    VALUES (src.facility_key, src.date_key, src.term_key, src.visits, src.bookings, src.hours_open, src.peak_occupancy, src.source_updated_at);

UPDATE audit.etl_watermark
SET last_value = COALESCE((SELECT MAX(updated_at) FROM tmp_fd_clean), last_value)
WHERE source_name = 'facility_daily';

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

-- 2. Stage, deduplicate, and classify library_visits rows past watermark
CREATE TEMP TABLE tmp_lv_delta_raw ON COMMIT DROP AS
SELECT s.*
FROM stg.stg_library_visits s
CROSS JOIN (
    SELECT last_value AS last_wm
    FROM audit.etl_watermark
    WHERE source_name = 'library_visits'
) wm
WHERE CASE
    WHEN TRIM(s.recorded_at) ~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])[ T]([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9](\.[0-9]+)?)?$' THEN
        CASE
            WHEN SUBSTRING(TRIM(s.recorded_at), 6, 2) IN ('01','03','05','07','08','10','12')
              OR (SUBSTRING(TRIM(s.recorded_at), 6, 2) IN ('04','06','09','11') AND SUBSTRING(TRIM(s.recorded_at), 9, 2)::int <= 30)
              OR (
                  SUBSTRING(TRIM(s.recorded_at), 6, 2) = '02'
                  AND SUBSTRING(TRIM(s.recorded_at), 9, 2)::int <= CASE
                      WHEN (SUBSTRING(TRIM(s.recorded_at), 1, 4)::int % 4 = 0
                        AND (SUBSTRING(TRIM(s.recorded_at), 1, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(s.recorded_at), 1, 4)::int % 400 = 0))
                      THEN 29 ELSE 28
                  END
              )
            THEN TRIM(s.recorded_at)::timestamp
            ELSE NULL
        END
    ELSE NULL
END > wm.last_wm;

CREATE TEMP TABLE tmp_lv_dedup ON COMMIT DROP AS
SELECT DISTINCT *
FROM tmp_lv_delta_raw;

CREATE TEMP TABLE tmp_lv_classified ON COMMIT DROP AS
WITH staged_delta AS (
    SELECT
        d.*,
        TRIM(d.visit_id) AS clean_visit_id,
        REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g') AS clean_facility_code,
        UPPER(TRIM(d.student_id)) AS clean_student_id,
        CASE
            WHEN TRIM(d.visit_date) ~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$' THEN
                CASE
                    WHEN SUBSTRING(TRIM(d.visit_date), 6, 2) IN ('01','03','05','07','08','10','12')
                      OR (SUBSTRING(TRIM(d.visit_date), 6, 2) IN ('04','06','09','11') AND SUBSTRING(TRIM(d.visit_date), 9, 2)::int <= 30)
                      OR (
                          SUBSTRING(TRIM(d.visit_date), 6, 2) = '02'
                          AND SUBSTRING(TRIM(d.visit_date), 9, 2)::int <= CASE
                              WHEN (SUBSTRING(TRIM(d.visit_date), 1, 4)::int % 4 = 0
                                AND (SUBSTRING(TRIM(d.visit_date), 1, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(d.visit_date), 1, 4)::int % 400 = 0))
                              THEN 29 ELSE 28
                          END
                      )
                    THEN to_date(TRIM(d.visit_date), 'YYYY-MM-DD')
                    ELSE NULL
                END
            WHEN TRIM(d.visit_date) ~ '^(0[1-9]|1[0-2])/(0[1-9]|[12]\d|3[01])/\d{4}$' THEN
                CASE
                    WHEN SUBSTRING(TRIM(d.visit_date), 1, 2) IN ('01','03','05','07','08','10','12')
                      OR (SUBSTRING(TRIM(d.visit_date), 1, 2) IN ('04','06','09','11') AND SUBSTRING(TRIM(d.visit_date), 4, 2)::int <= 30)
                      OR (
                          SUBSTRING(TRIM(d.visit_date), 1, 2) = '02'
                          AND SUBSTRING(TRIM(d.visit_date), 4, 2)::int <= CASE
                              WHEN (SUBSTRING(TRIM(d.visit_date), 7, 4)::int % 4 = 0
                                AND (SUBSTRING(TRIM(d.visit_date), 7, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(d.visit_date), 7, 4)::int % 400 = 0))
                              THEN 29 ELSE 28
                          END
                      )
                    THEN to_date(TRIM(d.visit_date), 'MM/DD/YYYY')
                    ELSE NULL
                END
            WHEN TRIM(d.visit_date) ~* '^(0[1-9]|[12]\d|3[01])-(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)-\d{4}$' THEN
                CASE
                    WHEN LOWER(SUBSTRING(TRIM(d.visit_date), 4, 3)) IN ('jan','mar','may','jul','aug','oct','dec')
                      OR (LOWER(SUBSTRING(TRIM(d.visit_date), 4, 3)) IN ('apr','jun','sep','nov') AND SUBSTRING(TRIM(d.visit_date), 1, 2)::int <= 30)
                      OR (
                          LOWER(SUBSTRING(TRIM(d.visit_date), 4, 3)) = 'feb'
                          AND SUBSTRING(TRIM(d.visit_date), 1, 2)::int <= CASE
                              WHEN (SUBSTRING(TRIM(d.visit_date), 8, 4)::int % 4 = 0
                                AND (SUBSTRING(TRIM(d.visit_date), 8, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(d.visit_date), 8, 4)::int % 400 = 0))
                              THEN 29 ELSE 28
                          END
                      )
                    THEN to_date(INITCAP(TRIM(d.visit_date)), 'DD-Mon-YYYY')
                    ELSE NULL
                END
            ELSE NULL
        END AS parsed_visit_date,
        CASE
            WHEN TRIM(d.time_in) ~ '^([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9](\.[0-9]+)?)?$'
            THEN TRIM(d.time_in)::time
            ELSE NULL
        END AS parsed_time_in,
        CASE
            WHEN TRIM(d.recorded_at) ~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])[ T]([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9](\.[0-9]+)?)?$' THEN
                CASE
                    WHEN SUBSTRING(TRIM(d.recorded_at), 6, 2) IN ('01','03','05','07','08','10','12')
                      OR (SUBSTRING(TRIM(d.recorded_at), 6, 2) IN ('04','06','09','11') AND SUBSTRING(TRIM(d.recorded_at), 9, 2)::int <= 30)
                      OR (
                          SUBSTRING(TRIM(d.recorded_at), 6, 2) = '02'
                          AND SUBSTRING(TRIM(d.recorded_at), 9, 2)::int <= CASE
                              WHEN (SUBSTRING(TRIM(d.recorded_at), 1, 4)::int % 4 = 0
                                AND (SUBSTRING(TRIM(d.recorded_at), 1, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(d.recorded_at), 1, 4)::int % 400 = 0))
                              THEN 29 ELSE 28
                          END
                      )
                    THEN TRIM(d.recorded_at)::timestamp
                    ELSE NULL
                END
            ELSE NULL
        END AS parsed_recorded_at,
        f.facility_type
    FROM tmp_lv_dedup d
    LEFT JOIN int.int_facilities f
      ON f.facility_code = REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g')
)
SELECT
    s.*,
    CASE
        WHEN COALESCE(s.clean_visit_id, '') = ''
            THEN 'invalid_visit_id'
        WHEN s.parsed_visit_date IS NULL
            THEN 'invalid_date'
        WHEN NOT EXISTS (
            SELECT 1
            FROM shared.dim_date dd
            WHERE dd.full_date = s.parsed_visit_date
        )
            THEN 'date_out_of_range'
        WHEN s.parsed_time_in IS NULL
            THEN 'invalid_time_in'
        WHEN s.parsed_time_in < TIME '08:00:00' OR s.parsed_time_in >= TIME '20:00:00'
            THEN 'outside_operating_hours'
        WHEN s.parsed_recorded_at IS NULL
            THEN 'invalid_recorded_at'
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
FROM staged_delta s;

INSERT INTO rej.rej_library_visits (
    visit_id,
    student_id,
    facility_code,
    visit_date,
    time_in,
    recorded_at,
    reject_reason
)
SELECT
    visit_id,
    student_id,
    facility_code,
    visit_date,
    time_in,
    recorded_at,
    reject_reason
FROM tmp_lv_classified
WHERE reject_reason IS NOT NULL;

CREATE TEMP TABLE tmp_lv_clean ON COMMIT DROP AS
SELECT DISTINCT ON (clean_visit_id)
    clean_visit_id      AS visit_id,
    clean_student_id    AS student_id,
    clean_facility_code AS facility_code,
    parsed_visit_date   AS visit_date,
    parsed_time_in      AS time_in,
    parsed_recorded_at  AS recorded_at
FROM tmp_lv_classified
WHERE reject_reason IS NULL
ORDER BY clean_visit_id, parsed_recorded_at DESC;

CREATE TEMP TABLE tmp_lv_mart_ready ON COMMIT DROP AS
SELECT
    c.visit_id,
    dd.date_key,
    dd.term_key,
    ds.student_key,
    df.facility_key,
    vc.visit_context_key,
    c.time_in,
    c.recorded_at AS source_recorded_at
FROM tmp_lv_clean c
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
 AND vc.is_exam_week = dd.is_exam_week;

CREATE TEMP TABLE tmp_lv_cdc_stats ON COMMIT DROP AS
SELECT
    (SELECT COUNT(*) FROM tmp_lv_delta_raw) AS delta_raw_cnt,
    (SELECT COUNT(*) FROM tmp_lv_dedup)     AS dedup_cnt,
    COUNT(*) FILTER (WHERE tgt.visit_id IS NULL)     AS inserted_cnt,
    COUNT(*) FILTER (WHERE tgt.visit_id IS NOT NULL) AS updated_cnt,
    (SELECT COUNT(*) FROM tmp_lv_classified WHERE reject_reason IS NOT NULL) AS rejected_cnt
FROM tmp_lv_mart_ready s
LEFT JOIN mart.fct_library_attendance tgt
  ON tgt.visit_id = s.visit_id;

MERGE INTO int.int_library_visits AS tgt
USING tmp_lv_clean AS src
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
    VALUES (src.visit_id, src.student_id, src.facility_code, src.visit_date, src.time_in, src.recorded_at);

MERGE INTO mart.fct_library_attendance AS tgt
USING tmp_lv_mart_ready AS src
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
    );

UPDATE audit.etl_watermark
SET last_value = COALESCE((SELECT MAX(recorded_at) FROM tmp_lv_clean), last_value)
WHERE source_name = 'library_visits';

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

-- Part D: Post-CDC watermarks, corrected row proof, and end-to-end reconciliation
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

WITH audit_counts AS (
    SELECT
        'facility_daily' AS entity,
        (SELECT COUNT(*) FROM src.facility_daily) AS src_rows,
        (SELECT COUNT(*) FROM (SELECT DISTINCT * FROM src.facility_daily) d) AS distinct_src_rows,
        (SELECT COUNT(*) FROM mart.fct_facility_day) AS mart_rows,
        (SELECT COUNT(*) FROM rej.rej_facility_daily) AS rej_rows
    UNION ALL
    SELECT
        'library_visits' AS entity,
        (SELECT COUNT(*) FROM src.library_visits) AS src_rows,
        (SELECT COUNT(*) FROM (SELECT DISTINCT * FROM src.library_visits) d) AS distinct_src_rows,
        (SELECT COUNT(*) FROM mart.fct_library_attendance) AS mart_rows,
        (SELECT COUNT(*) FROM rej.rej_library_visits) AS rej_rows
)
SELECT
    entity,
    src_rows,
    mart_rows,
    rej_rows,
    (src_rows - distinct_src_rows) AS dup_removed,
    src_rows - (mart_rows + rej_rows + (src_rows - distinct_src_rows)) AS gap
FROM audit_counts;

-- Part E (Checklist 3.9): Two-case idempotent rerun check
-- Case 1: Immediate rerun -> 0 pending rows at current watermark
SELECT
    'CASE_1_IMMEDIATE_RERUN' AS check_case,
    (SELECT COUNT(*)
     FROM src.facility_daily
     WHERE CASE
         WHEN TRIM(updated_at) ~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])[ T]([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9](\.[0-9]+)?)?$' THEN
             CASE
                 WHEN SUBSTRING(TRIM(updated_at), 6, 2) IN ('01','03','05','07','08','10','12')
                   OR (SUBSTRING(TRIM(updated_at), 6, 2) IN ('04','06','09','11') AND SUBSTRING(TRIM(updated_at), 9, 2)::int <= 30)
                   OR (
                       SUBSTRING(TRIM(updated_at), 6, 2) = '02'
                       AND SUBSTRING(TRIM(updated_at), 9, 2)::int <= CASE
                           WHEN (SUBSTRING(TRIM(updated_at), 1, 4)::int % 4 = 0
                             AND (SUBSTRING(TRIM(updated_at), 1, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(updated_at), 1, 4)::int % 400 = 0))
                           THEN 29 ELSE 28
                       END
                   )
                 THEN TRIM(updated_at)::timestamp
                 ELSE NULL
             END
         ELSE NULL
     END > (SELECT last_value FROM audit.etl_watermark WHERE source_name = 'facility_daily')
    ) AS pending_facility_daily,
    (SELECT COUNT(*)
     FROM src.library_visits
     WHERE CASE
         WHEN TRIM(recorded_at) ~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])[ T]([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9](\.[0-9]+)?)?$' THEN
             CASE
                 WHEN SUBSTRING(TRIM(recorded_at), 6, 2) IN ('01','03','05','07','08','10','12')
                   OR (SUBSTRING(TRIM(recorded_at), 6, 2) IN ('04','06','09','11') AND SUBSTRING(TRIM(recorded_at), 9, 2)::int <= 30)
                   OR (
                       SUBSTRING(TRIM(recorded_at), 6, 2) = '02'
                       AND SUBSTRING(TRIM(recorded_at), 9, 2)::int <= CASE
                           WHEN (SUBSTRING(TRIM(recorded_at), 1, 4)::int % 4 = 0
                             AND (SUBSTRING(TRIM(recorded_at), 1, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(recorded_at), 1, 4)::int % 400 = 0))
                           THEN 29 ELSE 28
                       END
                   )
                 THEN TRIM(recorded_at)::timestamp
                 ELSE NULL
             END
         ELSE NULL
     END > (SELECT last_value FROM audit.etl_watermark WHERE source_name = 'library_visits')
    ) AS pending_library_visits;

-- Case 2: Reset-watermark rerun -> identical row counts and SUM(visits)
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

CREATE TEMP TABLE tmp_rerun_fd_mart ON COMMIT DROP AS
WITH dedup_fd AS (
    SELECT DISTINCT * FROM src.facility_daily
),
parsed_fd AS (
    SELECT
        REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g') AS facility_code,
        CASE
            WHEN TRIM(d.usage_date) ~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$' THEN
                CASE
                    WHEN SUBSTRING(TRIM(d.usage_date), 6, 2) IN ('01','03','05','07','08','10','12')
                      OR (SUBSTRING(TRIM(d.usage_date), 6, 2) IN ('04','06','09','11') AND SUBSTRING(TRIM(d.usage_date), 9, 2)::int <= 30)
                      OR (
                          SUBSTRING(TRIM(d.usage_date), 6, 2) = '02'
                          AND SUBSTRING(TRIM(d.usage_date), 9, 2)::int <= CASE
                              WHEN (SUBSTRING(TRIM(d.usage_date), 1, 4)::int % 4 = 0
                                AND (SUBSTRING(TRIM(d.usage_date), 1, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(d.usage_date), 1, 4)::int % 400 = 0))
                              THEN 29 ELSE 28
                          END
                      )
                    THEN to_date(TRIM(d.usage_date), 'YYYY-MM-DD')
                    ELSE NULL
                END
            WHEN TRIM(d.usage_date) ~ '^(0[1-9]|1[0-2])/(0[1-9]|[12]\d|3[01])/\d{4}$' THEN
                CASE
                    WHEN SUBSTRING(TRIM(d.usage_date), 1, 2) IN ('01','03','05','07','08','10','12')
                      OR (SUBSTRING(TRIM(d.usage_date), 1, 2) IN ('04','06','09','11') AND SUBSTRING(TRIM(d.usage_date), 4, 2)::int <= 30)
                      OR (
                          SUBSTRING(TRIM(d.usage_date), 1, 2) = '02'
                          AND SUBSTRING(TRIM(d.usage_date), 4, 2)::int <= CASE
                              WHEN (SUBSTRING(TRIM(d.usage_date), 7, 4)::int % 4 = 0
                                AND (SUBSTRING(TRIM(d.usage_date), 7, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(d.usage_date), 7, 4)::int % 400 = 0))
                              THEN 29 ELSE 28
                          END
                      )
                    THEN to_date(TRIM(d.usage_date), 'MM/DD/YYYY')
                    ELSE NULL
                END
            WHEN TRIM(d.usage_date) ~* '^(0[1-9]|[12]\d|3[01])-(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)-\d{4}$' THEN
                CASE
                    WHEN LOWER(SUBSTRING(TRIM(d.usage_date), 4, 3)) IN ('jan','mar','may','jul','aug','oct','dec')
                      OR (LOWER(SUBSTRING(TRIM(d.usage_date), 4, 3)) IN ('apr','jun','sep','nov') AND SUBSTRING(TRIM(d.usage_date), 1, 2)::int <= 30)
                      OR (
                          LOWER(SUBSTRING(TRIM(d.usage_date), 4, 3)) = 'feb'
                          AND SUBSTRING(TRIM(d.usage_date), 1, 2)::int <= CASE
                              WHEN (SUBSTRING(TRIM(d.usage_date), 8, 4)::int % 4 = 0
                                AND (SUBSTRING(TRIM(d.usage_date), 8, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(d.usage_date), 8, 4)::int % 400 = 0))
                              THEN 29 ELSE 28
                          END
                      )
                    THEN to_date(INITCAP(TRIM(d.usage_date)), 'DD-Mon-YYYY')
                    ELSE NULL
                END
            ELSE NULL
        END AS usage_date,
        CASE
            WHEN TRIM(d.visits) ~ '^[0-9]+$' THEN TRIM(d.visits)::integer
            ELSE NULL
        END AS parsed_visits,
        CASE
            WHEN COALESCE(NULLIF(TRIM(d.bookings), ''), '0') ~ '^[0-9]+$'
            THEN COALESCE(NULLIF(TRIM(d.bookings), ''), '0')::integer
            ELSE NULL
        END AS parsed_bookings,
        CASE
            WHEN TRIM(d.hours_open) ~ '^[0-9]+(\.[0-9]+)?$'
            THEN TRIM(d.hours_open)::numeric(5,2)
            ELSE NULL
        END AS parsed_hours_open,
        CASE
            WHEN TRIM(d.peak_occupancy) ~ '^[0-9]+$'
            THEN TRIM(d.peak_occupancy)::integer
            ELSE NULL
        END AS parsed_peak_occupancy,
        CASE
            WHEN TRIM(d.updated_at) ~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])[ T]([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9](\.[0-9]+)?)?$' THEN
                CASE
                    WHEN SUBSTRING(TRIM(d.updated_at), 6, 2) IN ('01','03','05','07','08','10','12')
                      OR (SUBSTRING(TRIM(d.updated_at), 6, 2) IN ('04','06','09','11') AND SUBSTRING(TRIM(d.updated_at), 9, 2)::int <= 30)
                      OR (
                          SUBSTRING(TRIM(d.updated_at), 6, 2) = '02'
                          AND SUBSTRING(TRIM(d.updated_at), 9, 2)::int <= CASE
                              WHEN (SUBSTRING(TRIM(d.updated_at), 1, 4)::int % 4 = 0
                                AND (SUBSTRING(TRIM(d.updated_at), 1, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(d.updated_at), 1, 4)::int % 400 = 0))
                              THEN 29 ELSE 28
                          END
                      )
                    THEN TRIM(d.updated_at)::timestamp
                    ELSE NULL
                END
            ELSE NULL
        END AS source_updated_at
    FROM dedup_fd d
),
clean_latest AS (
    SELECT DISTINCT ON (p.facility_code, p.usage_date)
        p.facility_code,
        p.usage_date,
        p.parsed_visits         AS visits,
        p.parsed_bookings       AS bookings,
        p.parsed_hours_open     AS hours_open,
        p.parsed_peak_occupancy AS peak_occupancy,
        p.source_updated_at
    FROM parsed_fd p
    JOIN int.int_facilities f
      ON f.facility_code = p.facility_code
    CROSS JOIN (
        SELECT last_value AS last_wm
        FROM audit.etl_watermark
        WHERE source_name = 'facility_daily'
    ) wm
    WHERE p.source_updated_at IS NOT NULL
      AND p.source_updated_at > wm.last_wm
      AND p.usage_date IS NOT NULL
      AND EXTRACT(ISODOW FROM p.usage_date) <> 7
      AND p.parsed_visits IS NOT NULL
      AND p.parsed_bookings IS NOT NULL
      AND p.parsed_hours_open IS NOT NULL
      AND p.parsed_hours_open > 0
      AND p.parsed_peak_occupancy IS NOT NULL
      AND NOT ((f.facility_type = 'LIBRARY' OR f.facility_code LIKE 'LIB-%')
               AND p.parsed_bookings > 0)
    ORDER BY p.facility_code, p.usage_date, p.source_updated_at DESC
)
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
JOIN shared.dim_date dd   ON dd.full_date = c.usage_date;

MERGE INTO mart.fct_facility_day AS tgt
USING tmp_rerun_fd_mart AS src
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

CREATE TEMP TABLE tmp_rerun_lv_mart ON COMMIT DROP AS
WITH dedup_lv AS (
    SELECT DISTINCT * FROM src.library_visits
),
parsed_lv AS (
    SELECT
        TRIM(d.visit_id) AS visit_id,
        UPPER(TRIM(d.student_id)) AS student_id,
        REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g') AS facility_code,
        CASE
            WHEN TRIM(d.visit_date) ~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$' THEN
                CASE
                    WHEN SUBSTRING(TRIM(d.visit_date), 6, 2) IN ('01','03','05','07','08','10','12')
                      OR (SUBSTRING(TRIM(d.visit_date), 6, 2) IN ('04','06','09','11') AND SUBSTRING(TRIM(d.visit_date), 9, 2)::int <= 30)
                      OR (
                          SUBSTRING(TRIM(d.visit_date), 6, 2) = '02'
                          AND SUBSTRING(TRIM(d.visit_date), 9, 2)::int <= CASE
                              WHEN (SUBSTRING(TRIM(d.visit_date), 1, 4)::int % 4 = 0
                                AND (SUBSTRING(TRIM(d.visit_date), 1, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(d.visit_date), 1, 4)::int % 400 = 0))
                              THEN 29 ELSE 28
                          END
                      )
                    THEN to_date(TRIM(d.visit_date), 'YYYY-MM-DD')
                    ELSE NULL
                END
            WHEN TRIM(d.visit_date) ~ '^(0[1-9]|1[0-2])/(0[1-9]|[12]\d|3[01])/\d{4}$' THEN
                CASE
                    WHEN SUBSTRING(TRIM(d.visit_date), 1, 2) IN ('01','03','05','07','08','10','12')
                      OR (SUBSTRING(TRIM(d.visit_date), 1, 2) IN ('04','06','09','11') AND SUBSTRING(TRIM(d.visit_date), 4, 2)::int <= 30)
                      OR (
                          SUBSTRING(TRIM(d.visit_date), 1, 2) = '02'
                          AND SUBSTRING(TRIM(d.visit_date), 4, 2)::int <= CASE
                              WHEN (SUBSTRING(TRIM(d.visit_date), 7, 4)::int % 4 = 0
                                AND (SUBSTRING(TRIM(d.visit_date), 7, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(d.visit_date), 7, 4)::int % 400 = 0))
                              THEN 29 ELSE 28
                          END
                      )
                    THEN to_date(TRIM(d.visit_date), 'MM/DD/YYYY')
                    ELSE NULL
                END
            WHEN TRIM(d.visit_date) ~* '^(0[1-9]|[12]\d|3[01])-(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)-\d{4}$' THEN
                CASE
                    WHEN LOWER(SUBSTRING(TRIM(d.visit_date), 4, 3)) IN ('jan','mar','may','jul','aug','oct','dec')
                      OR (LOWER(SUBSTRING(TRIM(d.visit_date), 4, 3)) IN ('apr','jun','sep','nov') AND SUBSTRING(TRIM(d.visit_date), 1, 2)::int <= 30)
                      OR (
                          LOWER(SUBSTRING(TRIM(d.visit_date), 4, 3)) = 'feb'
                          AND SUBSTRING(TRIM(d.visit_date), 1, 2)::int <= CASE
                              WHEN (SUBSTRING(TRIM(d.visit_date), 8, 4)::int % 4 = 0
                                AND (SUBSTRING(TRIM(d.visit_date), 8, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(d.visit_date), 8, 4)::int % 400 = 0))
                              THEN 29 ELSE 28
                          END
                      )
                    THEN to_date(INITCAP(TRIM(d.visit_date)), 'DD-Mon-YYYY')
                    ELSE NULL
                END
            ELSE NULL
        END AS visit_date,
        CASE
            WHEN TRIM(d.time_in) ~ '^([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9](\.[0-9]+)?)?$'
            THEN TRIM(d.time_in)::time
            ELSE NULL
        END AS time_in,
        CASE
            WHEN TRIM(d.recorded_at) ~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])[ T]([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9](\.[0-9]+)?)?$' THEN
                CASE
                    WHEN SUBSTRING(TRIM(d.recorded_at), 6, 2) IN ('01','03','05','07','08','10','12')
                      OR (SUBSTRING(TRIM(d.recorded_at), 6, 2) IN ('04','06','09','11') AND SUBSTRING(TRIM(d.recorded_at), 9, 2)::int <= 30)
                      OR (
                          SUBSTRING(TRIM(d.recorded_at), 6, 2) = '02'
                          AND SUBSTRING(TRIM(d.recorded_at), 9, 2)::int <= CASE
                              WHEN (SUBSTRING(TRIM(d.recorded_at), 1, 4)::int % 4 = 0
                                AND (SUBSTRING(TRIM(d.recorded_at), 1, 4)::int % 100 <> 0 OR SUBSTRING(TRIM(d.recorded_at), 1, 4)::int % 400 = 0))
                              THEN 29 ELSE 28
                          END
                      )
                    THEN TRIM(d.recorded_at)::timestamp
                    ELSE NULL
                END
            ELSE NULL
        END AS source_recorded_at
    FROM dedup_lv d
),
clean_latest AS (
    SELECT DISTINCT ON (p.visit_id)
        p.visit_id,
        p.student_id,
        p.facility_code,
        p.visit_date,
        p.time_in,
        p.source_recorded_at
    FROM parsed_lv p
    JOIN int.int_facilities f
      ON f.facility_code = p.facility_code
    CROSS JOIN (
        SELECT last_value AS last_wm
        FROM audit.etl_watermark
        WHERE source_name = 'library_visits'
    ) wm
    WHERE COALESCE(p.visit_id, '') <> ''
      AND p.source_recorded_at IS NOT NULL
      AND p.source_recorded_at > wm.last_wm
      AND p.visit_date IS NOT NULL
      AND p.time_in IS NOT NULL
      AND p.time_in >= TIME '08:00:00'
      AND p.time_in < TIME '20:00:00'
      AND EXTRACT(ISODOW FROM p.visit_date) <> 7
      AND EXISTS (SELECT 1 FROM shared.dim_student ds WHERE ds.student_id = p.student_id)
    ORDER BY p.visit_id, p.source_recorded_at DESC
)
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
 AND vc.is_exam_week = dd.is_exam_week;

MERGE INTO mart.fct_library_attendance AS tgt
USING tmp_rerun_lv_mart AS src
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

UPDATE audit.etl_watermark
SET last_value = COALESCE((SELECT MAX(updated_at) FROM int.int_facility_daily), last_value)
WHERE source_name = 'facility_daily';

UPDATE audit.etl_watermark
SET last_value = COALESCE((SELECT MAX(recorded_at) FROM int.int_library_visits), last_value)
WHERE source_name = 'library_visits';

COMMIT;

-- Assert Case 2 idempotency: row counts and SUM(visits) must match baseline identically
SELECT
    'CASE_2_RESET_WM_RERUN' AS check_case,
    b.fd_rows_before,
    (SELECT COUNT(*) FROM mart.fct_facility_day) AS fd_rows_after,
    b.fd_sum_visits_before,
    (SELECT SUM(visits) FROM mart.fct_facility_day) AS fd_sum_visits_after,
    b.lv_rows_before,
    (SELECT COUNT(*) FROM mart.fct_library_attendance) AS lv_rows_after
FROM tmp_rerun_baseline b;