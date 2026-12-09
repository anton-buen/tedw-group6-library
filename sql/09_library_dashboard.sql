-- Group 6: Library attendance dashboard source
-- One row per library facility per open day; no student identifiers are exposed.

\set ON_ERROR_STOP on

CREATE OR REPLACE VIEW mart.v_library_dashboard
WITH (security_invoker = true) AS
WITH library_days AS (
    SELECT fday.facility_key, fday.date_key
    FROM mart.fct_facility_day AS fday
    JOIN mart.dim_facility AS f USING (facility_key)
    WHERE f.facility_type = 'LIBRARY'

    UNION

    SELECT a.facility_key, a.date_key
    FROM mart.fct_library_attendance AS a
    JOIN mart.dim_facility AS f USING (facility_key)
    WHERE f.facility_type = 'LIBRARY'
),
attendance_by_day AS (
    SELECT
        a.facility_key,
        a.date_key,
        COUNT(*)::bigint AS visits
    FROM mart.fct_library_attendance AS a
    JOIN mart.dim_facility AS f USING (facility_key)
    WHERE f.facility_type = 'LIBRARY'
    GROUP BY a.facility_key, a.date_key
),
latest_load AS (
    SELECT MAX(load_date) AS load_date
    FROM audit.load_log
    WHERE source_name = 'library_visits'
)
SELECT
    d.full_date,
    DATE_TRUNC('week', d.full_date)::date AS week_start,
    d.term_key,
    t.term_code,
    t.term_name,
    f.facility_key,
    f.facility_code,
    f.facility_name,
    d.is_exam_week,
    COALESCE(a.visits, 0)::bigint AS visits,
    latest_load.load_date
FROM library_days AS ld
JOIN shared.dim_date AS d USING (date_key)
JOIN shared.dim_term AS t USING (term_key)
JOIN mart.dim_facility AS f USING (facility_key)
LEFT JOIN attendance_by_day AS a
    ON a.facility_key = ld.facility_key
   AND a.date_key = ld.date_key
CROSS JOIN latest_load
WHERE f.facility_type = 'LIBRARY';

COMMENT ON VIEW mart.v_library_dashboard IS
    '[PUBLIC] Daily library attendance by library facility, term, and exam-week flag. '
    'Contains no student identifiers; use SUM(visits) for all dashboard totals.';

COMMENT ON COLUMN mart.v_library_dashboard.visits IS
    '[PUBLIC] Governed library attendance metric: count of valid ID-tap rows in '
    'mart.fct_library_attendance per library facility and open day. Sum this column '
    'for totals; a zero represents an open library day with no valid ID taps.';

COMMENT ON COLUMN mart.v_library_dashboard.load_date IS
    '[PUBLIC] Latest load date recorded for the library_visits source in audit.load_log.';

\echo 'Library dashboard view installed: mart.v_library_dashboard'

-- Reconciliation: library taps in the view must equal the library attendance fact.
WITH view_totals AS (
    SELECT term_code, SUM(visits) AS dashboard_visits
    FROM mart.v_library_dashboard
    GROUP BY term_code
),
fact_totals AS (
    SELECT t.term_code, COUNT(*) AS fact_visits
    FROM mart.fct_library_attendance AS a
    JOIN mart.dim_facility AS f USING (facility_key)
    JOIN shared.dim_term AS t USING (term_key)
    WHERE f.facility_type = 'LIBRARY'
    GROUP BY t.term_code
)
SELECT
    COALESCE(v.term_code, f.term_code) AS term_code,
    v.dashboard_visits,
    f.fact_visits,
    v.dashboard_visits = f.fact_visits AS check_passed
FROM view_totals AS v
FULL JOIN fact_totals AS f USING (term_code)
ORDER BY term_code;
