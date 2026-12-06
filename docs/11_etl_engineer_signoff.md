# ETL & Incremental CDC Engineer Sign-Off (`feat/02-etl-pipeline`)

- **Branch:** `feat/02-etl-pipeline` (branched from `main` after PR #1)
- **Reviewer:** `@anton-buen`
- **Target Engine:** PostgreSQL 16 (pure inline SQL `CASE WHEN` + `CREATE TEMP TABLE` + top-level `MERGE INTO`)
- **Checklist Items Covered:** `3.1`, `3.2`, `3.3`, `3.7`, `3.8`, `3.9`
- **Status:** Verified against all File 01 and File 02 audit totals (`gap = 0`)

---

## 1. Files Delivered

| File | Purpose | Checklist Coverage |
| :--- | :--- | :--- |
| `sql/01_stage_and_clean.sql` | Truncates and copies `src.*` into `stg.*` verbatim, deduplicates exact rows (`SELECT DISTINCT *`), standardizes codes/IDs/dates/times with pure inline SQL `CASE WHEN`, routes unfixable rows to `rej.*`, loads grain-deduplicated typed rows into `int.*`, logs initial load counts (`load_date = 2026-05-10`) to `audit.load_log`, and reports distinct rows touched per cleaning rule. | `3.1`, `3.2` |
| `sql/02_load_mart.sql` | Idempotently loads `mart.dim_facility` (Type 1 on `facility_name`, `building`; Type 2 on `capacity`, `facility_type`), populates `mart.fct_facility_day` and `mart.fct_library_attendance` (temporal SCD2 student join + 12-row `dim_visit_context` lookup), initializes `audit.etl_watermark`, and verifies zero NULL/orphan foreign keys across all dimensions (`dim_facility`, `dim_date`, `dim_term`, `dim_student`, `dim_visit_context`). | `3.3` |
| `sql/04_incremental_cdc.sql` | Runs `information_schema.columns` schema-drift check (`src` vs. `stg`), extracts rows past `audit.etl_watermark`, applies pure inline SQL `CASE WHEN` cleaning/reject rules, stages deltas into `ON COMMIT DROP` temp tables, upserts `int.*` and `mart.*` via top-level `MERGE INTO` inside `BEGIN ... COMMIT`, advances watermarks, prints before/after CDC proof, and verifies two-case idempotency. | `3.7`, `3.8`, `3.9` |
| `scripts/run_etl.sh` | Executable end-to-end cold-start runner that drops/recreates `tedw` and executes `shared` -> `source/01` -> `00` -> `01` -> `02` -> `source/02` -> `04` in exact dependency order. | Helper Runner |

---

## 2. How to Run

### Option A: One-Command Cold Start
```bash
# Default (WSL / Linux peer auth, database = tedw)
./scripts/run_etl.sh

# Custom database name, host, port, or Postgres user
DB_NAME=tedw ./scripts/run_etl.sh -U postgres -h localhost -p 5432
```

### Option B: Manual Step-by-Step Execution
Run from the repository root so relative `\copy` paths in `source/*.sql` resolve:

```bash
dropdb --if-exists --force tedw && createdb tedw

# 1. Prerequisites & Base Schemas
psql -v ON_ERROR_STOP=1 -d tedw -f shared/01_shared_dimensions.sql
psql -v ON_ERROR_STOP=1 -d tedw -f source/01_library_source.sql
psql -v ON_ERROR_STOP=1 -d tedw -f sql/00_init_schemas.sql

# 2. File 01 Initial Load
psql -v ON_ERROR_STOP=1 -d tedw -f sql/01_stage_and_clean.sql
psql -v ON_ERROR_STOP=1 -d tedw -f sql/02_load_mart.sql

# Note: In the full team sequence, sql/03_dq_tests_and_audit.sql runs here
# before source/02_library_changes.sql to capture the initial LAB-C01 freshness alert.

# 3. File 02 Change Batch & Incremental CDC (Apply 02_library_changes.sql ONCE)
psql -v ON_ERROR_STOP=1 -d tedw -f source/02_library_changes.sql
psql -v ON_ERROR_STOP=1 -d tedw -f sql/04_incremental_cdc.sql
```

---

## 3. Verified Audit Totals

### File 01: Initial Load (`01_stage_and_clean.sql` + `02_load_mart.sql`)

| Entity | Source Rows | Loaded (`int` / `mart`) | Rejected (`rej`) | Duplicates Removed | Gap | Initial Watermark |
| :--- | :---: | :---: | :---: | :---: | :---: | :--- |
| `facility_daily` | 1,741 | 1,713 | 12 (`7` `invalid_visits`, `5` `unknown_facility_code`) | 16 | 0 | `2026-05-09 21:00:00` |
| `library_visits` | 6,794 | 6,714 | 20 (`unknown_student_id`) | 60 | 0 | `2026-05-09 14:21:00` |

### File 02: Incremental CDC (`04_incremental_cdc.sql`)

| Entity | Total Source Rows | Total Loaded (`mart`) | CDC Delta Split | Total Rejected | Total Duplicates Removed | Gap | New Watermark |
| :--- | :---: | :---: | :--- | :---: | :---: | :---: | :--- |
| `facility_daily` | 1,804 | 1,776 (`12,362` total visits) | `+63` inserted, `8` updated | 12 | 16 | 0 | `2026-05-18 10:28:00` |
| `library_visits` | 7,136 | 7,056 | `+342` inserted, `0` updated | 20 | 60 | 0 | `2026-05-16 19:57:00` |

### Corrected Row Proof (`LIB-GEN` on `2026-04-23`)
- **Before CDC:** `visits = 15`, `bookings = 0`, `hours_open = 12.00`, `peak_occupancy = 4`, `source_updated_at = 2026-04-23 21:00:00`
- **After CDC:** `visits = 30`, `bookings = 0`, `hours_open = 12.00`, `peak_occupancy = 4`, `source_updated_at = 2026-05-18 10:00:00`

---

## 4. Cleaning, Schema Check & Idempotency Rules

- **Standardization:** Trims and uppercases `facility_code` (collapsing internal spaces to `-`) and `student_id`; parses `YYYY-MM-DD`, `MM/DD/YYYY`, and `DD-Mon-YYYY` dates, `HH24:MI[:SS]` times, and ISO timestamps safely via nested inline SQL `CASE WHEN` expressions with calendar-day validation.
- **Reject Handling (`rej.*`):** Never imputes bad values. Routes `invalid_visit_id`, `invalid_date`, `date_out_of_range`, `invalid_time_in`, `outside_operating_hours` (`< 08:00` or `>= 20:00`), `invalid_updated_at` / `invalid_recorded_at`, `unknown_facility_code`, `invalid_visits`, `invalid_bookings`, `invalid_hours_open`, `invalid_peak_occupancy`, `closed_sunday` (`ISODOW = 7`), `library_bookings_not_allowed` (`LIBRARY` with `bookings > 0`), and `unknown_student_id` to `rej.*`.
- **Schema Drift Check (Checklist 3.8):** `04_incremental_cdc.sql` runs a `FULL OUTER JOIN` on `information_schema.columns` comparing `src` against `stg`. All 18 baseline columns currently report `OK`; any added, dropped, or re-typed column during Long Test 4 surfaces at the top (`NEW_IN_SRC`, `DROPPED_FROM_SRC`, or `DATA_TYPE_MISMATCH`).
- **Two-Case Idempotency (Checklist 3.9):**
  1. **Immediate rerun:** `0` pending rows past current watermarks.
  2. **Watermark reset rerun:** Rewinding watermarks to `2026-05-09 21:00:00` / `2026-05-09 14:21:00` and re-running `MERGE INTO` preserves exact row counts (`1,776` and `7,056`) and identical `SUM(visits)` (`12,362`).