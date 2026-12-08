# Architecture decision record and dimensional model

**Group:** Group 6  
**Office:** Library and facilities use  
**Done by:** Antonio Buenafe (Data Architect)

## 1.1 Office, scope and business questions

**Office:** Library and facilities use.

**Scope:** This data mart tracks daily use across eight campus facilities (five library sections and two discussion rooms in Miguel de Benavides Library, plus Computer Lab C01 in Roque Ruaño Building) and student ID taps at the gate during Monday to Saturday term operations. It combines a daily facility snapshot with a factless student attendance table and joins to the shared enterprise dimensions (`shared.dim_date`, `shared.dim_term`, `shared.dim_student`, `shared.dim_program`, and `shared.dim_college`). The mart covers weekly visit totals, facility rankings, exam-week comparisons, room and lab occupancy, college-level library use per student, and cross-mart analysis with Grades.

| # | Business question |
|---|---|
| Q1 | How many visits does each facility get per week, with a subtotal per facility type and a grand total? |
| Q2 | Which facilities are the busiest each week? Rank them. |
| Q3 | Do visits rise in exam weeks? Compare average daily visits in exam weeks and other weeks. |
| Q4 | How full do the rooms and the lab get? Peak occupancy divided by capacity, and bookings per day. |
| Q5 | Students of which college use the library most, per student? |

## 1.2 Architecture decision record (ADR)

**Choice:** Kimball dimensional bus architecture, built across the contract schemas in PostgreSQL 16 (`src`, `stg`, `int`, `mart`, `shared`, `rej`, and `audit`).

**Why Kimball:** All six TEDW offices already share one set of conformed dimensions in schema `shared` (`dim_date`, `dim_term`, `dim_college`, `dim_program`, `dim_student`, `dim_course`, and `dim_section`). Building a star schema directly on top of these shared keys keeps queries short for `ROLLUP`, window functions, and cross-office joins such as Library and Grades. It also matches the structure of our five business questions, where users slice daily counts and student taps by date, term, facility, college, and visit context, and lets our group build and test the mart cleanly within the sprint.

**Option turned down:** Inmon (building a normalized 3NF enterprise database before creating office marts). Because the conformed university dimensions are already provided in `shared`, adding a separate 3NF integration layer between `int` and `mart` would add extra tables and joins without solving any new modeling problem for our office. It would also slow down reporting queries and take time away from data-quality checks, incremental loading, and security testing.

**Rule for unknown students in `src.library_visits`:** A visit whose cleaned `student_id` is not in `shared.dim_student` is sent to `rej.rej_library_visits` with `reject_reason = 'unknown_student_id'`, rather than loaded with `student_key = -1`. Rejecting unmatched IDs keeps Q5 (visits per student by college) and shared-dimension joins clean while keeping every source row accounted for under the audit rule (`source rows = loaded + rejected + duplicates removed`).

## 2.1 Fact table grain and type

- **`mart.fct_facility_day` (Periodic snapshot):** One row per facility per open day (Monday to Saturday in term time), storing additive daily counts (`visits`, `bookings`, `hours_open`) and semi-additive `peak_occupancy` (aggregated across dates with `MAX` or `AVG`, never summed).
- **`mart.fct_library_attendance` (Factless fact):** One row per valid student gate tap at a facility, with no numeric measure (usage is measured by counting rows) and `visit_id` kept in the fact row as a degenerate dimension.

## 2.2 Star schema diagram

