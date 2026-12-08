\set ON_ERROR_STOP on

-- Remove the index from the earlier test so the baseline is untuned.
DROP INDEX IF EXISTS mart.idx_fct_library_attendance_student_key;

ANALYZE;
SET max_parallel_workers_per_gather = 0;
SET work_mem = '4MB';

\echo Selecting a low-frequency non-unknown student key for the benchmark
SELECT student_key AS target_student_key
FROM mart.fct_library_attendance
WHERE student_key <> -1
GROUP BY student_key
ORDER BY COUNT(*) ASC, student_key
LIMIT 1
\gset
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
WHERE a.student_key = :target_student_key
GROUP BY c.college_name, s.student_id;

-- Tuning: index the selective fact-table filter.
CREATE INDEX IF NOT EXISTS idx_fct_library_attendance_student_key
    ON mart.fct_library_attendance (student_key);

VACUUM ANALYZE mart.fct_library_attendance;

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
WHERE a.student_key = :target_student_key
GROUP BY c.college_name, s.student_id;

SELECT
    pg_size_pretty(pg_relation_size('mart.fct_library_attendance')) AS table_size,
    pg_size_pretty(
        pg_relation_size('mart.idx_fct_library_attendance_student_key')
    ) AS index_size;

RESET max_parallel_workers_per_gather;
RESET work_mem;
