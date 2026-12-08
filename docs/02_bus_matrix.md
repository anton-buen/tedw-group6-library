# Enterprise bus matrix

The bus matrix shows which business process uses which dimension. Fill in **your office's row**: put an X under
every dimension your fact table uses, and add your own dimensions in the last column. Put the filled table in your PDF.

| Business process (office) | Fact table | dim_date | dim_term | dim_student | dim_program | dim_college | dim_course | dim_section | Your own dimensions |
|---|---|---|---|---|---|---|---|---|---|
| Enrollment (Registrar) | | | | | | | | | |
| Grading (Grades) | | | | | | | | | |
| Billing and payments (Student Accounts) | | | | | | | | | |
| LMS activity (LMS) | | | | | | | | | |
| Admissions and scholarships (Admissions) | | | | | | | | | |
| Facility use (Library) | fct_facility_day | X | X | | | | | | dim_facility |
| Facility attendance (Library) | fct_library_attendance | X | X | X | X | X | | | dim_facility, dim_visit_context, visit_id (degenerate) |
| Retail sales (Campus Store case study) | fct_sales | X | X | | | | | | dim_branch, dim_product, dim_customer |

`dim_program` and `dim_college` are reached through `dim_student` (a student belongs to a program, a program to a college).
Mark them with X when your questions group by them.

*(Enterprise bonus note: `sql/08_bonus_library_grades.sql` also builds `mart.v_fct_grade` over `src.grades` conformed to `shared.dim_term`, `shared.dim_student`, `shared.dim_course`, and `shared.dim_section` so pre-exam library attendance drills across to term course grades via `student_key` and `term_key`.)*

## Model critique (five sentences)

Each group reads the star schema of the next group and writes five sentences: one thing that is clear, one thing that
could break, one question about the grain, one about a dimension, and one suggestion.

| Your group | You review |
|---|---|
| Project Group 1 | Project Group 2 |
| Project Group 2 | Project Group 3 |
| Project Group 3 | Project Group 4 |
| Project Group 4 | Project Group 5 |
| Project Group 5 | Project Group 6 |
| Project Group 6 | Project Group 1 |

### Group 6 critique exchange

**Critique written for Project Group 1 (Registrar):**
1. **Clear:** Grouping the central `fct_enrollment` fact table with clear `PK`/`FK` labels, SCD Type 2 tracking (`valid_from`, `valid_to`, `is_current`) on `dim_student`, and explicit Type 1/Type 2 notes makes the intended registrar structure and dimension relationships easy to follow at a glance.
2. **Could break:** Repeating `is_enrolled` and `is_dropped` on both `fct_enrollment` and `dim_enrollment_status` (as `smallint` vs. `int`) and leaving `dim_section.course_key` without a connector line to `dim_course` can cause double-counted flags or schema-drift mismatches if rolled up inconsistently.
3. **Grain question:** Does one row in `fct_enrollment` represent one student-section enrollment record (or snapshot/event per `enrollment_id`), and how are drop or status-change updates handled so `is_enrolled` and `is_dropped` are never counted twice?
4. **Dimension question:** Why is `dim_enrollment_status` modeled as a separate dimension carrying `is_enrolled` and `is_dropped` alongside the snowflaked `dim_student` -> `dim_program` -> `dim_college` hierarchy, and which table governs status rollups when a student drops a course?
5. **Suggestion:** Add a connecting line from `dim_section.course_key` to `dim_course` and keep additive/semi-additive flags (`is_enrolled`, `is_dropped`) governed in one place with explicit aggregation rules so `SUM` rollups stay unambiguous.

**Critique received from Project Group 5 (LMS):**
1. **Clear:** Splitting the mart into a periodic snapshot (one row per facility per open day) and a factless attendance fact (one row per valid gate tap) keeps the daily facility picture apart from individual student visits, and each grain fits in one sentence.
2. **Could break:** `peak_occupancy` is not additive, so a `ROLLUP` or dashboard that `SUM`s it across days or facilities will give a meaningless total; it needs `MAX` or `AVG`, and that rule should be written next to the column.
3. **Grain question:** If a student taps more than once in the same visit (for example in and out, or a double tap at the gate), do you get several rows with the same `visit_id`, and do you then count visits with `COUNT(*)` or `COUNT(DISTINCT visit_id)`?
4. **Dimension question:** `shared.dim_date` already has `is_exam_week` and `is_weekend`, so why copy `is_exam_week` and `day_type` into `dim_visit_context`, and which value wins if the two ever disagree?
5. **Suggestion:** Define "visits" once as your governed metric (for example `COUNT(DISTINCT visit_id)` in one view over `fct_library_attendance`) and add a test that `fct_facility_day.visits` matches it for every facility and day, so your two facts always reconcile.

**What this proves:** Peer review confirmed our dual-fact grain and prompted documenting `peak_occupancy` as semi-additive (`MAX`/`AVG`, never `SUM`) in the PostgreSQL catalog, while verifying that `visit_id` is a `PRIMARY KEY` (`COUNT(*) = COUNT(DISTINCT visit_id)`) and `dim_visit_context.is_exam_week` is populated directly from `shared.dim_date` so it cannot drift. Because `fct_facility_day.visits` (`12,362` total headcount visits) intentionally covers broader facility traffic than `fct_library_attendance` (`7,056` validated student ID gate taps), we govern `visits_per_open_hour` in a row-level view (`mart.v_facility_usage`) rather than equating the two tables.
