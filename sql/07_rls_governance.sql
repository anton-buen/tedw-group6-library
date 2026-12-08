-- Group 6: Library and facilities use
-- Configures row-level security on mart.fct_facility_day and mart.fct_library_attendance,
-- protects shared.dim_student PII under RA 10173, seeds audit.facility_supervisor,
-- and verifies role-scoped visibility.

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
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'metabase_library_ro') THEN
        CREATE ROLE metabase_library_ro LOGIN NOINHERIT;
    END IF;
END $$;

GRANT facility_supervisor_grp TO sup_room;

-- 2. Grant least-privilege read access (protecting shared.dim_student PII under RA 10173)
GRANT USAGE ON SCHEMA mart, shared, audit TO facility_supervisor_grp;
GRANT SELECT ON ALL TABLES IN SCHEMA mart TO facility_supervisor_grp;
GRANT SELECT ON
    shared.dim_date,
    shared.dim_term,
    shared.dim_college,
    shared.dim_program,
    shared.dim_course,
    shared.dim_section
TO facility_supervisor_grp;
REVOKE SELECT ON shared.dim_student FROM facility_supervisor_grp;
GRANT SELECT ON audit.facility_supervisor TO facility_supervisor_grp;
GRANT SELECT ON audit.load_log TO facility_supervisor_grp;
GRANT USAGE ON SCHEMA mart, shared, audit TO metabase_library_ro;
GRANT SELECT ON
    mart.dim_facility,
    mart.fct_facility_day,
    mart.fct_library_attendance,
    shared.dim_date,
    shared.dim_term,
    audit.load_log
TO metabase_library_ro;

DO $$ BEGIN IF to_regclass('mart.v_facility_usage') IS NOT NULL THEN EXECUTE 'GRANT SELECT ON mart.v_facility_usage TO facility_supervisor_grp'; END IF; END $$;
DO $$ BEGIN IF to_regclass('mart.v_library_dashboard') IS NOT NULL THEN EXECUTE 'GRANT SELECT ON mart.v_library_dashboard TO facility_supervisor_grp'; END IF; END $$;
DO $$ BEGIN IF to_regclass('mart.v_library_dashboard') IS NOT NULL THEN EXECUTE 'GRANT SELECT ON mart.v_library_dashboard TO metabase_library_ro'; END IF; END $$;

-- 3. Map the supervisor role to a single facility_type ('ROOM')
INSERT INTO audit.facility_supervisor (role_name, facility_type)
VALUES ('sup_room', 'ROOM')
ON CONFLICT (role_name) DO UPDATE
    SET facility_type = EXCLUDED.facility_type;

-- 4. Enable Row-Level Security on both fact tables
ALTER TABLE mart.fct_facility_day ENABLE ROW LEVEL SECURITY;
ALTER TABLE mart.fct_library_attendance ENABLE ROW LEVEL SECURITY;

-- 5. Create SELECT policies filtering by facility_key via audit.facility_supervisor and current_user
DROP POLICY IF EXISTS rls_fct_facility_day_supervisor ON mart.fct_facility_day;
CREATE POLICY rls_fct_facility_day_supervisor
    ON mart.fct_facility_day
    FOR SELECT
    TO facility_supervisor_grp
    USING (
        facility_key IN (
            SELECT df.facility_key
            FROM mart.dim_facility df
            JOIN audit.facility_supervisor fs USING (facility_type)
            WHERE fs.role_name = current_user
        )
    );

DROP POLICY IF EXISTS rls_fct_library_attendance_supervisor ON mart.fct_library_attendance;
CREATE POLICY rls_fct_library_attendance_supervisor
    ON mart.fct_library_attendance
    FOR SELECT
    TO facility_supervisor_grp
    USING (
        facility_key IN (
            SELECT df.facility_key
            FROM mart.dim_facility df
            JOIN audit.facility_supervisor fs USING (facility_type)
            WHERE fs.role_name = current_user
        )
    );

DROP POLICY IF EXISTS rls_fct_facility_day_metabase_library ON mart.fct_facility_day;
CREATE POLICY rls_fct_facility_day_metabase_library
    ON mart.fct_facility_day
    FOR SELECT
    TO metabase_library_ro
    USING (
        facility_key IN (
            SELECT df.facility_key
            FROM mart.dim_facility AS df
            WHERE df.facility_type = 'LIBRARY'
        )
    );

DROP POLICY IF EXISTS rls_fct_library_attendance_metabase_library ON mart.fct_library_attendance;
CREATE POLICY rls_fct_library_attendance_metabase_library
    ON mart.fct_library_attendance
    FOR SELECT
    TO metabase_library_ro
    USING (
        facility_key IN (
            SELECT df.facility_key
            FROM mart.dim_facility AS df
            WHERE df.facility_type = 'LIBRARY'
        )
    );

COMMIT;

-- 6. Proof tests (Section 6.1): Owner vs. supervisor RLS and RA 10173 PII protection verification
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

SELECT to_regclass('mart.v_facility_usage') IS NOT NULL AS has_metric_view \gset
\if :has_metric_view
SELECT
    current_user AS active_role,
    COUNT(*) AS view_rows,
    COALESCE(SUM(visits), 0) AS view_visits
FROM mart.v_facility_usage;
\endif

\echo '=== RLS PROOF TEST 3: Supervisor querying another facility_type (LAB) returns 0 rows ==='
SELECT COUNT(*) AS lab_rows_visible
FROM mart.fct_facility_day f
JOIN mart.dim_facility df ON df.facility_key = f.facility_key
WHERE df.facility_type = 'LAB';

\echo '=== RLS PROOF TEST 4: RA 10173 PII protection check on shared.dim_student ==='
SELECT has_table_privilege('sup_room', 'shared.dim_student', 'SELECT') AS sup_room_can_select_student_pii;

\echo '=== RLS PROOF TEST 5: Metabase role sees library data only ==='
SET ROLE metabase_library_ro;

SELECT
    current_user AS active_role,
    COUNT(*) AS dashboard_rows,
    COALESCE(SUM(visits), 0) AS library_visits
FROM mart.v_library_dashboard;

SELECT
    COUNT(*) AS room_rows_visible,
    has_table_privilege(current_user, 'shared.dim_student', 'SELECT') AS can_select_student_pii,
    has_table_privilege(current_user, 'mart.fct_library_attendance', 'INSERT') AS can_insert_attendance
FROM mart.fct_facility_day AS f
JOIN mart.dim_facility AS d USING (facility_key)
WHERE d.facility_type = 'ROOM';

RESET ROLE;

\echo '=== RLS PROOF TEST 6: Supervisor write attempt blocked ==='
SET ROLE sup_room;
\set ON_ERROR_STOP off
INSERT INTO mart.fct_facility_day (
    facility_key, date_key, term_key, visits, bookings, hours_open, peak_occupancy, source_updated_at
)
VALUES (1, 20260510, 20253, 1, 0, 8.00, 1, now());
\set ON_ERROR_STOP on

RESET ROLE;