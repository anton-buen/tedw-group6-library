# Evidence checklist for `Group6_TEDW.pdf`

One PDF, in this order. For each item show the query or command and its output (screenshot or pasted text), then one
or two sentences on what it proves. Write the name and role of the member who did it.

**Page 1:** Project Group 6, Library and Facilities Use, members and roles, and GitHub repository link.
**Page 2:** Signed team contract (`docs/01_team_contract.md`).

## 1. Requirements and architecture choice (10 points)

| # | Show this | Owner (Role) | Repository File |
|---|---|---|---|
| 1.1 | Your office, the scope of your mart in two or three sentences, and your 5 business questions. | Antonio Buenafe (Data Architect) | `docs/09_adr_and_model.md`, `README.md` |
| 1.2 | A half-page ADR: Kimball, Inmon or Data Vault, which one you chose and why, and one option you turned down. | Antonio Buenafe (Data Architect) | `docs/09_adr_and_model.md` |

## 2. Dimensional model and SCD design (15 points)

| # | Show this | Owner (Role) | Repository File |
|---|---|---|---|
| 2.1 | The grain of your fact table in one sentence, and its type (transaction, periodic snapshot, accumulating snapshot, factless). | Antonio Buenafe (Data Architect) | `docs/09_adr_and_model.md`, `sql/00_init_schemas.sql` |
| 2.2 | Your star schema diagram. | Antonio Buenafe (Data Architect) | `docs/09_adr_and_model.md` |
| 2.3 | A table of your dimension attributes with the SCD type of each (Type 1 or Type 2) and one reason. | Antonio Buenafe (Data Architect) | `docs/09_adr_and_model.md` |
| 2.4 | Your row of the bus matrix (`docs/02_bus_matrix.md`). | Antonio Buenafe (Data Architect) | `docs/02_bus_matrix.md` |
| 2.5 | The five-sentence critique you wrote for the next group, and the one you received. | Antonio Buenafe (Data Architect) | `docs/02_bus_matrix.md` |
| 2.6 | *Library deep dive:* the junk and degenerate dimensions (`mart.dim_visit_context` and `visit_id`), with sample rows. | Antonio Buenafe (Data Architect) & Marc Stephen Pangan (ETL Engineer) | `sql/00_init_schemas.sql`, `sql/02_load_mart.sql`, `docs/09_adr_and_model.md` |

## 3. Loading, quality and change handling (25 points)

| # | Show this | Owner (Role) | Repository File |
|---|---|---|---|
| 3.1 | **Staging.** Row counts of each `src` table next to its `stg_` table. They are equal. | Marc Stephen Pangan (ETL Engineer) | `sql/01_stage_and_clean.sql` |
| 3.2 | **Cleaning rules.** A table of your rules: the problem, fix or reject, and how many rows each rule touched. | Marc Stephen Pangan (ETL Engineer) | `sql/01_stage_and_clean.sql`, `docs/11_etl_engineer_signoff.md` |
| 3.3 | **Fact load.** Row count of your fact table. A query that proves no fact row has a missing key, and that every key exists in its dimension. | Marc Stephen Pangan (ETL Engineer) | `sql/02_load_mart.sql` |
| 3.4 | **Audit totals.** Source rows = loaded + rejected + duplicates removed, with every difference explained. | Althea Kate Fian (Data Steward) & Marc Stephen Pangan (ETL Engineer) | `sql/03_dq_tests_and_audit.sql` |
| 3.5 | **Tests.** Your test results table with at least one test each of completeness, validity, uniqueness, consistency, and freshness. | Althea Kate Fian (Data Steward) | `sql/03_dq_tests_and_audit.sql` |
| 3.6 | **Rejects.** The reject table grouped by reason, and sample rows. | Althea Kate Fian (Data Steward) | `sql/03_dq_tests_and_audit.sql` |
| 3.7 | **Incremental load (file 02).** Watermark before and after. Rows picked up, split into inserted and updated. One changed row before and after. Audit totals again. | Marc Stephen Pangan (ETL Engineer) | `sql/04_incremental_cdc.sql`, `sql/03_dq_tests_and_audit.sql` |
| 3.8 | **Ready for a schema change.** A query on `information_schema.columns` that lists the columns of your source tables next to the columns your staging expects. | Marc Stephen Pangan (ETL Engineer) | `sql/04_incremental_cdc.sql` |
| 3.9 | **Rerun.** Totals before and after running the whole load again: equal. | Marc Stephen Pangan (ETL Engineer) | `sql/04_incremental_cdc.sql`, `scripts/run_etl.sh` |

