# Library attendance dashboard

The project includes a Metabase-ready dashboard source view for library attendance. Its headline metric counts validated student ID taps from `mart.fct_library_attendance`; this is intentionally different from the broader facility headcount metric in `mart.v_facility_usage`.

## Install the dashboard view

After running the warehouse build through `sql/05_analytics_and_views.sql`, install the view:

```bash
psql -P pager=off -v ON_ERROR_STOP=1 -d tedw -f sql/09_library_dashboard.sql
```

If you use the supervisor role, rerun `sql/07_rls_governance.sql` after creating the view so it receives the dashboard-view grant. The view uses `security_invoker = true`, so the existing facility-type row-level security still applies.

## Metabase setup

Metabase (free edition) is the fastest option. Apache Superset or Evidence also work. In the current Docker Compose
setup, PostgreSQL and Metabase share a Docker network, so connect to the database service directly:

1. Open `http://localhost:3000` and complete the one-time Metabase setup if needed.
2. Choose **PostgreSQL** and enter:
   - **Display name:** `Library attendance`
   - **Host:** `db` (the Compose service name; do not use `localhost` or `host.docker.internal`)
   - **Port:** `5432`
   - **Database name:** `tedw`
   - **Username:** `metabase_library_ro`
   - **Password:** the local `METABASE_PGPASSWORD` value from `.env`
   - **SSL:** off
3. Click **Test connection**, then **Save**.

The `metabase_library_ro` account is created by `sql/07_rls_governance.sql`. It can read library attendance data,
cannot access student PII, and cannot write to the fact tables. Keep `.env` private; never paste its password into
chat or commit it.

This Compose-to-Compose connection does not require changing WSL PostgreSQL settings or opening a port to the WSL
database. If using a different setup where PostgreSQL is outside the Compose network, use that database's reachable
host and follow your instructor's guidance before changing PostgreSQL network configuration.

## Assemble the dashboard

In Metabase, create questions using only `mart.v_library_dashboard`, then add them to one dashboard:

1. **Title:** “How are library visits changing, and which spaces are busiest?” Add a subtitle with the library attendance mart, selected term, and latest load date. Add a small date card using `MAX(load_date)` from the view so it updates on each load.
2. **Dashboard filter:** add a `term_code` filter and connect it to every question. Set the default to `2025-2` (Second Semester). The view's `load_date` is the latest `audit.load_log.load_date` for `library_visits`.
3. **Headline number:** summarize `visits` with **Sum** and name it “Library visits”. This is the governed metric: one valid attendance fact row is one library ID tap. Never count `fct_facility_day.visits` for this dashboard; that is total gate headcount, including people without a student ID tap.
4. **Supporting number:** show average visits per open date. Use `Sum(visits) / Distinct count(full_date)` with the same term filter.
5. **Supporting number:** summarize by `week_start`, sum `visits`, sort descending, and limit to one row for the “Busiest week” card.
6. **Line chart:** ask “How do library visits change week to week?” Use `week_start` on the X-axis and **Sum of visits** on the Y-axis. Optionally break out by `is_exam_week`.
7. **Sorted horizontal bar chart:** ask “Which library spaces receive the most visits?” Use `facility_name` and **Sum of visits**, sorted descending, with values displayed. The space totals should add up to the headline total.
8. **Footer text card:** “Source: `mart.v_library_dashboard` · Filter: selected `term_code` · Metric: sum of valid library ID-tap rows (one row per visit).”
9. Put the title and three number cards at the top, then the weekly line and facility bars. Keep one color for visits and start chart axes at zero. Save/export your dashboard under `dashboard/` if your Metabase edition supports it, and take a screenshot for the PDF (item 5.4).

From the project directory, stop Metabase with `docker compose stop metabase` and start it with
`docker compose start metabase`.

## Design reference

`docs/dashboard_example.png` shows a finished dashboard for a different, made-up office (a campus shuttle). Yours can
be simpler. What to copy from it:

1. **The title is the question** the dashboard answers, with the mart, the term and the load date under it.
2. **The governed metric is the headline number.** One definition, read from one view.
3. **One chart per business question,** and the chart title says the question. A line for change over time.
4. **Sorted bars with the values written on them.** The parts add up to the headline number.
5. **A footer** names the source view, the filter and the metric definition.

Keep to one color for one measure, start every axis at zero, and never put two different scales on one chart.
