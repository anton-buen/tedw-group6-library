# Data Lineage — Group 6 (Library and Facilities Use)

End-to-end data flow from raw extract files (`source/`) through staging, cleaning, dimensional modeling, data-quality checks, and governed reporting in `tedw`.

```mermaid
flowchart LR
    subgraph Extract["1. Source Extract Files"]
        F1["source/01_library_source.sql<br/>(Initial Load: up to 2026-05-10)"]
        F2["source/02_library_changes.sql<br/>(CDC Change File: May 11–16 + late fixes)"]
    end

    subgraph Source["2. Read-Only Source (src)"]
        S1["src.facilities"]
        S2["src.facility_daily"]
        S3["src.library_visits"]
    end

    subgraph Staging["3. Raw Staging (stg)"]
        ST1["stg.stg_facilities"]
        ST2["stg.stg_facility_daily"]
        ST3["stg.stg_library_visits"]
    end

    subgraph Transform["4. Cleaning, Rejects & Watermark"]
        INT["int.int_facilities<br/>int.int_facility_daily<br/>int.int_library_visits"]
        REJ["rej.rej_facility_daily<br/>rej.rej_library_visits<br/>(Quarantined with reject_reason)"]
        WM[("audit.etl_watermark<br/>(Tracks last_value per source)")]
    end

    subgraph Warehouse["5. Star Schema (mart & shared)"]
        DIM["mart.dim_facility (SCD Type 1 & 2)<br/>mart.dim_visit_context (Junk Dim)"]
        SHD["shared.dim_date, dim_term,<br/>dim_student, dim_program, dim_college"]
        FCT["mart.fct_facility_day<br/>mart.fct_library_attendance"]
    end

    subgraph Governance["6. Data Quality & Audit (sql/03)"]
        DQ["audit.load_log (Reconciliation)<br/>audit.test_result (5 DQ Dimensions)<br/>audit.alert (Freshness Alerts)"]
    end

    subgraph Consumption["7. Governed Semantic Layer & BI"]
        VW["mart.v_facility_usage<br/>(security_invoker = true)"]
        BI["Analytical Queries (Q1–Q5)<br/>& RLS-Filtered Supervisor Views"]
    end

    F1 --> Source
    F2 --> Source
    S1 --> ST1
    S2 --> ST2
    S3 --> ST3

    ST1 --> INT
    ST2 --> INT
    ST3 --> INT
    ST2 -- "Unfixable rows" --> REJ
    ST3 -- "Unknown student / invalid" --> REJ
    WM -. "Incremental filter & update" .-> INT

    INT --> DIM
    INT --> FCT
    DIM --> FCT
    SHD --> FCT

    Source -. "Audit totals" .-> DQ
    INT -. "DQ checks" .-> DQ
    REJ -. "Audit totals" .-> DQ
    FCT -. "Completeness, Validity,<br/>Uniqueness, Consistency, Freshness" .-> DQ

    FCT --> VW
    DIM --> VW
    SHD --> VW
    VW --> BI
```

### Key Control Checkpoints

- **Incremental Watermark (`audit.etl_watermark`):** Checked and updated during the `stg` → `int` transformation (`sql/02_etl_load.sql` / `sql/04_incremental_cdc.sql`) so only new or updated rows since `last_value` are merged into `mart`.
- **Data-Quality & Audit Gates (`sql/03_dq_tests_and_audit.sql`):** Executed immediately after loading `mart` to reconcile `src` = `loaded + rejected + duplicates`, run all 5 DQ test dimensions into `audit.test_result`, and raise freshness alerts in `audit.alert`.