```mermaid
erDiagram
    shared_dim_date ||--o{ mart_fct_facility_day : "date_key"
    shared_dim_term ||--o{ mart_fct_facility_day : "term_key"
    mart_dim_facility ||--o{ mart_fct_facility_day : "facility_key"

    shared_dim_date ||--o{ mart_fct_library_attendance : "date_key"
    shared_dim_term ||--o{ mart_fct_library_attendance : "term_key"
    shared_dim_student ||--o{ mart_fct_library_attendance : "student_key"
    mart_dim_facility ||--o{ mart_fct_library_attendance : "facility_key"
    mart_dim_visit_context ||--o{ mart_fct_library_attendance : "visit_context_key"

    shared_dim_program ||--o{ shared_dim_student : "program_key"
    shared_dim_college ||--o{ shared_dim_program : "college_key"

    mart_fct_facility_day {
        int facility_key PK,FK
        int date_key PK,FK
        int term_key FK
        int visits
        int bookings
        numeric hours_open
        int peak_occupancy
        timestamp source_updated_at
    }

    mart_fct_library_attendance {
        text visit_id PK
        int date_key FK
        int term_key FK
        int student_key FK
        int facility_key FK
        int visit_context_key FK
        time time_in
        timestamp source_recorded_at
    }

    mart_dim_facility {
        int facility_key PK
        text facility_code
        text facility_name
        text facility_type
        int capacity
        text building
        date valid_from
        date valid_to
        boolean is_current
    }

    mart_dim_visit_context {
        int visit_context_key PK
        text time_of_day_band
        text day_type
        boolean is_exam_week
    }

    shared_dim_date {
        int date_key PK
        date full_date
        smallint day_of_week
        smallint week_of_year
        boolean is_exam_week
        int term_key FK
    }

    shared_dim_term {
        int term_key PK
        text term_code
        text term_name
    }

    shared_dim_student {
        int student_key PK
        text student_id
        text full_name
        int program_key FK
        smallint year_level
        date valid_from
        date valid_to
        boolean is_current
    }

    shared_dim_program {
        int program_key PK
        text program_code
        text program_name
        int college_key FK
    }

    shared_dim_college {
        int college_key PK
        text college_code
        text college_name
    }
```

## 2.3 Dimension attributes and SCD types

| Dimension | Attribute | SCD type | Reason |
|---|---|---|---|
| `mart.dim_facility` | `facility_code` | Business key | Source code that identifies each facility; kept as a column and not used as the surrogate key. |
| `mart.dim_facility` | `facility_name` | Type 1 | Spelling fixes or minor label edits can overwrite the current value without keeping history. |
| `mart.dim_facility` | `building` | Type 1 | Facilities in this office belong to fixed rooms; correcting a building label does not require historical splits. |
| `mart.dim_facility` | `capacity` | Type 2 | Changing seat capacity changes historical occupancy rates (`peak_occupancy / capacity`), so past capacity must be kept. |
| `mart.dim_facility` | `facility_type` | Type 2 | Reclassifying a room or lab changes facility-type subtotals and row-level security scope across time. |
| `mart.dim_visit_context` | `time_of_day_band`, `day_type`, `is_exam_week` | Static (no change) | Junk dimension pre-populated with all 12 fixed combinations (`3 x 2 x 2`); rows are never overwritten. |
| `shared.dim_student` | `program_key`, `year_level` | Type 2 (shared) | Maintained in `shared`; joined by `student_id` and `valid_from <= visit_date < valid_to` so visits map to the student's college at the time of the visit. |
| `shared.dim_student` | `full_name` | Type 1 (shared) | Maintained in `shared`; name corrections overwrite in place. |

## 2.4 Enterprise bus matrix row

| Business process (office) | Fact table | dim_date | dim_term | dim_student | dim_program | dim_college | dim_course | dim_section | Your own dimensions |
|---|---|---|---|---|---|---|---|---|---|
| Facility use (Library) | `fct_facility_day` | X | X | | | | | | `dim_facility` |
| Facility attendance (Library) | `fct_library_attendance` | X | X | X | X | X | | | `dim_facility`, `dim_visit_context`, `visit_id` (degenerate) |

## 2.5 Model critique (five sentences)

**Critique written for Project Group 1 (Registrar):**
1. **Clear:** Grouping the central `fct_enrollment` fact table with clear `PK`/`FK` labels, SCD Type 2 tracking (`valid_from`, `valid_to`, `is_current`) on `dim_student`, and explicit Type 1/Type 2 notes makes the registrar structure and dimension relationships easy to follow at a glance.
2. **Could break:** Repeating `is_enrolled` and `is_dropped` on both `fct_enrollment` (`smallint`) and `dim_enrollment_status` (`int`), and leaving `dim_section.course_key` without a connector line to `dim_course`, can cause double-counted flags or join mismatches if rolled up inconsistently.
3. **Grain question:** Does one row in `fct_enrollment` represent one student-section enrollment record (or one event/snapshot per `enrollment_id`), and how are drops or status changes handled so `is_enrolled` and `is_dropped` are never counted twice?
4. **Dimension question:** Why is `dim_enrollment_status` modeled as a separate dimension carrying `is_enrolled` and `is_dropped` alongside the snowflaked `dim_student` -> `dim_program` -> `dim_college` hierarchy, and which table governs status rollups when a student drops a course?
5. **Suggestion:** Add a connecting line from `dim_section.course_key` to `dim_course` and keep additive/semi-additive flags (`is_enrolled`, `is_dropped`) governed in one place with explicit aggregation rules so `SUM` rollups stay unambiguous.

