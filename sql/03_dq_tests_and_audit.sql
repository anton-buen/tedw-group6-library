-- Group 6: Library and facilities use
-- File: sql/03_dq_tests_and_audit.sql
-- Role: Data Steward (Althea Kate Fian) - Checklist Items 3.4, 3.5, 3.6
-- Runs all 5 Data Quality test dimensions, raises freshness alerts,
-- and outputs audit reconciliation and reject reason summaries.

\set ON_ERROR_STOP on
SET client_min_messages = warning;

BEGIN;

-- Clear prior run results so re-running this audit script stays idempotent
TRUNCATE TABLE audit.test_result;
TRUNCATE TABLE audit.alert;

-- ============================================================================
-- 1. FIVE DATA QUALITY TEST DIMENSIONS -> audit.test_result
-- ============================================================================

-- Dimension 1: COMPLETENESS
-- Rule: Every active facility must have 1 daily row for every open day
-- (Monday to Saturday) within the active term date range up to load date (2026-05-10).
INSERT INTO audit.test_result (test, dimension, failing_rows)
SELECT
    'completeness_facility_open_days' AS test,
    'Completeness' AS dimension,
    COUNT(*)::integer AS failing_rows
FROM mart.dim_facility df
CROSS JOIN shared.dim_date dd
WHERE df.is_current = true
  AND dd.term_key IN (SELECT DISTINCT term_key FROM mart.fct_facility_day)
  AND dd.full_date <= DATE '2026-05-10'
  AND EXTRACT(ISODOW FROM dd.full_date) BETWEEN 1 AND 6 -- Monday (1) to Saturday (6)
  AND NOT EXISTS (
      SELECT 1
      FROM mart.fct_facility_day f
      WHERE f.facility_key = df.facility_key
        AND f.date_key = dd.date_key
  );

-- Dimension 2: VALIDITY
-- Rule: Non-negative counts, valid open hours (> 0), and bookings = 0 for LIBRARY facilities.
INSERT INTO audit.test_result (test, dimension, failing_rows)
SELECT
    'validity_daily_measures_and_library_bookings' AS test,
    'Validity' AS dimension,
    COUNT(*)::integer AS failing_rows
FROM mart.fct_facility_day f
JOIN mart.dim_facility df ON df.facility_key = f.facility_key
WHERE f.visits < 0
   OR f.bookings < 0
   OR f.hours_open <= 0
   OR f.peak_occupancy < 0
   OR (df.facility_type = 'LIBRARY' AND f.bookings <> 0);

-- Dimension 3: UNIQUENESS
-- Rule: No duplicate (facility_key, date_key) in fct_facility_day
-- and no duplicate visit_id in fct_library_attendance.
INSERT INTO audit.test_result (test, dimension, failing_rows)
SELECT
    'uniqueness_fact_natural_keys' AS test,
    'Uniqueness' AS dimension,
    (
        COALESCE((
            SELECT COUNT(*) FROM (
                SELECT facility_key, date_key
                FROM mart.fct_facility_day
                GROUP BY facility_key, date_key
                HAVING COUNT(*) > 1
            ) dup_daily
        ), 0)
        +
        COALESCE((
            SELECT COUNT(*) FROM (
                SELECT visit_id
                FROM mart.fct_library_attendance
                GROUP BY visit_id
                HAVING COUNT(*) > 1
            ) dup_visits
        ), 0)
    )::integer AS failing_rows;

-- Dimension 4: CONSISTENCY
-- Rule: Total gate visits (fct_facility_day.visits) must be >= student ID-tap visits
-- (COUNT in fct_library_attendance) for the same facility and date.
INSERT INTO audit.test_result (test, dimension, failing_rows)
WITH tap_counts AS (
    SELECT facility_key, date_key, COUNT(*) AS student_taps
    FROM mart.fct_library_attendance
    GROUP BY facility_key, date_key
)
SELECT
    'consistency_gate_visits_ge_student_taps' AS test,
    'Consistency' AS dimension,
    COUNT(*)::integer AS failing_rows
FROM mart.fct_facility_day f
JOIN tap_counts tc
  ON tc.facility_key = f.facility_key
 AND tc.date_key = f.date_key
