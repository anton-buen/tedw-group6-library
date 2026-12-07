\set ON_ERROR_STOP on

CREATE OR REPLACE VIEW mart.v_facility_usage
WITH (security_invoker = true) AS
SELECT
    f.*,
    ROUND(f.visits::numeric / NULLIF(f.hours_open, 0), 2) AS visits_per_open_hour
FROM mart.fct_facility_day AS f;

COMMENT ON COLUMN mart.v_facility_usage.visits_per_open_hour IS
    '[INTERNAL] Governed metric: visits per open hour. For aggregates, calculate '
    'ROUND(SUM(visits)::numeric / NULLIF(SUM(hours_open), 0), 2), '
    'not an average of daily ratios.';

SELECT col_description('mart.v_facility_usage'::regclass, a.attnum) AS metric_definition
FROM pg_attribute AS a
WHERE a.attrelid = 'mart.v_facility_usage'::regclass
  AND a.attname = 'visits_per_open_hour'
  AND NOT a.attisdropped;

-- Q1: Weekly facility usage, facility totals, type subtotals, and grand total
\echo 'Q1 - Weekly facility visits with facility-type subtotals and grand total'
WITH q1_source AS (
    SELECT
        DATE_TRUNC('week', d.full_date)::date AS week_start,
        f.facility_type,
        f.facility_code,
        f.facility_name,
        u.visits,
        u.hours_open
    FROM mart.v_facility_usage AS u
    JOIN mart.dim_facility AS f USING (facility_key)
    JOIN shared.dim_date AS d USING (date_key)
),
q1_rollup AS (
    SELECT
        week_start,
        facility_type,
        facility_code,
        MAX(facility_name) AS facility_name,
        SUM(visits) AS total_visits,
        SUM(hours_open) AS total_hours_open,
        GROUPING(facility_type) AS type_rolled_up,
        GROUPING(facility_code) AS facility_rolled_up,
        GROUPING(week_start) AS week_rolled_up
    FROM q1_source
    GROUP BY ROLLUP (facility_type, facility_code, week_start)
)
SELECT
    CASE
        WHEN type_rolled_up = 1 THEN 'Grand total'
        WHEN facility_rolled_up = 1 THEN 'Facility type subtotal'
        WHEN week_rolled_up = 1 THEN 'Facility total'
        ELSE 'Weekly facility'
    END AS row_level,
    week_start,
    facility_type,
    facility_code,
    CASE WHEN facility_rolled_up = 1 THEN NULL ELSE facility_name END AS facility_name,
    total_visits,
    ROUND(total_visits::numeric / NULLIF(total_hours_open, 0), 2) AS visits_per_open_hour
FROM q1_rollup
ORDER BY
    type_rolled_up,
    facility_type NULLS LAST,
    facility_rolled_up,
    facility_code NULLS LAST,
    week_rolled_up,
    week_start NULLS LAST;

-- Q1 reconciliation: grand total = type subtotals = weekly detail = fact-table total
\echo 'Q1 reconciliation - ROLLUP totals against fact total'
WITH q1_source AS (
    SELECT
        DATE_TRUNC('week', d.full_date)::date AS week_start,
        f.facility_type,
        f.facility_code,
        f.facility_name,
        u.visits,
        u.hours_open
    FROM mart.v_facility_usage AS u
    JOIN mart.dim_facility AS f USING (facility_key)
    JOIN shared.dim_date AS d USING (date_key)
),
q1_rollup AS (
    SELECT
        week_start,
        facility_type,
        facility_code,
        SUM(visits) AS total_visits,
        GROUPING(facility_type) AS type_rolled_up,
        GROUPING(facility_code) AS facility_rolled_up,
        GROUPING(week_start) AS week_rolled_up
    FROM q1_source
    GROUP BY ROLLUP (facility_type, facility_code, week_start)
),
rollup_totals AS (
    SELECT
        MAX(total_visits) FILTER (
            WHERE type_rolled_up = 1
              AND facility_rolled_up = 1
              AND week_rolled_up = 1
        ) AS grand_total,
        SUM(total_visits) FILTER (
            WHERE type_rolled_up = 0
              AND facility_rolled_up = 1
              AND week_rolled_up = 1
        ) AS sum_of_type_subtotals,
        SUM(total_visits) FILTER (
            WHERE type_rolled_up = 0
              AND facility_rolled_up = 0
              AND week_rolled_up = 0
        ) AS sum_of_detail_rows
    FROM q1_rollup
),
fact_total AS (
    SELECT SUM(visits) AS straight_from_fact
    FROM mart.fct_facility_day
)
SELECT
    grand_total,
    sum_of_type_subtotals,
    sum_of_detail_rows,
    straight_from_fact,
    grand_total = sum_of_type_subtotals
        AND grand_total = sum_of_detail_rows
        AND grand_total = straight_from_fact AS check_passed
FROM rollup_totals
CROSS JOIN fact_total;

-- Q2: Rank facilities by weekly visits; ties share a rank
\echo 'Q2 - Rank facilities by weekly visits'
WITH weekly_facility_visits AS (
    SELECT
        DATE_TRUNC('week', d.full_date)::date AS week_start,
        f.facility_type,
        f.facility_code,
        MAX(f.facility_name) AS facility_name,
        SUM(u.visits) AS total_visits
    FROM mart.fct_facility_day AS u
    JOIN mart.dim_facility AS f USING (facility_key)
    JOIN shared.dim_date AS d USING (date_key)
    GROUP BY
        DATE_TRUNC('week', d.full_date)::date,
        f.facility_type,
        f.facility_code
),
ranked_facilities AS (
    SELECT
        week_start,
        facility_type,
        facility_code,
        facility_name,
        total_visits,
        RANK() OVER (
            PARTITION BY week_start
            ORDER BY total_visits DESC
        ) AS weekly_rank
    FROM weekly_facility_visits
)
SELECT
    week_start,
    weekly_rank,
    facility_type,
    facility_code,
    facility_name,
    total_visits
