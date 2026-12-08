#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

DB_NAME="${DB_NAME:-tedw}"

echo "==> Recreating database: $DB_NAME"
dropdb "$@" --if-exists --force "$DB_NAME"
createdb "$@" "$DB_NAME"

INITIAL_LOAD_SCRIPTS=(
  "shared/01_shared_dimensions.sql"
  "source/01_library_source.sql"
  "sql/00_init_schemas.sql"
  "sql/01_stage_and_clean.sql"
  "sql/02_load_mart.sql"
  "sql/03_dq_tests_and_audit.sql"
)

for script in "${INITIAL_LOAD_SCRIPTS[@]}"; do
  echo "==> Running $script"
  psql -P pager=off -v ON_ERROR_STOP=1 "$@" -d "$DB_NAME" -f "$script"
done

POST_CHANGE_SCRIPTS=(
  "source/02_library_changes.sql"
  "sql/04_incremental_cdc.sql"
  "sql/03_dq_tests_and_audit.sql"
  "sql/05_analytics_and_views.sql"
  "sql/06_performance_tune.sql"
  "sql/07_rls_governance.sql"
)

for script in "${POST_CHANGE_SCRIPTS[@]}"; do
  echo "==> Running $script"
  psql -P pager=off -v ON_ERROR_STOP=1 "$@" -d "$DB_NAME" -f "$script"
done

if [[ -f "source/01_grades_source.sql" && -f "sql/08_bonus_library_grades.sql" ]]; then
  echo "==> Running optional Library + Grades enterprise bonus"
  psql -P pager=off -v ON_ERROR_STOP=1 "$@" -d "$DB_NAME" -f "source/01_grades_source.sql"
  psql -P pager=off -v ON_ERROR_STOP=1 "$@" -d "$DB_NAME" -f "sql/08_bonus_library_grades.sql"
fi

echo "==> Full TEDW Group 6 pipeline completed successfully on '$DB_NAME'."