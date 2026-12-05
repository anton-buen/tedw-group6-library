#!/usr/bin/env bash
set -euo pipefail

# Always run from the repo root so relative \copy paths in source/*.sql resolve
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

DB_NAME="${DB_NAME:-tedw_library}"

echo "==> Recreating database: $DB_NAME"
dropdb "$@" --if-exists "$DB_NAME"
createdb "$@" "$DB_NAME"

SCRIPTS=(
  "shared/01_shared_dimensions.sql"
  "source/01_library_source.sql"
  "sql/00_init_schemas.sql"
  "sql/01_stage_and_clean.sql"
  "sql/02_load_mart.sql"
  "source/02_library_changes.sql"
  "sql/04_incremental_cdc.sql"
)

for script in "${SCRIPTS[@]}"; do
  echo "==> Running $script"
  psql -v ON_ERROR_STOP=1 "$@" -d "$DB_NAME" -f "$script"
done

echo "==> Full ETL + CDC pipeline completed successfully on '$DB_NAME'."