## 4. Physical design and performance (10 points)

| # | Show this | Owner (Role) | Repository File |
|---|---|---|---|
| 4.1 | One business question's plan with `EXPLAIN (ANALYZE, BUFFERS)` before any tuning: the join method, the buffers, the time. | Dwayne Anthony Ilano (Performance Tuner) | `sql/06_performance_tune.sql` |
| 4.2 | One improvement (B-tree index `idx_fct_library_attendance_student_key`) and the plan after it (`Index Only Scan`, `0` heap fetches). | Dwayne Anthony Ilano (Performance Tuner) | `sql/06_performance_tune.sql` |
| 4.3 | A two-row table: before and after, buffers and time, plus storage/write-cost comparison with the 500,000-row fact table in `lecture7_db.sql`. | Dwayne Anthony Ilano (Performance Tuner) | `sql/06_performance_tune.sql` |

## 5. Analytical SQL, semantic model and BI (15 points)

| # | Show this | Owner (Role) | Repository File |
|---|---|---|---|
| 5.1 | Business questions Q1–Q5 answered in SQL with outputs (`ROLLUP` in Q1, `RANK()` window function in Q2). | Andrei Cupalao (Query Analyst) | `sql/05_analytics_and_views.sql` |
| 5.2 | For the `ROLLUP` answer: the check that subtotals add up to the grand total (`check_passed = true`). | Andrei Cupalao (Query Analyst) | `sql/05_analytics_and_views.sql` |
| 5.3 | **One governed metric.** `mart.v_facility_usage` (`visits_per_open_hour`), metric card, and Checks A & B agreeing on `0.61`. | Andrei Cupalao (Query Analyst) | `sql/05_analytics_and_views.sql`, `docs/08_glossary.md` |

## 6. Governance, security and recovery (15 points)

| # | Show this | Owner (Role) | Repository File |
|---|---|---|---|
| 6.1 | **Row-level security.** `facility_supervisor_grp` and `sup_room`, RA 10173 `shared.dim_student` PII revoke, and owner vs. supervisor proof queries. | Althea Kate Fian (Data Steward) | `sql/07_rls_governance.sql` |
| 6.2 | **Lineage.** End-to-end Mermaid diagram from source files to `mart.v_facility_usage`. | Althea Kate Fian (Data Steward) | `docs/05_lineage_template.md` |
| 6.3 | **Recovery drill.** Timed `pg_dump` / `pg_dumpall`, `DROP TABLE ... CASCADE`, single-table vs. full `pg_restore`, 8-column catalog checks, and post-restore RLS proof. | Dwayne Anthony Ilano (Performance Tuner) | `docs/10_recovery_drill.md` |
| 6.4 | **Runbook.** One-page operational runbook with all 8 scenarios and 5 role contacts + backups. | Althea Kate Fian (Data Steward) | `docs/06_runbook_template.md` |

## 7. Integration and teamwork (10 points)

| # | Show this | Owner (Role) | Repository File |
|---|---|---|---|
| 7.1 | A query that joins your fact to `shared.dim_student`, `shared.dim_program`, and `shared.dim_college` with unchanged shared keys. | Andrei Cupalao (Query Analyst) | `sql/05_analytics_and_views.sql` (Q5) |
| 7.2 | A screenshot of your repository's merged pull requests: at least one per member, each reviewed by another member. | All 5 Members (Repo Lead: Antonio Buenafe) | GitHub Pull Requests tab |
| 7.3 | The commands from your README run on a laptop that never had the project, with the last lines of output. | Antonio Buenafe (Data Architect) & Marc Stephen Pangan (ETL Engineer) | `README.md`, `scripts/run_etl.sh` |

## Bonus: one enterprise question (up to 5 points)

- **Does library use rise before exams, and does it go with better grades? (Library + Grades)** — Owned by **Andrei Cupalao (Query Analyst)** (`source/01_grades_source.sql`, `sql/08_bonus_library_grades.sql`).

Answer one question that needs two offices: yours and one other. Load the other office's pack into your database
(its source tables have different names, so both fit in `src`), clean only the columns you need, and join through the
shared dimensions. Show the query, the output and two sentences on what it says. You also show it in your presentation.

- Do students with unpaid balances log in to the LMS less? (Student Accounts + LMS)
- Do scholars keep better grades than non-scholars? (Admissions + Grades)
- Does library use rise before exams, and does it go with better grades? (Library + Grades)
- Registrar: any question that joins enrollment with one other office, for example: do students with a heavier unit load submit late more often?

## Last page

Each member: three lines. What I built, what broke, what I would change.
