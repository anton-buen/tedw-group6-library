# Data Lineage — Group 6 (Library and Facilities Use)

End-to-end data flow from raw extract files (`source/`) through staging, cleaning, dimensional modeling, data-quality checks, and governed reporting in `tedw`.

```mermaid
flowchart LR
    F["source/01_library_source.sql<br/>source/02_library_changes.sql"] --> SRC["src<br/>facilities | facility_daily | library_visits"]
    SRC --> STG["stg<br/>stg_facilities | stg_facility_daily | stg_library_visits"]
    WM[("audit.etl_watermark<br/>(CDC Cutoff)")] -.-> INT
    STG --> INT["int<br/>Cleaned & Deduplicated"]
    STG -- "Unfixable rows" --> REJ["rej<br/>rej_facility_daily (12)<br/>rej_library_visits (20)"]
    SHD["shared<br/>dim_date | dim_term | dim_student<br/>dim_program | dim_college"] --> MART
    INT --> MART["mart<br/>dim_facility (SCD1/2) | dim_visit_context<br/>fct_facility_day | fct_library_attendance"]
    MART --> VW["mart.v_facility_usage<br/>(security_invoker = true)"]
    VW --> BI["Analytical Queries (Q1–Q5)<br/>& RLS Supervisor Views"]
    MART --> DASH["mart.v_library_dashboard<br/>Daily library ID-tap counts<br/>(security_invoker = true)"]
    SHD --> DASH
    DQ -. "latest library_visits load date" .-> DASH
    DASH --> DBI["Metabase Dashboard<br/>term-filtered weekly trend & library-space totals"]
    SRC & REJ & MART -.-> DQ["audit (sql/03_dq_tests_and_audit.sql)<br/>load_log | test_result (5 DQ) | alert"]
```

### Key Control Checkpoints

- **Incremental Watermark (`audit.etl_watermark`):** Initialized during the initial load (`sql/01_stage_and_clean.sql` and `sql/02_load_mart.sql`) and checked/advanced during incremental runs (`sql/04_incremental_cdc.sql`) so only new or updated rows since `last_value` are merged into `mart`.
- **Data-Quality & Audit Totals (`sql/03_dq_tests_and_audit.sql`):** Executed immediately after loading `mart` to reconcile `src` = `loaded + rejected + duplicates`, run all 5 DQ test dimensions into `audit.test_result`, and raise freshness alerts in `audit.alert`.
