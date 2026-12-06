# Query Analyst notes

**Analyst:** Andrei Cupalao  
**Project:** Group 6 TEDW — Library and facilities use

This note tracks the Query Analyst work and results recorded while validating
`sql/05_analytics_and_metric.sql` and `sql/08_bonus_library_grades.sql`. The
current Q1–Q5, governed-metric, and bonus results reflect the post-CDC mart.
The explicitly labeled initial-load Q5 table is retained for comparison.

## Assigned work

- Answer the five business questions in analytical SQL.
- Use `ROLLUP` or `CUBE` and reconcile subtotals to the grand total.
- Use a window function to rank facilities.
- Define the governed **visits per open hour** metric once and use its view.
- Show two different queries reading that view and agreeing on the total.
- Demonstrate a join through `shared.dim_student`, `shared.dim_program`, and
  `shared.dim_college`.
- Optional bonus: join Library and Grades for an enterprise question.

The analyst script contains the governed view, Q1–Q5, and the two-query metric
comparison. The optional Library + Grades query is separate.

## Recorded answers

| Question | Approach | Result recorded |
|---|---|---|
| Q1 — Weekly facility visits, type subtotals, and grand total | `ROLLUP` over facility type, facility, and week; reconciliation compares the grand total, type subtotals, weekly detail, and fact total. | All four reconciliation totals were **12,362**; `check_passed = true`. Type subtotals: **LIBRARY 10,514**, **LAB 1,032**, **ROOM 816**. |
| Q2 — Busiest facilities by week | Sum visits by facility/week and rank with `RANK()` partitioned by week; ties share a rank. | Query returned **296 rows** across 37 weeks. **General Reference** most frequently ranked first; there was a tie with Learning Commons on **2025-09-15**. |
| Q3 — Exam-week versus non-exam-week daily visits | First sum all facility visits per date, then compare the average daily total by exam-week flag. | Exam weeks: **18 days**, **1,465 visits**, **81.39 visits/day**. Non-exam weeks: **204 days**, **10,897 visits**, **53.42 visits/day**. Visits were higher on exam-week days; this is not evidence that exams caused the increase. |
| Q4 — Room/lab occupancy and bookings | Maximum peak occupancy divided by the matching capacity; average bookings per open day. | **LAB-C01:** capacity 40, 222 days, max occupancy 7, peak rate 0.175, 0.00 bookings/day. **RM-D01:** capacity 10, 222 days, max occupancy 3, peak rate 0.300, 3.84 bookings/day. **RM-D02:** capacity 10, 222 days, max occupancy 2, peak rate 0.200, 3.92 bookings/day. |
| Q5 — Library use per student by college | Count attendance fact rows by the student's historical college, then divide by the distinct known students whose college affiliation was valid at any point in the attendance date range. | In the **post-CDC** result, College of Business Administration ranked highest at **16.5000 visits per student**. |

## Q5 population definition

For this query, “all students” means distinct known students whose Type 2
college affiliation overlaps the attendance date range. The numerator uses each
visit's historically valid `student_key`, so a visit is attributed to the
student's college on that visit date. `COUNT(DISTINCT student_id)` prevents a
student with multiple Type 2 versions from being counted more than once for the
same college. A student who changed colleges during the range can be included
once in each college they belonged to during that period.

The query excludes the unknown student row, includes colleges with no visits
with a zero visit count, and sorts the highest visits-per-student rate first.

### Q5 initial-load output recorded from pgAdmin

| College | Student population | Library visits | Visits per student |
|---|---:|---:|---:|
| College of Business Administration | 76 | 1,201 | 15.8026 |
| College of Science | 79 | 1,235 | 15.6329 |
| College of Engineering | 94 | 1,416 | 15.0638 |
| College of Computer Studies | 112 | 1,658 | 14.8036 |
| College of Arts and Letters | 83 | 1,204 | 14.5060 |

These five college visit counts sum to **6,714**, matching the initial-load
attendance fact count. This is not yet the final post-CDC Q5 output.

### Q5 final post-CDC output

| College | Student population | Library visits | Visits per student |
|---|---:|---:|---:|
| College of Business Administration | 76 | 1,254 | 16.5000 |
| College of Science | 79 | 1,286 | 16.2785 |
| College of Engineering | 94 | 1,491 | 15.8617 |
| College of Computer Studies | 112 | 1,744 | 15.5714 |
| College of Arts and Letters | 83 | 1,281 | 15.4337 |

These visit counts sum to **7,056**, matching the post-CDC attendance fact
count. College of Business Administration remains highest.

## Governed metric results

`mart.v_facility_usage` defines daily visits per open hour as
`visits / hours_open`. For aggregates, follow its documented rule:

```sql
ROUND(SUM(visits)::numeric / NULLIF(SUM(hours_open), 0), 2)
```

Do not average daily ratios to produce an aggregate ratio. The view and its
metric comment are in `sql/05_analytics_and_metric.sql`. Two metric checks are
now appended to the script: one aggregates the view directly; the other first
aggregates by facility and then rolls up those totals. Both checks were run
separately in pgAdmin and returned the same result:
**11,649 visits**, **19,412.00 open hours**, and **0.60 visits per open hour**.
Those are initial-load figures. After rerunning the script against the
post-CDC mart, both checks returned **12,362 visits**, **20,128.00 open
hours**, and **0.61 visits per open hour**.

## Optional Library + Grades bonus

The official Grades ZIP contains the source data, data dictionary, shared
dimensions, and change batch, but not the bonus query itself. The query
deliverable is `sql/08_bonus_library_grades.sql`; it requires
`src.grades` from the attached `01_grades_source.sql` to be loaded into the same
database as the Library mart. It normalizes the source's term aliases, keeps the
latest row per grade ID, joins students and terms through the shared dimensions,
and keeps final grades from 1.00 to 3.00 in 0.25 steps plus 5.00. `INC` is valid
but excluded from numeric averages.

The source loader completed in pgAdmin/PowerShell and reported **4,134 rows**
loaded into `src.grades`; the loaded source file matches the official ZIP.

It compares library visits per open day in the seven Monday–Saturday days before
each exam week with regular non-exam days, then relates student-term pre-exam
visit counts to average numeric final grades. Lower numeric grades are treated
as better.

### Final post-CDC results recorded from pgAdmin

| Term | Pre-exam days | Pre-exam visits | Pre-exam visits/day | Regular days | Regular visits | Regular visits/day | Change | Graded student-terms | With pre-exam visits | Visit/grade correlation | Avg grade with visits | Avg grade without visits |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 2025-1 — First Semester | 12 | 661 | 55.08 | 90 | 2,285 | 25.39 | +116.9% | 420 | 310 | -0.467 | 1.99 | 2.56 |
| 2025-2 — Second Semester | 12 | 698 | 58.17 | 90 | 2,357 | 26.19 | +122.1% | 407 | 316 | -0.377 | 2.03 | 2.53 |

Visits per open day were higher in the seven days before exam weeks in both
terms. Pre-exam visit counts were negatively correlated with numeric final
grades; students with pre-exam visits also had lower average numeric grades.
Because lower grade values are better, these results are consistent with more
pre-exam library use accompanying better grades. This is an association, not
evidence that library visits caused better grades.

## Does the assignment PDF help with Q5?

Yes. It confirms the intended business question, identifies the shared student,
program, and college dimensions, and the project model specifies a historical
Type 2 student join. It helps determine how to write Q5, but it does not supply
the query output or which college ranks first.
