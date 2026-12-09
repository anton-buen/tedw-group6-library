# TEDW Group 6 — Library and Facilities Use Data Mart

CSELEC1C Data Warehousing · Course Project: Thomasian Enterprise Data Warehouse · **Project Group 6**

This repository contains the end-to-end Kimball data mart for **Library and Facilities Use** (`tedw`), built on PostgreSQL with conformed `shared` enterprise dimensions, automated staging/cleaning/reject routing, timestamp-watermark incremental CDC, five-dimension data-quality auditing, analytical SQL + a governed metric view (`mart.v_facility_usage`), B-tree index tuning, row-level security (RLS) with RA 10173 PII protection, a timed disaster-recovery drill, and the **Library + Grades** cross-mart bonus analysis.

*(All data in `shared/` and `source/` is synthetic practice data created for CSELEC1C, not real student records.)*

## Project Group 6 Team & Roles

| Member | Role | Primary Deliverables |
|---|---|---|
| Antonio Buenafe (`@anton-buen`) | Data Architect (Repo Lead) | `sql/00_init_schemas.sql`, `docs/09_adr_and_model.md`, `docs/01_team_contract.md`, `docs/02_bus_matrix.md`, `README.md` |
| Marc Stephen Pangan (`@stephenctrl`) | ETL Engineer | `sql/01_stage_and_clean.sql`, `sql/02_load_mart.sql`, `sql/04_incremental_cdc.sql`, `scripts/run_etl.sh`, `docs/11_etl_engineer_signoff.md` |
| Althea Kate Fian (`@eafian`) | Data Steward | `sql/03_dq_tests_and_audit.sql`, `sql/07_rls_governance.sql`, `.env.example`, `docs/05_lineage_template.md`, `docs/06_runbook_template.md` |
| Dwayne Anthony Ilano (`@dwun03`) | Performance Tuner | `sql/06_performance_tune.sql`, `docs/10_recovery_drill.md` |
| Andrei Cupalao (`@etrna89`) | Query Analyst | `sql/05_analytics_and_views.sql`, `sql/08_bonus_library_grades.sql`, `docs/08_glossary.md` |

## Fresh-Laptop Rebuild (Ordered Commands)

**Prerequisites:** PostgreSQL 16+ (`psql`, `createdb`, `dropdb`) configured via `.pgpass` / `pgpass.conf` or local environment variables (see `.env.example`; never hardcode passwords in committed files).

### Option A — Automated one-command build (macOS / Linux / Git Bash)

```bash
./scripts/run_etl.sh
```

### Option B — Step-by-step `psql` commands (macOS / Linux / Windows PowerShell)

Run from the repository root in this exact order (`-P pager=off` prevents multi-page output from pausing):

```bash
dropdb --if-exists --force tedw
createdb tedw

# 1. Load shared dimensions and initial office extract (load date: 2026-05-10)
psql -P pager=off -v ON_ERROR_STOP=1 -d tedw -f shared/01_shared_dimensions.sql
psql -P pager=off -v ON_ERROR_STOP=1 -d tedw -f source/01_library_source.sql

# 2. Initialize schemas, stage/clean initial load, populate mart, and run pre-CDC DQ audit
psql -P pager=off -v ON_ERROR_STOP=1 -d tedw -f sql/00_init_schemas.sql
psql -P pager=off -v ON_ERROR_STOP=1 -d tedw -f sql/01_stage_and_clean.sql
psql -P pager=off -v ON_ERROR_STOP=1 -d tedw -f sql/02_load_mart.sql
psql -P pager=off -v ON_ERROR_STOP=1 -d tedw -f sql/03_dq_tests_and_audit.sql

# 3. Apply change batch (May 11-16 + late arrivals + corrections), run CDC, and re-verify DQ
psql -P pager=off -v ON_ERROR_STOP=1 -d tedw -f source/02_library_changes.sql
psql -P pager=off -v ON_ERROR_STOP=1 -d tedw -f sql/04_incremental_cdc.sql
psql -P pager=off -v ON_ERROR_STOP=1 -d tedw -f sql/03_dq_tests_and_audit.sql

# 4. Create governed metric view + run Q1-Q5 and create the optional library dashboard view
psql -P pager=off -v ON_ERROR_STOP=1 -d tedw -f sql/05_analytics_and_views.sql
psql -P pager=off -v ON_ERROR_STOP=1 -d tedw -f sql/09_library_dashboard.sql

# 5. Benchmark index tuning and apply RLS governance
psql -P pager=off -v ON_ERROR_STOP=1 -d tedw -f sql/06_performance_tune.sql
psql -P pager=off -v ON_ERROR_STOP=1 -d tedw -f sql/07_rls_governance.sql

# 6. Optional enterprise bonus: load Grades source and run cross-mart pre-exam + grade analysis
psql -P pager=off -v ON_ERROR_STOP=1 -d tedw -f source/01_grades_source.sql
psql -P pager=off -v ON_ERROR_STOP=1 -d tedw -f sql/08_bonus_library_grades.sql
```

*(Note: Proof Test 5 at the end of `sql/07_rls_governance.sql` intentionally tests an unauthorized `INSERT` as `sup_room` with `ON_ERROR_STOP` temporarily disabled so `ERROR: permission denied for table fct_facility_day` is demonstrated before `RESET ROLE` exits cleanly.)*

## Mart Summary

