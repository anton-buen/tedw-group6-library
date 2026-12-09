#!/usr/bin/env bash
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
DB_NAME="${DB_NAME:-tedw}"

case "${1:-}" in
  prep)
    echo "==> [PRE-CLASS] Building tedw with File 01 ONLY..."
    dropdb "${@:2}" --if-exists --force "$DB_NAME"
    createdb "${@:2}" "$DB_NAME"
    for script in \
      "shared/01_shared_dimensions.sql" \
      "source/01_library_source.sql" \
      "sql/00_init_schemas.sql" \
      "sql/01_stage_and_clean.sql" \
      "sql/02_load_mart.sql" \
      "sql/03_dq_tests_and_audit.sql"
    do
      echo "==> Running $script"
      psql -P pager=off -v ON_ERROR_STOP=1 "${@:2}" -d "$DB_NAME" -f "$script"
    done
    echo "==> Ready for podium: tedw is sitting at File 01."
    ;;

  live)
    echo "============================================================"
    echo " STEP 1 (ALTHEA): CATCH BAD DATA & REJECTS ON FILE 01"
    echo "============================================================"
    psql -P pager=off "${@:2}" -d "$DB_NAME" -c "
      SELECT dimension, test, failing_rows,
             CASE WHEN failing_rows = 0 THEN 'pass' ELSE 'fail' END AS result
      FROM audit.test_result ORDER BY dimension, test;
      SELECT rule, detail, raised_at FROM audit.alert ORDER BY raised_at;
      SELECT 'rej_facility_daily' AS table_name, reject_reason, COUNT(*) FROM rej.rej_facility_daily GROUP BY 1,2
      UNION ALL
      SELECT 'rej_library_visits', reject_reason, COUNT(*) FROM rej.rej_library_visits GROUP BY 1,2;"

    read -r -p $'\n[Press ENTER for Marc: Load File 02 CDC + Rerun + Post-CDC Audit] '

    echo "============================================================"
    echo " STEP 2 (MARC): FILE 02 CDC MERGE, RERUN & ZERO-GAP AUDIT"
    echo "============================================================"
    psql -P pager=off -v ON_ERROR_STOP=1 "${@:2}" -d "$DB_NAME" -f "source/02_library_changes.sql"
    psql -P pager=off -v ON_ERROR_STOP=1 "${@:2}" -d "$DB_NAME" -f "sql/04_incremental_cdc.sql"
    psql -P pager=off -v ON_ERROR_STOP=1 "${@:2}" -d "$DB_NAME" -f "sql/03_dq_tests_and_audit.sql"

    read -r -p $'\n[Press ENTER for Andrei: Governed Metric View & Q1 ROLLUP] '

    echo "============================================================"
    echo " STEP 3 (ANDREI): GOVERNED METRIC (mart.v_facility_usage)"
    echo "============================================================"
    psql -P pager=off -v ON_ERROR_STOP=1 "${@:2}" -d "$DB_NAME" -f "sql/05_analytics_and_views.sql" >/dev/null
    psql -P pager=off "${@:2}" -d "$DB_NAME" -c "
      SELECT CASE WHEN GROUPING(f.facility_type) = 1 THEN 'Grand total' ELSE f.facility_type END AS facility_type,
             SUM(u.visits) AS total_visits,
             SUM(u.hours_open) AS total_hours_open,
             ROUND(SUM(u.visits)::numeric / NULLIF(SUM(u.hours_open), 0), 2) AS visits_per_open_hour
      FROM mart.v_facility_usage u
      JOIN mart.dim_facility f USING (facility_key)
      GROUP BY ROLLUP (f.facility_type)
      ORDER BY GROUPING(f.facility_type), facility_type;"

    echo "==> Finalizing index, RLS, and Grades bonus for Q&A and Long Test 4..."
    for script in "sql/06_performance_tune.sql" "sql/07_rls_governance.sql"; do
      psql -P pager=off -v ON_ERROR_STOP=1 "${@:2}" -d "$DB_NAME" -f "$script" >/dev/null
    done
    if [[ -f "source/01_grades_source.sql" && -f "sql/08_bonus_library_grades.sql" ]]; then
      psql -P pager=off -v ON_ERROR_STOP=1 "${@:2}" -d "$DB_NAME" -f "source/01_grades_source.sql" >/dev/null
      psql -P pager=off -v ON_ERROR_STOP=1 "${@:2}" -d "$DB_NAME" -f "sql/08_bonus_library_grades.sql" >/dev/null
    fi
    echo "==> Demo complete. tedw is fully loaded for Q&A and Long Test 4."
    ;;

  *)
    echo "Usage: bash ~/demo.sh {prep|live} [optional psql/dropdb flags]"
    exit 1
    ;;
esac