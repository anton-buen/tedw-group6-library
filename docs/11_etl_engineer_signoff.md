# ETL & Incremental CDC Pipeline Sign-Off (`feat/02-etl-pipeline`)

- **Branch:** `feat/02-etl-pipeline` (branched from `main` after PR #1)
- **Reviewer:** `@anton-buen`
- **Checklist Items Covered:** `3.1`, `3.2`, `3.3`, `3.7`, `3.8`, `3.9`
- **Status:** Verified against all File 01 and File 02 Audit Gate targets (`gap = 0`)
---
## 1. Files Delivered

| File | Purpose | Checklist Coverage |
| :--- | :--- | :--- |
| `sql/01_stage_and_clean.sql` | Truncates and copies `src.*` into `stg.*` verbatim, deduplicates exact rows (`SELECT DISTINCT *`), standardizes codes/IDs/dates/times, routes unfixable rows to `rej.*`, loads typed rows into `int.*`, and logs metrics to `audit.load_log`. | `3.1`, `3.2` |
| `sql/02_load_mart.sql` | Idempotently loads `mart.dim_facility` (Type 1 on `facility_name`, `building`; Type 2 on `capacity`, `facility_type`), populates `mart.fct_facility_day` and `mart.fct_library_attendance` (temporal SCD2 student join + 12-row `dim_visit_context` lookup), initializes `audit.etl_watermark`, and verifies zero NULL/orphan foreign keys. | `3.3` |
| `sql/04_incremental_cdc.sql` | Runs `information_schema.columns` schema-drift check (`src` vs. `stg`), extracts rows past `audit.etl_watermark`, applies cleaning/reject rules, upserts `int.*` and `mart.*` via `MERGE INTO` inside a single transaction, advances watermarks, prints before/after CDC proof, and verifies two-case idempotency. | `3.7`, `3.8`, `3.9` |
| `scripts/run_etl.sh` | Executable end-to-end cold-start runner that drops/recreates the local database and executes `shared` $\rightarrow$ `source/01` $\rightarrow$ `00` $\rightarrow$ `01` $\rightarrow$ `02` $\rightarrow$ `source/02` $\rightarrow$ `04` in exact dependency order. | Helper Runner |

---

## 2. How to Run the Pipeline

### Option A: One-Command Cold Start (Recommended)
Run from anywhere inside the repository; `scripts/run_etl.sh` automatically resolves the repository root so `\copy` paths in `source/*.sql` work reliably:

```bash
# Default (WSL / Linux peer auth, database = tedw_library)
./scripts/run_etl.sh

# If cloned under Windows /mnt/c/ where NTFS strips +x permissions
bash scripts/run_etl.sh

# Custom database name, host, port, or Postgres user (macOS / Docker / password auth)
DB_NAME=tedw_library ./scripts/run_etl.sh -U postgres -h localhost -p 5432
```

### Option B: Manual Step-by-Step Execution
If running scripts individually via `psql`, execute from the **repository root** in this exact order:

```bash
dropdb --if-exists tedw_library && createdb tedw_library

# 1. Prerequisites & Base Schemas
psql -v ON_ERROR_STOP=1 -d tedw_library -f shared/01_shared_dimensions.sql
psql -v ON_ERROR_STOP=1 -d tedw_library -f source/01_library_source.sql
psql -v ON_ERROR_STOP=1 -d tedw_library -f sql/00_init_schemas.sql

# 2. File 01 Initial Load (Staging, Cleaning, Mart, Initial Watermarks)
psql -v ON_ERROR_STOP=1 -d tedw_library -f sql/01_stage_and_clean.sql
psql -v ON_ERROR_STOP=1 -d tedw_library -f sql/02_load_mart.sql

# 3. File 02 Change Batch & Incremental CDC (Apply 02_library_changes.sql ONCE)
psql -v ON_ERROR_STOP=1 -d tedw_library -f source/02_library_changes.sql
psql -v ON_ERROR_STOP=1 -d tedw_library -f sql/04_incremental_cdc.sql
```

> **Important:** `source/02_library_changes.sql` must only be executed **once** per database build because it appends incremental rows into `src.*`. `sql/04_incremental_cdc.sql` itself is fully idempotent and safe to rerun multiple times.

---

## 3. Verified Audit Gate Numbers

### File 01: Initial Load (`01_stage_and_clean.sql` + `02_load_mart.sql`)

| Entity | Source Rows | Loaded (`int` / `mart`) | Rejected (`rej`) | Duplicates Removed | Gap | Initial Watermark |
| :--- | :---: | :---: | :---: | :---: | :---: | :--- |
| `facility_daily` | 1,741 | 1,713 | 12 (`7` `invalid_visits`, `5` `unknown_facility_code`) | 16 | 0 | `2026-05-09 21:00:00` |
| `library_visits` | 6,794 | 6,714 | 20 (`unknown_student_id`) | 60 | 0 | `2026-05-09 14:21:00` |

### File 02: Incremental CDC (`04_incremental_cdc.sql`)

| Entity | Total Source Rows | Total Loaded (`mart`) | CDC Delta Split | Total Rejected | Total Duplicates Removed | Gap | New Watermark |
| :--- | :---: | :---: | :--- | :---: | :---: | :---: | :--- |
| `facility_daily` | 1,804 | 1,776 | `+63` inserted, `8` updated | 12 | 16 | 0 | `2026-05-18 10:28:00` |
| `library_visits` | 7,136 | 7,056 | `+342` inserted, `0` updated | 20 | 60 | 0 | `2026-05-16 19:57:00` |

### Corrected Row Verification (`LIB-GEN` on `2026-04-23`)
- **Before CDC:** `visits = 15`, `bookings = 0`, `hours_open = 12.00`, `peak_occupancy = 4`, `source_updated_at = 2026-04-23 21:00:00`
- **After CDC:** `visits = 30`, `bookings = 0`, `hours_open = 12.00`, `peak_occupancy = 4`, `source_updated_at = 2026-05-18 10:00:00`

---

## 4. Cleaning, Schema Check & Idempotency Rules

- **Standardization:** Trims and uppercases `facility_code` (collapsing internal spaces to `-`) and `student_id`; parses `YYYY-MM-DD`, `MM/DD/YYYY`, and `DD-Mon-YYYY` dates safely via `pg_temp.safe_parse_date()`.
- **Quarantine Routing (`rej.*`):** Never imputes bad values. Routes `invalid_date`, `invalid_time_in`, `unknown_facility_code`, `invalid_visits`, `invalid_bookings`, `invalid_hours_open`, `invalid_peak_occupancy`, `closed_sunday` (`ISODOW = 7`), `library_bookings_not_allowed` (`LIBRARY` with `bookings > 0`), and `unknown_student_id` to `rej.*`.
- **Schema Drift Check (Checklist 3.8):** `04_incremental_cdc.sql` runs a `FULL OUTER JOIN` on `information_schema.columns` comparing `src` against `stg`. All 18 baseline columns currently report `OK`; any added, dropped, or re-typed column during Long Test 4 surfaces at the top (`NEW_IN_SRC`, `DROPPED_FROM_SRC`, or `DATA_TYPE_MISMATCH`).
- **Two-Case Idempotency (Checklist 3.9):**
  1. **Immediate rerun:** `0` pending rows past current watermarks.
  2. **Watermark reset rerun:** Rewinding watermarks to `2026-05-09 21:00:00` / `2026-05-09 14:21:00` and re-running `MERGE INTO` preserves exact row counts (`1,776` and `7,056`) and identical `SUM(visits)`.

---

## 5. Handoff Notes for Teammates

- **Data Quality Tests (`audit.test_result` / `audit.alert`):** `mart.dim_facility` (`8` rows), `mart.dim_visit_context` (`12` rows), `mart.fct_facility_day` (`1,776` rows), and `mart.fct_library_attendance` (`7,056` rows) are fully populated with zero NULL or orphan foreign keys.
- **Row-Level Security & Analytical Views:** `mart.dim_facility.facility_type` (`LIBRARY`, `ROOM`, `LAB`) and `audit.facility_supervisor` are ready for RLS policy binding and BI view creation.
- **Runbook & Lineage Docs:** Execution steps and exact row/watermark checkpoints above can be referenced directly in `docs/05_lineage_template.md` and `docs/06_runbook_template.md`.