WHERE f.visits < tc.student_taps;

-- Dimension 5: FRESHNESS
-- Rule: A facility whose newest daily row is more than 2 days older than
-- the load date (2026-05-10) is stale (i.e., latest_date < 2026-05-08).
INSERT INTO audit.test_result (test, dimension, failing_rows)
WITH facility_latest AS (
    SELECT
        df.facility_code,
        MAX(dd.full_date) AS latest_usage_date
    FROM mart.dim_facility df
    LEFT JOIN mart.fct_facility_day f ON f.facility_key = df.facility_key
    LEFT JOIN shared.dim_date dd ON dd.date_key = f.date_key
    WHERE df.is_current = true
    GROUP BY df.facility_code
)
SELECT
    'freshness_max_2_days_lag' AS test,
    'Freshness' AS dimension,
    COUNT(*)::integer AS failing_rows
FROM facility_latest
WHERE latest_usage_date IS NULL
   OR latest_usage_date < (DATE '2026-05-10' - INTERVAL '2 days');

-- ============================================================================
-- 2. FRESHNESS ALERTS -> audit.alert
-- ============================================================================
INSERT INTO audit.alert (rule, detail)
SELECT
    'STALE_FACILITY_DATA' AS rule,
    'Facility ' || df.facility_code || ' (' || df.facility_name || ') latest data is '
        || COALESCE(MAX(dd.full_date)::text, 'NONE')
        || ' (> 2 days behind load date 2026-05-10)' AS detail
FROM mart.dim_facility df
LEFT JOIN mart.fct_facility_day f ON f.facility_key = df.facility_key
LEFT JOIN shared.dim_date dd ON dd.date_key = f.date_key
WHERE df.is_current = true
GROUP BY df.facility_code, df.facility_name
HAVING MAX(dd.full_date) IS NULL
    OR MAX(dd.full_date) < (DATE '2026-05-10' - INTERVAL '2 days');

COMMIT;

-- ============================================================================
-- 3. EVIDENCE REPORT OUTPUT QUERIES (Sections 3.4, 3.5, 3.6)
-- ============================================================================

\echo '=== SECTION 3.4: LOAD AUDIT LOG & RECONCILIATION ==='
SELECT
    load_id,
    source_name,
    load_type,
    load_date,
    source_rows,
    loaded_rows,
    rejected_rows,
    duplicates_removed,
    (loaded_rows + rejected_rows + duplicates_removed) AS accounted_rows,
    (source_rows - (loaded_rows + rejected_rows + duplicates_removed)) AS variance
FROM audit.load_log
ORDER BY load_id;

\echo '=== SECTION 3.5: DATA QUALITY TEST RESULTS ==='
SELECT
    dimension,
    test,
    failing_rows,
    CASE WHEN failing_rows = 0 THEN 'PASS' ELSE 'FAIL' END AS status
FROM audit.test_result
ORDER BY dimension, test;

\echo '=== SECTION 3.5: ACTIVE FRESHNESS ALERTS ==='
SELECT
    rule,
    detail,
    raised_at
FROM audit.alert
ORDER BY raised_at;

\echo '=== SECTION 3.6: REJECT SUMMARY BY REASON ==='
SELECT
    'rej.rej_facility_daily' AS reject_table,
    reject_reason,
    COUNT(*) AS rejected_count
FROM rej.rej_facility_daily
GROUP BY reject_reason
UNION ALL
SELECT
    'rej.rej_library_visits' AS reject_table,
    reject_reason,
    COUNT(*) AS rejected_count
FROM rej.rej_library_visits
GROUP BY reject_reason
ORDER BY reject_table, rejected_count DESC;

\echo '=== SECTION 3.6: SAMPLE REJECTED ROWS (FIRST 5 PER TABLE) ==='
(SELECT 'facility_daily' AS source, facility_code, usage_date AS event_date, visits AS detail_col, reject_reason
 FROM rej.rej_facility_daily
 LIMIT 5)
UNION ALL
(SELECT 'library_visits' AS source, facility_code, visit_date AS event_date, student_id AS detail_col, reject_reason
 FROM rej.rej_library_visits
 LIMIT 5);