FROM ranked_facilities
ORDER BY week_start, weekly_rank, facility_code;

-- Q3: Compare average daily visits on exam weeks and other weeks
\echo 'Q3 - Compare exam-week and non-exam-week daily visits'
WITH daily_visits AS (
    SELECT
        d.full_date,
        d.is_exam_week,
        SUM(f.visits) AS total_daily_visits
    FROM mart.fct_facility_day AS f
    JOIN shared.dim_date AS d USING (date_key)
    GROUP BY d.full_date, d.is_exam_week
)
SELECT
    CASE
        WHEN is_exam_week THEN 'Exam week'
        ELSE 'Non-exam week'
    END AS period,
    COUNT(*) AS days,
    SUM(total_daily_visits) AS total_visits,
    ROUND(AVG(total_daily_visits)::numeric, 2) AS avg_daily_visits
FROM daily_visits
GROUP BY is_exam_week
ORDER BY is_exam_week DESC;

-- Q4: Peak occupancy rate and average bookings per open day for rooms and labs
\echo 'Q4 - Peak room/lab occupancy and average bookings'
SELECT
    d.facility_type,
    d.facility_code,
    d.facility_name,
    d.capacity,
    COUNT(*) AS open_days,
    MAX(f.peak_occupancy) AS max_peak_occupancy,
    ROUND(
        MAX(f.peak_occupancy)::numeric / NULLIF(d.capacity, 0),
        3
    ) AS peak_occupancy_rate,
    ROUND(AVG(f.bookings)::numeric, 2) AS avg_bookings_per_day
FROM mart.fct_facility_day AS f
JOIN mart.dim_facility AS d USING (facility_key)
WHERE d.facility_type IN ('ROOM', 'LAB')
GROUP BY
    d.facility_key,
    d.facility_type,
    d.facility_code,
    d.facility_name,
    d.capacity
ORDER BY d.facility_type, d.facility_code, d.facility_key;

-- Q5: Library visits per student by college over the attendance date range
\echo 'Q5 - Library visits per student by college'
WITH attendance_window AS (
    SELECT
        MIN(d.full_date) AS first_visit_date,
        MAX(d.full_date) AS last_visit_date
    FROM mart.fct_library_attendance AS a
    JOIN shared.dim_date AS d USING (date_key)
),
college_population AS (
    SELECT
        c.college_key,
        c.college_name,
        COUNT(DISTINCT s.student_id) AS student_population
    FROM shared.dim_student AS s
    JOIN shared.dim_program AS p USING (program_key)
    JOIN shared.dim_college AS c USING (college_key)
    CROSS JOIN attendance_window AS w
    WHERE s.student_key <> -1
      AND s.valid_from <= w.last_visit_date
      AND s.valid_to > w.first_visit_date
    GROUP BY c.college_key, c.college_name
),
college_visits AS (
    SELECT
        c.college_key,
        COUNT(*) AS total_visits
    FROM mart.fct_library_attendance AS a
    JOIN shared.dim_date AS d USING (date_key)
    JOIN shared.dim_student AS s
      ON s.student_key = a.student_key
     AND s.student_key <> -1
    JOIN shared.dim_program AS p USING (program_key)
    JOIN shared.dim_college AS c USING (college_key)
    GROUP BY c.college_key
)
SELECT
    p.college_name,
    p.student_population,
    COALESCE(v.total_visits, 0) AS total_visits,
    ROUND(
        COALESCE(v.total_visits, 0)::numeric / NULLIF(p.student_population, 0),
        4
    ) AS visits_per_student
FROM college_population AS p
LEFT JOIN college_visits AS v USING (college_key)
ORDER BY visits_per_student DESC, p.college_name;

-- [INTERNAL] Governed metric check A: aggregate the view directly
\echo 'Check A - Governed metric, direct aggregation'
SELECT
    SUM(visits) AS total_visits,
    SUM(hours_open) AS total_hours_open,
    ROUND(SUM(visits)::numeric / NULLIF(SUM(hours_open), 0), 2) AS visits_per_open_hour
FROM mart.v_facility_usage;

-- [INTERNAL] Governed metric check B: facility-type subtotals and grand total
\echo 'Check B - Governed metric by facility type and grand total'
WITH facility_totals AS (
    SELECT
        f.facility_type,
        GROUPING(f.facility_type) AS type_rolled_up,
        SUM(u.visits) AS total_visits,
        SUM(u.hours_open) AS total_hours_open
    FROM mart.v_facility_usage AS u
    JOIN mart.dim_facility AS f USING (facility_key)
    GROUP BY ROLLUP (f.facility_type)
)
SELECT
    CASE WHEN type_rolled_up = 1 THEN 'Grand total' ELSE facility_type END AS facility_type,
    total_visits,
    total_hours_open,
    ROUND(total_visits::numeric / NULLIF(total_hours_open, 0), 2) AS visits_per_open_hour
FROM facility_totals
ORDER BY type_rolled_up, facility_type;