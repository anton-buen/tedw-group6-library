-- ============================================================================
-- File: sql/01_stage_and_clean.sql
-- Branch: feat/02-etl-pipeline
-- Covers: Checklist 3.1 (Staging Counts), Checklist 3.2 (Cleaning & Rejects)
-- ============================================================================

\set ON_ERROR_STOP on

BEGIN;

-- ----------------------------------------------------------------------------
-- Helpers: Safe date (YYYY-MM-DD, MM/DD/YYYY, DD-Mon-YYYY) and time parsers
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

-- ----------------------------------------------------------------------------
-- Step 1 (Checklist 3.1): Truncate & copy src.* -> stg.* with zero modifications
-- ----------------------------------------------------------------------------
TRUNCATE TABLE
    stg.stg_facilities,
    stg.stg_facility_daily,
    stg.stg_library_visits;

INSERT INTO stg.stg_facilities
SELECT * FROM src.facilities;

INSERT INTO stg.stg_facility_daily
SELECT * FROM src.facility_daily;

INSERT INTO stg.stg_library_visits
SELECT * FROM src.library_visits;

-- Checklist 3.1 Verification: Prove src count = stg count (gap = 0)
SELECT
    table_name,
    src_count,
    stg_count,
    (src_count - stg_count) AS gap
FROM (
    SELECT 'facilities' AS table_name,
           (SELECT COUNT(*) FROM src.facilities) AS src_count,
           (SELECT COUNT(*) FROM stg.stg_facilities) AS stg_count
    UNION ALL
    SELECT 'facility_daily',
           (SELECT COUNT(*) FROM src.facility_daily),
           (SELECT COUNT(*) FROM stg.stg_facility_daily)
    UNION ALL
    SELECT 'library_visits',
           (SELECT COUNT(*) FROM src.library_visits),
           (SELECT COUNT(*) FROM stg.stg_library_visits)
) counts;

-- ----------------------------------------------------------------------------
-- Step 2 (Checklist 3.2): Reset int.* and rej.* for clean initial load
-- ----------------------------------------------------------------------------
TRUNCATE TABLE
    int.int_facilities,
    int.int_facility_daily,
    int.int_library_visits,
    rej.rej_facility_daily,
    rej.rej_library_visits;

-- ----------------------------------------------------------------------------
-- Step 2A: Deduplicate & standardize facilities -> int.int_facilities
-- ----------------------------------------------------------------------------
WITH dedup_facilities AS (
    SELECT DISTINCT *
    FROM stg.stg_facilities
)
INSERT INTO int.int_facilities (
    facility_code,
    facility_name,
    facility_type,
    capacity,
    building
)
SELECT
    REGEXP_REPLACE(UPPER(TRIM(facility_code)), '\s+', '-', 'g') AS facility_code,
    TRIM(facility_name) AS facility_name,
    UPPER(TRIM(facility_type)) AS facility_type,
    TRIM(capacity)::INTEGER AS capacity,
    TRIM(building) AS building
FROM dedup_facilities
WHERE TRIM(COALESCE(facility_code, '')) <> '';

