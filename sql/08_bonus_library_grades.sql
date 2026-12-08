-- Library + Grades enterprise bonus
-- Requires src.grades to be loaded in the same database as the Library mart.
-- Pre-exam period: the 7 days before each exam week, Monday through Saturday.
-- Lower numeric final_grade is better. Keep 1.00-3.00 in 0.25 steps and 5.00;
-- INC is valid but excluded from numeric grade averages.

\set ON_ERROR_STOP on

CREATE OR REPLACE VIEW mart.v_fct_grade 
WITH (security_invoker = true) AS
WITH term_end_dates AS (
    SELECT
        term_key,
        MAX(full_date) AS term_end_date
    FROM shared.dim_date
    WHERE term_key <> -1
    GROUP BY term_key
),
grade_source AS (
    SELECT
        NULLIF(BTRIM(grade_id), '') AS grade_id,
        UPPER(NULLIF(BTRIM(student_id), '')) AS student_id,
        UPPER(NULLIF(BTRIM(course_code), '')) AS course_code,
        UPPER(NULLIF(BTRIM(section_code), '')) AS section_code,
        CASE UPPER(BTRIM(academic_term))
            WHEN '2025-1' THEN '2025-1'
            WHEN '1ST SEMESTER 2025-2026' THEN '2025-1'
            WHEN '2025-2026 1ST SEM' THEN '2025-1'
            WHEN 'AY2025-26 S1' THEN '2025-1'
            WHEN '2025-2' THEN '2025-2'
            WHEN '2ND SEMESTER 2025-2026' THEN '2025-2'
            WHEN '2025-2026 2ND SEM' THEN '2025-2'
            WHEN 'AY2025-26 S2' THEN '2025-2'
        END AS term_code,
        CASE
            WHEN BTRIM(final_grade) ~ '^[0-9]+([.][0-9]+)?$'
            THEN BTRIM(final_grade)::numeric
        END AS final_grade_numeric,
        UPPER(BTRIM(final_grade)) = 'INC' AS is_incomplete,
        CASE
            WHEN BTRIM(updated_at) ~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])[ T]([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9](\.[0-9]+)?)?$'
            THEN BTRIM(updated_at)::timestamp
            ELSE NULL
        END AS updated_at
    FROM src.grades
    WHERE NULLIF(BTRIM(grade_id), '') IS NOT NULL
),
ranked_grades AS (
    SELECT
        *,
        ROW_NUMBER() OVER (
            PARTITION BY grade_id
            ORDER BY updated_at DESC NULLS LAST
        ) AS version_rank
    FROM grade_source
),
latest_valid_grades AS (
    SELECT *
    FROM ranked_grades
    WHERE version_rank = 1
      AND (
          is_incomplete
          OR final_grade_numeric IN (
              1.00, 1.25, 1.50, 1.75, 2.00, 2.25,
              2.50, 2.75, 3.00, 5.00
          )
      )
)
SELECT
    g.grade_id,
    s.student_key,
    c.course_key,
    COALESCE(sec.section_key, -1) AS section_key,
    t.term_key,
    g.final_grade_numeric,
    g.is_incomplete,
    c.units
FROM latest_valid_grades AS g
JOIN shared.dim_term AS t
  ON t.term_code = g.term_code
JOIN term_end_dates AS ted
  ON ted.term_key = t.term_key
JOIN shared.dim_course AS c
  ON UPPER(BTRIM(c.course_code)) = g.course_code
 AND c.course_key <> -1
LEFT JOIN shared.dim_section AS sec
  ON sec.course_key = c.course_key
 AND sec.term_key = t.term_key
 AND UPPER(BTRIM(sec.section_code)) = g.section_code
JOIN shared.dim_student AS s
  ON s.student_id = g.student_id
 AND s.valid_from <= ted.term_end_date
 AND ted.term_end_date < s.valid_to
 AND s.student_key <> -1;

