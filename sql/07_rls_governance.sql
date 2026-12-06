-- Group 6: Library and facilities use
-- Configures row-level security on mart.fct_facility_day and mart.fct_library_attendance,
-- seeds audit.facility_supervisor, and verifies role-scoped visibility.

\set ON_ERROR_STOP on
SET client_min_messages = warning;

BEGIN;

-- 1. Create NOLOGIN group role and LOGIN supervisor role (no password committed to Git)
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'facility_supervisor_grp') THEN
        CREATE ROLE facility_supervisor_grp NOLOGIN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'sup_room') THEN
        CREATE ROLE sup_room LOGIN INHERIT;
    END IF;
END
$$;

GRANT facility_supervisor_grp TO sup_room;

-- 2. Grant least-privilege read access on mart, shared, and audit lookup table
GRANT USAGE ON SCHEMA mart, shared, audit TO facility_supervisor_grp;
GRANT SELECT ON ALL TABLES IN SCHEMA mart TO facility_supervisor_grp;
GRANT SELECT ON ALL TABLES IN SCHEMA shared TO facility_supervisor_grp;
GRANT SELECT ON audit.facility_supervisor TO facility_supervisor_grp;

-- 3. Map the supervisor role to a single facility_type ('ROOM')
INSERT INTO audit.facility_supervisor (role_name, facility_type)
VALUES ('sup_room', 'ROOM')
ON CONFLICT (role_name) DO UPDATE
    SET facility_type = EXCLUDED.facility_type;

-- 4. Enable Row-Level Security on both fact tables
ALTER TABLE mart.fct_facility_day ENABLE ROW LEVEL SECURITY;
ALTER TABLE mart.fct_library_attendance ENABLE ROW LEVEL SECURITY;

-- 5. Create SELECT policies filtering by facility_type via audit.facility_supervisor and current_user
DROP POLICY IF EXISTS rls_fct_facility_day_supervisor ON mart.fct_facility_day;
CREATE POLICY rls_fct_facility_day_supervisor
    ON mart.fct_facility_day
    FOR SELECT
    TO facility_supervisor_grp
    USING (
        EXISTS (
            SELECT 1
            FROM mart.dim_facility df
            JOIN audit.facility_supervisor fs
              ON df.facility_type = fs.facility_type
            WHERE df.facility_key = mart.fct_facility_day.facility_key
              AND fs.role_name = current_user
        )
    );

DROP POLICY IF EXISTS rls_fct_library_attendance_supervisor ON mart.fct_library_attendance;
CREATE POLICY rls_fct_library_attendance_supervisor
    ON mart.fct_library_attendance
    FOR SELECT
    TO facility_supervisor_grp
    USING (
        EXISTS (
            SELECT 1
            FROM mart.dim_facility df
            JOIN audit.facility_supervisor fs
              ON df.facility_type = fs.facility_type
            WHERE df.facility_key = mart.fct_library_attendance.facility_key
              AND fs.role_name = current_user
        )
    );

COMMIT;

-- 6. Proof Tests (Section 6.1): Owner vs. Supervisor RLS Verification
\echo '=== RLS PROOF TEST 1: Running as table owner (postgres) ==='
SELECT
    current_user AS active_role,
    df.facility_type,
    COUNT(*) AS fact_rows,
    COALESCE(SUM(f.visits), 0) AS total_visits
FROM mart.fct_facility_day f
JOIN mart.dim_facility df ON df.facility_key = f.facility_key
GROUP BY df.facility_type
ORDER BY df.facility_type;

\echo '=== RLS PROOF TEST 2: Switching to supervisor role (sup_room) ==='
SET ROLE sup_room;

SELECT
    current_user AS active_role,
    df.facility_type,
    COUNT(*) AS fact_rows,
    COALESCE(SUM(f.visits), 0) AS total_visits
FROM mart.fct_facility_day f
JOIN mart.dim_facility df ON df.facility_key = f.facility_key
GROUP BY df.facility_type
ORDER BY df.facility_type;

\echo '=== RLS PROOF TEST 3: Supervisor querying another facility_type (LAB) returns 0 rows ==='
SELECT COUNT(*) AS lab_rows_visible
FROM mart.fct_facility_day f
JOIN mart.dim_facility df ON df.facility_key = f.facility_key
WHERE df.facility_type = 'LAB';

\echo '=== RLS PROOF TEST 4: Supervisor write attempt blocked ==='
\set ON_ERROR_STOP off
INSERT INTO mart.fct_facility_day (
    facility_key, date_key, term_key, visits, bookings, hours_open, peak_occupancy, source_updated_at
)
VALUES (1, 20260510, 20253, 1, 0, 8.00, 1, now());
\set ON_ERROR_STOP on

RESET ROLE;