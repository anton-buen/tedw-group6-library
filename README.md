# TEDW office pack: Library and facilities use

CSELEC1C Data Warehousing · Course Project: Thomasian Enterprise Data Warehouse · assigned to **Project Group 6**

Everything your group needs to build this office's data mart is in this folder. Make a new GitHub repository
for your group, copy this folder into it, and work there. The data is practice data made for this course.
It is not real student data.

## What you are given, and what you build

| Given | Where |
|---|---|
| The shared dimensions every mart uses, already loaded with data | `shared/01_shared_dimensions.sql` |
| Your office's raw source data (SQL for `psql`, and the same rows as CSV) | `source/01_library_source.sql`, `source/csv/` |
| Optional Library + Grades enterprise bonus source | `source/01_grades_source.sql` |
| A change batch that arrives after your first load | `source/02_library_changes.sql` |
| What each source column means and what counts as valid | `docs/00_source_data_dictionary.md` |
| The class standards every group follows | `docs/01_team_contract.md` |
| The bus matrix to fill in your row | `docs/02_bus_matrix.md` |
| What to put in your PDF, criterion by criterion | `docs/03_evidence_checklist.md` |
| How to start a dashboard tool (the dashboard is optional) | `docs/04_dashboard_quick_start.md` |
| Templates | `docs/05_lineage_template.md`, `docs/06_runbook_template.md`, `docs/07_peer_evaluation_form.md` |
| The words used in the project, in plain terms | `docs/08_glossary.md` |

There is **no pre-made mart**. Staging, cleaning, the fact and your own dimensions, the tests, the loads,
the queries, the governed metric, security and the runbook are your work. Reuse the patterns you built in the
Campus Store case study.

## Set up (10 minutes)

You need PostgreSQL 16 with `psql`. In a terminal, inside this folder (not inside `psql`):

```
createdb tedw
psql -d tedw -f shared/01_shared_dimensions.sql
psql -d tedw -f source/01_library_source.sql
psql -d tedw
```

Each file prints row counts when it finishes. To start over at any time: `dropdb tedw`, then run the commands again.

**Rules for the source.** Schema `src` is the office's system. Read from it, never edit it by hand. Only the
numbered files change it. Run each of them **once**, in order.

**Rules for the shared dimensions.** Schema `shared` is the same for all six groups. Use its keys in your fact.
Do not change its keys or codes. If you think something in it is wrong, tell your teacher.

## What happens in the source, and when

| File | What happened | You use it for |
|---|---|---|
| `source/01_library_source.sql` | The first extract. Load date to use: **2026-05-10** | First full load, cleaning, tests, audit totals |
| `source/02_library_changes.sql` | The week of May 11 to 16, 2026, days that were missing from the first extract and arrive late, and daily counts that were corrected (the same facility and day, new count, newer `updated_at`). | Incremental (CDC) load. Write down your watermark **before** you run it |
| A third file, given in class on presentation day | The office's system is upgraded. You are not told what changes. | **Long Test 4**, taken by your group right after the presentations. It is not part of the project PDF |

## Your mart

**Fact table.** `fct_facility_day`, a **periodic snapshot**. Grain: **one row per facility per day.** Plus `fct_library_attendance`, a **factless** fact: one row per student visit.

**Facts.** `visits`, `bookings`, `hours_open`, `peak_occupancy`, and the ratios you derive from them (visits per open hour, occupancy rate). The factless table has no measure: you count its rows.

**Dimensions.** `dim_date`, `dim_term`, `dim_student` (for attendance), plus your own `dim_facility` and a junk dimension for the low-cardinality attributes of a visit. `visit_id` is a degenerate dimension.

This is the starting point, not the finished design. The star schema, the SCD type of each attribute and
the reasons are your group's work (Data Architect).

## Business questions

Your mart must answer five questions. Start from these. You may replace up to two with your own.

| # | Question |
|---|---|
| Q1 | How many visits does each facility get per week, with a subtotal per facility type and a grand total? |
| Q2 | Which facilities are the busiest each week? Rank them. |
| Q3 | Do visits rise in exam weeks? Compare average daily visits in exam weeks and other weeks. |
| Q4 | How full do the rooms and the lab get? Peak occupancy divided by capacity, and bookings per day. |
| Q5 | Students of which college use the library most, per student? |

At least one answer must use `ROLLUP` or `CUBE` with subtotals checked against the grand total, and at least
one must use a window function.

## Your deep-dive topic

**Junk and degenerate dimensions, and a governed metric.** Put the low-cardinality attributes of a visit (time-of-day band, weekday or Saturday, exam week or not) into one junk dimension and keep `visit_id` as a degenerate dimension. Define the metric **visits per open hour** once, in a view, and use that one definition in every query that reports it.

The deep dive is graded inside the rubric criterion it belongs to. `docs/03_evidence_checklist.md` says where.

## Row-level security for this mart

One policy is enough: a facility supervisor role that sees only the rows of its own facility type. Test it by connecting as that role.

## How you know your numbers are right

You are not given the expected totals. Your proof is your own audit query: source rows = loaded rows
+ rejected rows + duplicates removed, and every difference is explained. Run it after every load.
Your teacher has the expected counts for each step and will compare.

## Files in `source/csv/`

- `facilities.csv`
- `facility_daily.csv`
- `facility_daily_changes.csv`
- `library_visits.csv`
- `library_visits_changes.csv`

The CSV files hold the same rows as the SQL files. Use them if your group loads with dbt or Python.
An empty value in a CSV arrives as `NULL` in the database.