-- ----------------------------------------------------------------------------
-- Step 2B: Deduplicate, validate, and route facility_daily
-- Audit Gate Target (File 01):
--   1,741 src = 1,713 loaded + 12 rejected (5 unknown facility, 7 invalid visits)
--               + 16 exact duplicates removed (gap = 0)
-- ----------------------------------------------------------------------------
WITH raw_counts AS (
    SELECT COUNT(*) AS src_cnt
    FROM stg.stg_facility_daily
),
dedup_fd AS (
    SELECT DISTINCT *
    FROM stg.stg_facility_daily
),
staged_fd AS (
    SELECT
        d.*,
        REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g') AS clean_facility_code,
        pg_temp.safe_parse_date(d.usage_date) AS parsed_date,
        TRIM(d.visits) AS raw_visits,
        COALESCE(NULLIF(TRIM(d.bookings), ''), '0') AS raw_bookings,
        TRIM(d.hours_open) AS raw_hours_open,
        TRIM(d.peak_occupancy) AS raw_peak_occupancy,
        f.facility_type
    FROM dedup_fd d
    LEFT JOIN int.int_facilities f
        ON f.facility_code = REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g')
),
classified_fd AS (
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
    FROM staged_fd s
),
ins_rej_fd AS (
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
    FROM classified_fd
    WHERE reject_reason IS NOT NULL
    RETURNING 1
),
ins_int_fd AS (
    INSERT INTO int.int_facility_daily (
        facility_code,
        usage_date,
        visits,
        bookings,
        hours_open,
        peak_occupancy,
        updated_at
    )
    SELECT
        clean_facility_code,
        parsed_date,
        raw_visits::INTEGER,
        raw_bookings::INTEGER,
        raw_hours_open::NUMERIC(5,2),
        raw_peak_occupancy::INTEGER,
        TRIM(updated_at)::TIMESTAMP
    FROM classified_fd
    WHERE reject_reason IS NULL
    RETURNING 1
)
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
    'INITIAL',
    CURRENT_DATE,
    r.src_cnt,
    (SELECT COUNT(*) FROM ins_int_fd),
    (SELECT COUNT(*) FROM ins_rej_fd),
    r.src_cnt - (SELECT COUNT(*) FROM dedup_fd)
FROM raw_counts r;

-- ----------------------------------------------------------------------------
-- Step 2C: Deduplicate, validate, and route library_visits
-- Audit Gate Target (File 01):
--   6,794 src = 6,714 loaded + 20 rejected (unknown_student_id)
--               + 60 exact duplicates removed (gap = 0)
-- ----------------------------------------------------------------------------
WITH raw_counts AS (
    SELECT COUNT(*) AS src_cnt
    FROM stg.stg_library_visits
),
dedup_lv AS (
    SELECT DISTINCT *
    FROM stg.stg_library_visits
),
staged_lv AS (
    SELECT
        d.*,
        REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g') AS clean_facility_code,
        UPPER(TRIM(d.student_id)) AS clean_student_id,
        pg_temp.safe_parse_date(d.visit_date) AS parsed_visit_date,
        pg_temp.safe_parse_time(d.time_in) AS parsed_time_in,
        f.facility_type
    FROM dedup_lv d
    LEFT JOIN int.int_facilities f
        ON f.facility_code = REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g')
),
classified_lv AS (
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
    FROM staged_lv s
),
ins_rej_lv AS (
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
    FROM classified_lv
    WHERE reject_reason IS NOT NULL
    RETURNING 1
),
ins_int_lv AS (
    INSERT INTO int.int_library_visits (
        visit_id,
        student_id,
        facility_code,
        visit_date,
        time_in,
        recorded_at
    )
    SELECT
        TRIM(visit_id),
        clean_student_id,
        clean_facility_code,
        parsed_visit_date,
        parsed_time_in,
        TRIM(recorded_at)::TIMESTAMP
    FROM classified_lv
    WHERE reject_reason IS NULL
    RETURNING 1
)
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
    'INITIAL',
    CURRENT_DATE,
    r.src_cnt,
    (SELECT COUNT(*) FROM ins_int_lv),
    (SELECT COUNT(*) FROM ins_rej_lv),
    r.src_cnt - (SELECT COUNT(*) FROM dedup_lv)
FROM raw_counts r;

COMMIT;

-- ----------------------------------------------------------------------------
-- Audit Gate Summary & Reject Reason Breakdown (Checklist 3.2)
-- ----------------------------------------------------------------------------
SELECT
    load_id,
    source_name,
    load_type,
    source_rows,
    loaded_rows,
    rejected_rows,
    duplicates_removed,
    source_rows - (loaded_rows + rejected_rows + duplicates_removed) AS gap
FROM audit.load_log
WHERE load_type = 'INITIAL'
ORDER BY load_id;

SELECT 'rej_facility_daily' AS reject_table, reject_reason, COUNT(*) AS row_count
FROM rej.rej_facility_daily
GROUP BY reject_reason
UNION ALL
SELECT 'rej_library_visits' AS reject_table, reject_reason, COUNT(*) AS row_count
FROM rej.rej_library_visits
GROUP BY reject_reason
ORDER BY reject_table, reject_reason;