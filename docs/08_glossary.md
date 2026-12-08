# Words used in the project

| Word | What it means | Example |
|---|---|---|
| Conformed (shared) dimension | A dimension that several marts use with the same keys and codes, so their facts can be compared | `shared.dim_student` is used by all six marts |
| Transaction fact | One row per event, added when the event happens and not changed after | one enrollment, one grade, one LMS event |
| Periodic snapshot fact | One row per thing per period, taken on a schedule whether or not anything happened | one row per facility per day |
| Accumulating snapshot fact | One row per process with several milestone dates. The row is **updated** as each milestone is reached | one applicant: applied, exam, result, confirmed, enrolled |
| Factless fact | A fact table with keys and no measure. You count its rows | one row per student visit to the library |
| Degenerate dimension | An id from the source kept in the fact row as a column, with no dimension table of its own | a receipt number, a visit id |
| Junk dimension | One small dimension that holds several unrelated flags or codes, one row per combination that occurs | visit purpose and a yes or no flag |
| Mini-dimension | A small dimension split off from a large one to hold attributes that change often or are stored as bands | score band and feeder school of an applicant |
| SCD Type 1 | A changed attribute is overwritten. No history | fixing a misspelt name |
| SCD Type 2 | A change closes the old row (`valid_to`, `is_current = false`) and adds a new row with a new key. History is kept | a student shifts program |
| Watermark | The newest change time you have already loaded. The next load reads only rows after it | `max(updated_at)` saved in an `audit` table |
| Late-arriving row | A row whose business date is old but which reaches you after you loaded that date | a grade posted two weeks late |
| Partition | One table stored as several pieces by a key such as month, so a query reads only the pieces it needs | LMS events partitioned by month |
| Governed metric | A measure defined once, in one place, that every query and chart reuses | net sales in the case study |

## Governed metric card: visits per open hour

| Field | Value |
|---|---|
| Business definition | The average number of facility visits generated for each open hour. |
| Formula | `ROUND(SUM(visits)::numeric / NULLIF(SUM(hours_open), 0), 2)` |
| Source | `mart.fct_facility_day.visits` and `mart.fct_facility_day.hours_open`, exposed by `mart.v_facility_usage`. |
| Grain | Daily facility rows rolled up to the requested reporting level. |
| Grain it can be shown at | Facility, facility type, week, and grand-total levels. |
| Excludes | Closed hours and rows with `hours_open = 0` from the denominator; detail rows must be aggregated before the ratio is calculated. |
| Owner | Group 6 Query Analyst; `mart.v_facility_usage.visits_per_open_hour` is the governed output. |
| Check | Run both governed-metric checks; direct view aggregation and facility-first rollup must return the same ratio. |

## Dashboard metric card: library visits

| Field | Value |
|---|---|
| Business definition | Number of validated student ID taps recorded at library facilities. |
| Formula | `SUM(visits)` from `mart.v_library_dashboard`, where each daily facility row's `visits` is the count of matching `mart.fct_library_attendance` rows. |
| Source | `mart.fct_library_attendance`, grouped by library facility and open date in `mart.v_library_dashboard`. |
| Grain | One row per library facility per open date; dates with no valid taps have `visits = 0`. |
| Filter | Dashboard `term_code`; default `2025-2` (Second Semester). |
| Excludes | Rooms, labs, visitors without a valid student ID tap, and student identifiers. |
| Owner | Group 6 Query Analyst. |
| Check | `sql/09_library_dashboard.sql` reconciles the view totals to the library attendance fact per term. |