**What this proves:** Reviewing Group 1's Registrar star schema confirmed conformed bus alignment across `shared.dim_student`, `dim_program`, `dim_college`, `dim_term`, `dim_course`, and `dim_section` while flagging duplicated status indicators (`is_enrolled`/`is_dropped`) and an unconnected `course_key` link on `dim_section`.

**Critique we received from Group 5 (LMS):**
1. **Clear:** Splitting the mart into a periodic snapshot (one row per facility per open day) and a factless attendance fact (one row per valid gate tap) keeps the daily facility picture apart from individual student visits, and each grain fits in one sentence.
2. **Could break:** `peak_occupancy` is not additive, so a `ROLLUP` or dashboard that `SUM`s it across days or facilities will give a meaningless total; it needs `MAX` or `AVG`, and that rule should be written next to the column.
3. **Grain question:** If a student taps more than once in the same visit (for example in and out, or a double tap at the gate), do you get several rows with the same `visit_id`, and do you then count visits with `COUNT(*)` or `COUNT(DISTINCT visit_id)`?
4. **Dimension question:** `shared.dim_date` already has `is_exam_week` and `is_weekend`, so why copy `is_exam_week` and `day_type` into `dim_visit_context`, and which value wins if the two ever disagree?
5. **Suggestion:** Define "visits" once as your governed metric (for example `COUNT(DISTINCT visit_id)` in one view over `fct_library_attendance`) and add a test that `fct_facility_day.visits` matches it for every facility and day, so your two facts always reconcile.

**What this proves:** Peer review confirmed our dual-fact grain and prompted documenting `peak_occupancy` as semi-additive (`MAX`/`AVG`, never `SUM`) in the PostgreSQL catalog, while verifying that `visit_id` is a `PRIMARY KEY` (`COUNT(*) = COUNT(DISTINCT visit_id)`) and `dim_visit_context.is_exam_week` is populated directly from `shared.dim_date` so it cannot drift. Because `fct_facility_day.visits` (`12,362` total headcount visits) intentionally covers broader facility traffic than `fct_library_attendance` (`7,056` validated student ID gate taps), we govern `visits_per_open_hour` in a row-level view (`mart.v_facility_usage`) rather than equating the two tables.

## 2.6 Deep dive: junk and degenerate dimensions

- **Junk dimension (`mart.dim_visit_context`):** Holds three low-cardinality attributes of a visit in one 12-row table referenced by `visit_context_key`:
  - `time_of_day_band`: `Morning` (`08:00` to `11:59`), `Afternoon` (`12:00` to `16:59`), `Evening` (`17:00` to `19:59`).
  - `day_type`: `Weekday` (Monday to Friday, `day_of_week` 1 to 5) or `Saturday` (`day_of_week = 6`).
  - `is_exam_week`: `false` or `true` from `shared.dim_date.is_exam_week`.
- **Degenerate dimension (`visit_id`):** Kept directly on `mart.fct_library_attendance` as its primary key (`V600001`, etc.) with no separate dimension table, enforcing one row per tap and linking each fact row back to `src.library_visits`.

**Queries to capture sample rows for the PDF (run after initial load):**

```sql
SELECT *
FROM mart.dim_visit_context
ORDER BY visit_context_key;

SELECT visit_id, date_key, student_key, facility_key, visit_context_key, time_in
FROM mart.fct_library_attendance
ORDER BY visit_id
LIMIT 5;
```

*(live `psql` outputs from the final merged run before exporting `Group6_TEDW.pdf`)*