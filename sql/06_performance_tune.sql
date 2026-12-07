-- Remove the index from the earlier test so the baseline is untuned.
DROP INDEX IF EXISTS mart.idx_fct_library_attendance_student_key;

ANALYZE;
SET max_parallel_workers_per_gather = 0;
SET work_mem = '4MB';

-- Find an existing key first if you need one:
-- SELECT student_key, COUNT(*) AS visits
-- FROM mart.fct_library_attendance
-- GROUP BY student_key
-- ORDER BY COUNT(*) ASC, student_key
-- LIMIT 1;
\prompt 'Enter an existing student_key from the lookup: ' target_student_key
\echo Benchmark student_key: :target_student_key

-- Baseline: selectively count visits for one student and report their college.
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT
    c.college_name,
    s.student_id,
    COUNT(*) AS visits
FROM mart.fct_library_attendance AS a
JOIN shared.dim_student AS s
    ON s.student_key = a.student_key
JOIN shared.dim_program AS p
    ON p.program_key = s.program_key
JOIN shared.dim_college AS c
    ON c.college_key = p.college_key
WHERE a.student_key = :'target_student_key'
GROUP BY c.college_name, s.student_id;

-- Tuning: index the selective fact-table filter.
CREATE INDEX IF NOT EXISTS idx_fct_library_attendance_student_key
    ON mart.fct_library_attendance (student_key);

ANALYZE mart.fct_library_attendance;

-- Post-tuning plan: run the exact same selective query.
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT
    c.college_name,
    s.student_id,
    COUNT(*) AS visits
FROM mart.fct_library_attendance AS a
JOIN shared.dim_student AS s
    ON s.student_key = a.student_key
JOIN shared.dim_program AS p
    ON p.program_key = s.program_key
JOIN shared.dim_college AS c
    ON c.college_key = p.college_key
WHERE a.student_key = :'target_student_key'
GROUP BY c.college_name, s.student_id;
