-- Group 6: Library and facilities use
-- Stages raw source tables verbatim, deduplicates exact duplicates, applies safe
-- standardization rules, routes unfixable rows to rej.*, loads typed rows
-- into int.*, and records Checklist 3.1 & 3.2 metrics in audit.load_log.

\set ON_ERROR_STOP on

BEGIN;

-- Step 1 (Checklist 3.1): Truncate and copy src.* into stg.* with zero modifications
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

-- Checklist 3.1 verification: prove src count = stg count (gap = 0)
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

-- Step 2 (Checklist 3.2): Reset int.* and rej.* for clean initial load
TRUNCATE TABLE
    int.int_facilities,
    int.int_facility_daily,
    int.int_library_visits,
    rej.rej_facility_daily,
    rej.rej_library_visits;

-- Step 2A: Deduplicate and standardize facilities into int.int_facilities
WITH dedup_facilities AS (
    SELECT DISTINCT *
    FROM stg.stg_facilities
),
cleaned_facilities AS (
    SELECT
        REGEXP_REPLACE(UPPER(TRIM(facility_code)), '\s+', '-', 'g') AS clean_facility_code,
        TRIM(facility_name) AS clean_facility_name,
        UPPER(TRIM(facility_type)) AS clean_facility_type,
        CASE
            WHEN TRIM(capacity) ~ '^[0-9]+$' THEN TRIM(capacity)::integer
            ELSE NULL
        END AS parsed_capacity,
        TRIM(building) AS clean_building
    FROM dedup_facilities
)
INSERT INTO int.int_facilities (
    facility_code,
    facility_name,
    facility_type,
    capacity,
    building
)
SELECT DISTINCT ON (clean_facility_code)
    clean_facility_code,
    clean_facility_name,
    clean_facility_type,
    parsed_capacity,
    clean_building
FROM cleaned_facilities
WHERE COALESCE(clean_facility_code, '') <> ''
  AND parsed_capacity IS NOT NULL
  AND parsed_capacity > 0
ORDER BY clean_facility_code;

-- Step 2B: Deduplicate, validate, and route facility_daily
-- File 01 expected counts: 1,741 src = 1,713 loaded + 12 rejected + 16 duplicates (gap = 0)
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
clean_fd_grain AS (
    SELECT DISTINCT ON (clean_facility_code, parsed_date)
        clean_facility_code   AS facility_code,
        parsed_date           AS usage_date,
        parsed_visits         AS visits,
        parsed_bookings       AS bookings,
        parsed_hours_open     AS hours_open,
        parsed_peak_occupancy AS peak_occupancy,
        parsed_updated_at     AS updated_at
    FROM classified_fd
    WHERE reject_reason IS NULL
    ORDER BY clean_facility_code, parsed_date, parsed_updated_at DESC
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
        facility_code,
        usage_date,
        visits,
        bookings,
        hours_open,
        peak_occupancy,
        updated_at
    FROM clean_fd_grain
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
    DATE '2026-05-10',
    r.src_cnt,
    (SELECT COUNT(*) FROM ins_int_fd),
    (SELECT COUNT(*) FROM ins_rej_fd),
    r.src_cnt - (SELECT COUNT(*) FROM dedup_fd)
FROM raw_counts r;

-- Step 2C: Deduplicate, validate, and route library_visits
-- File 01 expected counts: 6,794 src = 6,714 loaded + 20 rejected + 60 duplicates (gap = 0)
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
    FROM dedup_lv d
    LEFT JOIN int.int_facilities f
      ON f.facility_code = REGEXP_REPLACE(UPPER(TRIM(d.facility_code)), '\s+', '-', 'g')
),
classified_lv AS (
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
clean_lv_grain AS (
    SELECT DISTINCT ON (clean_visit_id)
        clean_visit_id      AS visit_id,
        clean_student_id    AS student_id,
        clean_facility_code AS facility_code,
        parsed_visit_date   AS visit_date,
        parsed_time_in      AS time_in,
        parsed_recorded_at  AS recorded_at
    FROM classified_lv
    WHERE reject_reason IS NULL
    ORDER BY clean_visit_id, parsed_recorded_at DESC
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
        visit_id,
        student_id,
        facility_code,
        visit_date,
        time_in,
        recorded_at
    FROM clean_lv_grain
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
    DATE '2026-05-10',
    r.src_cnt,
    (SELECT COUNT(*) FROM ins_int_lv),
    (SELECT COUNT(*) FROM ins_rej_lv),
    r.src_cnt - (SELECT COUNT(*) FROM dedup_lv)
FROM raw_counts r;

COMMIT;

-- Checklist 3.2: Load reconciliation and reject reason breakdown
SELECT
    load_id,
    source_name,
    load_type,
    load_date,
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

-- Checklist 3.2: Distinct rows touched by each safe standardization rule (deduplicated staging)
WITH dedup_fd AS (
    SELECT DISTINCT * FROM stg.stg_facility_daily
),
dedup_lv AS (
    SELECT DISTINCT * FROM stg.stg_library_visits
)
SELECT
    'facility_daily' AS source_table,
    COUNT(*) AS distinct_staged_rows,
    COUNT(*) FILTER (
        WHERE facility_code IS DISTINCT FROM REGEXP_REPLACE(UPPER(TRIM(facility_code)), '\s+', '-', 'g')
    ) AS facility_code_normalized,
    COUNT(*) FILTER (
        WHERE TRIM(usage_date) ~ '^(0[1-9]|1[0-2])/(0[1-9]|[12]\d|3[01])/\d{4}$'
           OR TRIM(usage_date) ~* '^(0[1-9]|[12]\d|3[01])-(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)-\d{4}$'
    ) AS mixed_date_format_parsed,
    0 AS student_id_normalized
FROM dedup_fd
UNION ALL
SELECT
    'library_visits' AS source_table,
    COUNT(*) AS distinct_staged_rows,
    COUNT(*) FILTER (
        WHERE facility_code IS DISTINCT FROM REGEXP_REPLACE(UPPER(TRIM(facility_code)), '\s+', '-', 'g')
    ) AS facility_code_normalized,
    COUNT(*) FILTER (
        WHERE TRIM(visit_date) ~ '^(0[1-9]|1[0-2])/(0[1-9]|[12]\d|3[01])/\d{4}$'
           OR TRIM(visit_date) ~* '^(0[1-9]|[12]\d|3[01])-(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)-\d{4}$'
    ) AS mixed_date_format_parsed,
    COUNT(*) FILTER (
        WHERE student_id IS DISTINCT FROM UPPER(TRIM(student_id))
    ) AS student_id_normalized
FROM dedup_lv;