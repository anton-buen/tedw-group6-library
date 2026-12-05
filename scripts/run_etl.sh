#!/usr/bin/env bash
set -euo pipefail

# Always run from the repo root so relative \copy paths in source/*.sql resolve
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

DB_NAME="${DB_NAME:-tedw}"

echo "==> Recreating database: $DB_NAME"
dropdb "$@" --if-exists --force "$DB_NAME"
createdb "$@" "$DB_NAME"

PRE_CHANGE_SCRIPTS=(
  "shared/01_shared_dimensions.sql"
  "source/01_library_source.sql"
  "sql/00_init_schemas.sql"
  "sql/01_stage_and_clean.sql"
  "sql/02_load_mart.sql"
)

for script in "${PRE_CHANGE_SCRIPTS[@]}"; do
  echo "==> Running $script"
  psql -v ON_ERROR_STOP=1 "$@" -d "$DB_NAME" -f "$script"
done

# Note: In the full team pipeline, sql/03_dq_tests_and_audit.sql runs right here
# before source/02_library_changes.sql to capture the initial LAB-C01 freshness alert.

POST_CHANGE_SCRIPTS=(
  "source/02_library_changes.sql"
  "sql/04_incremental_cdc.sql"
)

for script in "${POST_CHANGE_SCRIPTS[@]}"; do
  echo "==> Running $script"
  psql -v ON_ERROR_STOP=1 "$@" -d "$DB_NAME" -f "$script"
done

echo "==> Full ETL + CDC pipeline completed successfully on '$DB_NAME'."