- **Periodic snapshot fact (`mart.fct_facility_day`):** One row per facility per day (`1,713` initial rows; `1,776` post-CDC rows; `12,362` total visits). Measures: `visits`, `bookings`, `hours_open`, and semi-additive `peak_occupancy`.
- **Factless attendance fact (`mart.fct_library_attendance`):** One row per student ID tap (`6,714` initial rows; `7,056` post-CDC rows) with `visit_id` kept as a degenerate dimension.
- **Dimensions:** Conformed `shared.dim_date`, `shared.dim_term`, `shared.dim_student` (SCD Type 2, joined to `dim_program` and `dim_college`), plus office-owned `mart.dim_facility` (hybrid SCD1/SCD2) and junk dimension `mart.dim_visit_context` (`12` combinations of `time_slot`, `day_type`, and `exam_period`).
- **Governed metric view (`mart.v_facility_usage`):** Row-level `security_invoker = true` view exposing `visits_per_open_hour`; rollups always compute `ROUND(SUM(visits)::numeric / NULLIF(SUM(hours_open), 0), 2)` (`0.61` campus-wide).
- **Library dashboard view (`mart.v_library_dashboard`):** Privacy-safe daily counts of valid library ID taps by facility, date, term, and exam-week flag. Dashboard totals use `SUM(visits)`; this deliberately differs from total facility gate headcount.
- **Governance & RLS:** Group role `facility_supervisor_grp` (`NOLOGIN`) and `sup_room` (`LOGIN`) restrict supervisor queries to `ROOM` rows (`444` rows / `816` visits) while revoking `SELECT` on `shared.dim_student` PII under RA 10173.

## Business Questions Answered (`sql/05_analytics_and_views.sql` & `sql/08_bonus_library_grades.sql`)

| # | Question | SQL Feature |
|---|---|---|
| Q1 | Weekly visits and governed `visits_per_open_hour` per facility, with facility totals, facility-type subtotals, and grand total | `GROUP BY ROLLUP` + `GROUPING()` + 4-way subtotal reconciliation |
| Q2 | Weekly busiest facility rankings (ties share rank) | `RANK() OVER (PARTITION BY week_start ORDER BY total_visits DESC)` |
| Q3 | Exam-week vs. non-exam-week average daily visits (`81.39` vs. `53.42`) | Two-stage daily aggregation over `shared.dim_date.is_exam_week` |
| Q4 | Peak occupancy rate (`MAX(peak_occupancy) / capacity`) and average daily bookings for rooms and labs | Semi-additive `MAX()` aggregation |
| Q5 | Library visits per student across all 5 colleges (`7,056` visits across `444` active students) | Conformed snowflaked rollup (`dim_student` -> `dim_program` -> `dim_college`) |
| Bonus | Pre-exam library visit surge (`+116.9%` / `+122.1%`) and correlation with numeric course grades (`r = -0.467` / `-0.377`) | Two-mart conformed drill-across (`mart.fct_library_attendance` + `mart.v_fct_grade`) |

## Repository Structure

| Path | Description |
|---|---|
| `shared/01_shared_dimensions.sql` | Conformed `shared` dimensions (`dim_term`, `dim_date`, `dim_college`, `dim_program`, `dim_student`, `dim_course`, `dim_section`) — unmodified |
| `source/01_library_source.sql`, `source/02_library_changes.sql`, `source/csv/` | Read-only Library office extract (`2026-05-10`), May 11–16 change batch, and matching CSV extracts |
| `source/01_grades_source.sql` | Read-only Grades office extract (`4,134` raw rows) for the cross-office enterprise bonus |
| `sql/00_init_schemas.sql` | DDL for `stg`, `int`, `rej`, `audit`, and `mart` schemas, PK/FK/CHECK constraints, and data-classification comments |
| `sql/01_stage_and_clean.sql` | Raw staging, cleaning, deduplication, reject routing (`12` daily + `20` visit rows), and initial `audit.load_log` |
| `sql/02_load_mart.sql` | Initial `MERGE` into `mart` dimensions/facts, orphan-key verification, and `audit.etl_watermark` initialization |
| `sql/03_dq_tests_and_audit.sql` | Non-circular `stg - DISTINCT stg` row/measure audit totals (`gap = 0`), 5 DQ test dimensions, and dynamic freshness alerts |
| `sql/04_incremental_cdc.sql` | Schema-drift check (`information_schema.columns`), watermark-filtered CDC `MERGE`, and 2-case idempotency proof |
| `sql/05_analytics_and_views.sql` | `mart.v_facility_usage` (`security_invoker = true`), Q1–Q5, and governed-metric Checks A & B |
| `sql/09_library_dashboard.sql` | `mart.v_library_dashboard` (`security_invoker = true`), privacy-safe library visit counts, and per-term reconciliation |
| `sql/06_performance_tune.sql` | Non-interactive `\gset` `EXPLAIN (ANALYZE, BUFFERS)` baseline vs. B-tree index (`Index Only Scan`, `0` heap fetches) |
| `sql/07_rls_governance.sql` | Least-privilege grants, RA 10173 `shared.dim_student` PII revoke, ROOM supervisor RLS, and a library-only read-only `metabase_library_ro` role with proof tests |
| `sql/08_bonus_library_grades.sql` | `mart.v_fct_grade` (`security_invoker = true`) cleaning/dedup view and Library + Grades conformed bonus query |
| `dashboard/` | Optional Metabase dashboard export or project file |
| `docs/` | Team contract (`01`), bus matrix & peer critiques (`02`), evidence checklist (`03`), dashboard setup (`04`), lineage (`05`), 1-page runbook (`06`), glossary & metric cards (`08`), ADR & dimensional model (`09`), timed recovery drill (`10`), and ETL signoff (`11`) |