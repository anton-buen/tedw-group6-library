# Source data dictionary: Library and facilities use

Everything in schema `src` is text, exactly as the extract arrived. An empty value arrives as `NULL`.
The office's rules below say what **valid** data looks like. Not every row follows them. Finding the rows that do not is part of your first load.

For each problem you find, decide: can a rule fix it safely (**fix**), or not (**reject**)? A row that cannot be fixed by a rule goes to your reject table with a reason. Do not guess a value.

## src.facilities: one row per facility

| Column | Meaning | Office's rule |
|---|---|---|
| `facility_code, facility_name, facility_type, capacity, building` | the facility | clean. Types: `LIBRARY`, `ROOM`, `LAB` |

## src.facility_daily: one row per facility per day it was open

| Column | Meaning | Office's rule |
|---|---|---|
| `facility_code` | which facility | must be in `src.facilities`. Letter case, spaces around the code, and a space in place of the hyphen do not matter |
| `usage_date` | the day | exported in more than one format. Facilities are open Monday to Saturday in term time |
| `visits` | people counted at the gate | a whole number, 0 or more. It counts everyone, so it is at least the number of student visits that day |
| `bookings` | room bookings | 0 for a library section |
| `hours_open, peak_occupancy` | hours open, and the most people inside at one time |  |
| `updated_at` | last time the gate system wrote this row | always `YYYY-MM-DD HH:MM:SS`. Safe to use as a watermark |

## src.library_visits: one row per student visit (ID tap at the gate)

| Column | Meaning | Office's rule |
|---|---|---|
| `visit_id` | the tap's id | after cleaning, one row per id |
| `student_id` | who | class standard after cleaning |
| `facility_code, visit_date, time_in` | where and when | same cleaning as above |
| `recorded_at` | when the row was saved | safe to use as a watermark |

## More rules

- The gate system sometimes sends the same row more than once. If the copies are exactly equal, keep one.
- A daily row with a count that is not a whole number of 0 or more, or with an unknown facility, cannot be fixed by a rule. Reject it with a reason.
- A visit whose student is not in `shared.dim_student` cannot be fixed by a rule. Reject it, or load it with `student_key = -1`. Choose one and write it in your ADR.
- **Completeness:** every facility has one row for every open day. Some days are missing in the first extract.
- **Freshness:** a facility whose newest daily row is more than 2 days older than the load date is **stale**. Load date: **2026-05-10**.

## Keys from the shared dimensions

- `student_key`: find the row of `shared.dim_student` for the student id **and** the day: `valid_from` ≤ day < `valid_to`. A student who shifted program has two rows.
- `date_key` is the date as a number (`20260317`). `term_key` is the term as a number (`20251`). `-1` means none.
- `course_key` and `section_key` come from `shared.dim_course` and `shared.dim_section`. `-1` means none.