WITH attendance_window AS (
    SELECT
        d.term_key,
        MIN(d.full_date) AS first_visit_date,
        MAX(d.full_date) AS last_visit_date
    FROM mart.fct_library_attendance AS a
    JOIN shared.dim_date AS d USING (date_key)
    GROUP BY d.term_key
),
term_days AS (
    SELECT
        d.term_key,
        d.full_date,
        d.is_exam_week
    FROM shared.dim_date AS d
    JOIN attendance_window AS w USING (term_key)
    WHERE d.full_date BETWEEN w.first_visit_date AND w.last_visit_date
      AND d.day_of_week BETWEEN 1 AND 6
),
exam_weeks AS (
    SELECT DISTINCT
        term_key,
        DATE_TRUNC('week', full_date)::date AS exam_week_start
    FROM shared.dim_date
    WHERE is_exam_week
      AND term_key <> -1
),
pre_exam_days AS (
    SELECT DISTINCT
        td.term_key,
        td.full_date
    FROM term_days AS td
    JOIN exam_weeks AS ew
      ON ew.term_key = td.term_key
     AND td.full_date >= ew.exam_week_start - 7
     AND td.full_date < ew.exam_week_start
    WHERE NOT td.is_exam_week
),
daily_visits AS (
    SELECT
        d.term_key,
        d.full_date,
        COUNT(*) AS total_visits
    FROM mart.fct_library_attendance AS a
    JOIN shared.dim_date AS d USING (date_key)
    GROUP BY d.term_key, d.full_date
),
daily_periods AS (
    SELECT
        td.term_key,
        td.full_date,
        CASE
            WHEN td.is_exam_week THEN 'Exam week'
            WHEN ped.full_date IS NOT NULL THEN 'Pre-exam'
            ELSE 'Regular'
        END AS period,
        COALESCE(dv.total_visits, 0) AS total_visits
    FROM term_days AS td
    LEFT JOIN pre_exam_days AS ped
      ON ped.term_key = td.term_key
     AND ped.full_date = td.full_date
    LEFT JOIN daily_visits AS dv
      ON dv.term_key = td.term_key
     AND dv.full_date = td.full_date
),
term_usage AS (
    SELECT
        term_key,
        COUNT(*) FILTER (WHERE period = 'Pre-exam') AS pre_exam_days,
        COALESCE(SUM(total_visits) FILTER (WHERE period = 'Pre-exam'), 0) AS pre_exam_visits,
        ROUND(
            COALESCE(SUM(total_visits) FILTER (WHERE period = 'Pre-exam'), 0)::numeric
            / NULLIF(COUNT(*) FILTER (WHERE period = 'Pre-exam'), 0),
            2
        ) AS pre_exam_visits_per_day,
        COUNT(*) FILTER (WHERE period = 'Regular') AS regular_days,
        COALESCE(SUM(total_visits) FILTER (WHERE period = 'Regular'), 0) AS regular_visits,
        ROUND(
            COALESCE(SUM(total_visits) FILTER (WHERE period = 'Regular'), 0)::numeric
            / NULLIF(COUNT(*) FILTER (WHERE period = 'Regular'), 0),
            2
        ) AS regular_visits_per_day
    FROM daily_periods
    GROUP BY term_key
),
student_term_grades AS (
    SELECT
        student_key,
        term_key,
        AVG(final_grade_numeric) AS avg_final_grade
    FROM mart.v_fct_grade
    WHERE NOT is_incomplete
    GROUP BY student_key, term_key
),
student_pre_exam_visits AS (
    SELECT
        a.student_key,
        d.term_key,
        COUNT(*) AS pre_exam_visits
    FROM mart.fct_library_attendance AS a
    JOIN shared.dim_date AS d USING (date_key)
    JOIN pre_exam_days AS ped
      ON ped.term_key = d.term_key
     AND ped.full_date = d.full_date
    WHERE a.student_key <> -1
    GROUP BY a.student_key, d.term_key
),
student_grade_usage AS (
    SELECT
        g.student_key,
        g.term_key,
        g.avg_final_grade,
        COALESCE(v.pre_exam_visits, 0) AS pre_exam_visits
    FROM student_term_grades AS g
    LEFT JOIN student_pre_exam_visits AS v
      ON v.student_key = g.student_key
     AND v.term_key = g.term_key
),
grade_association AS (
    SELECT
        term_key,
        COUNT(*) AS students_with_numeric_grades,
        COUNT(*) FILTER (WHERE pre_exam_visits > 0) AS students_with_pre_exam_visits,
        ROUND(CORR(pre_exam_visits::numeric, avg_final_grade)::numeric, 3)
            AS visits_grade_correlation,
        ROUND(
            (AVG(avg_final_grade) FILTER (WHERE pre_exam_visits > 0))::numeric,
            2
        ) AS avg_grade_with_pre_exam_visits,
        ROUND(
            (AVG(avg_final_grade) FILTER (WHERE pre_exam_visits = 0))::numeric,
            2
        ) AS avg_grade_without_pre_exam_visits
    FROM student_grade_usage
    GROUP BY term_key
)
SELECT
    t.term_code,
    t.term_name,
    u.pre_exam_days,
    u.pre_exam_visits,
    u.pre_exam_visits_per_day,
    u.regular_days,
    u.regular_visits,
    u.regular_visits_per_day,
    ROUND(
        100 * (u.pre_exam_visits_per_day - u.regular_visits_per_day)
        / NULLIF(u.regular_visits_per_day, 0),
        1
    ) AS pre_exam_change_pct,
    g.students_with_numeric_grades,
    g.students_with_pre_exam_visits,
    g.visits_grade_correlation,
    g.avg_grade_with_pre_exam_visits,
    g.avg_grade_without_pre_exam_visits
FROM term_usage AS u
JOIN shared.dim_term AS t USING (term_key)
LEFT JOIN grade_association AS g USING (term_key)
ORDER BY t.term_key;
