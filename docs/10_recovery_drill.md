# Timed database recovery drill

Run PowerShell commands from the project root using the same PowerShell session, so `$BackupFile` remains set. These commands assume PostgreSQL 18 is installed at `C:\Program Files\PostgreSQL\18\bin` and the database role is `postgres`. Backup files go under `$env:TEMP`, outside the repository.

> **Destructive drill:** `DROP TABLE mart.fct_facility_day CASCADE` also drops dependent objects, including `mart.v_facility_usage`. Do not run it until the view and RLS controls exist in `tedw`, the fresh backup has completed, and the pre-drop evidence is recorded. Do not allow database writes between the backup and full restore.

## 1. Confirm prerequisites and take fresh backups

The database backup previously recorded for this drill was taken while `mart.v_facility_usage` was absent. It is not a valid recovery point for proving that the view can be restored. Apply the approved view definition, then run `sql/07_rls_governance.sql` so the supervisor role and RLS policies are configured before taking a fresh database backup. That script defines `sup_room` as the supervisor role; if your setup differs, use the configured role consistently in the checks below.

In PowerShell:

```powershell
$BackupFile = Join-Path $env:TEMP "tedw_backup.dump"
$GlobalsFile = Join-Path $env:TEMP "tedw_globals.sql"

Measure-Command {
    & "C:\Program Files\PostgreSQL\18\bin\pg_dump.exe" -Fc -U postgres -W -d tedw -f $BackupFile
}

Measure-Command {
    & "C:\Program Files\PostgreSQL\18\bin\pg_dumpall.exe" --globals-only -U postgres -W -f $GlobalsFile
}

Get-Item $BackupFile, $GlobalsFile | Select-Object Name, Length
```

Enter the `postgres` password at each prompt. Record both elapsed times and file sizes. The globals dump contains cluster-level objects such as roles; retain it securely.

## 2. Run the eight-column catalog check before the drop

Connect to `tedw` in `psql` and confirm the metric view exists:

```sql
SELECT to_regclass('mart.v_facility_usage') AS metric_view;
```

If it returns `NULL`, stop. Apply the approved view definition, verify it, and take a new database backup before continuing. Also confirm the configured supervisor/manager role exists and that the pre-drill RLS test passes.

In the same `psql` session, set the supervisor role used by `sql/07_rls_governance.sql`:

```sql
\set manager_role 'sup_room'
```

Run the following check and save its output **before the drop, after the single-table restore, and after the full restore**. It reports `SUM(visits)` as `metric_total`; `indexes` includes the primary-key index; `foreign_keys` counts FK constraints to or from the fact table; and `views_on_it` counts directly dependent views/materialized views.

```sql
WITH target AS (
    SELECT to_regclass('mart.fct_facility_day') AS oid
)
SELECT
    (SELECT COUNT(*) FROM mart.fct_facility_day) AS fct_rows,
    (SELECT COALESCE(SUM(visits), 0) FROM mart.fct_facility_day) AS metric_total,
    COALESCE((
        SELECT c.relrowsecurity
        FROM pg_class AS c
        WHERE c.oid = target.oid
    ), false) AS rls_on,
    (
        SELECT COUNT(*)
        FROM pg_policy AS p
        WHERE p.polrelid = target.oid
    ) AS policies,
    (
        SELECT COUNT(*)
        FROM pg_index AS i
        WHERE i.indrelid = target.oid
    ) AS indexes,
    (
        SELECT COUNT(*)
        FROM pg_constraint AS con
        WHERE con.contype = 'f'
          AND (con.conrelid = target.oid OR con.confrelid = target.oid)
    ) AS foreign_keys,
    (
        SELECT COUNT(DISTINCT v.oid)
        FROM pg_class AS v
        JOIN pg_rewrite AS rw ON rw.ev_class = v.oid
        JOIN pg_depend AS dep
          ON dep.classid = 'pg_rewrite'::regclass
         AND dep.objid = rw.oid
         AND dep.refclassid = 'pg_class'::regclass
         AND dep.refobjid = target.oid
        WHERE v.relkind IN ('v', 'm')
    ) AS views_on_it,
    CASE
        WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'manager_role')
        THEN has_table_privilege(
            :'manager_role',
            target.oid,
            'SELECT'
        )
        ELSE false
    END AS mgr_grant
FROM target;
```

If your instructor provided a specific Module 8, Ch. 10.4 catalog query, use that exact query instead and preserve its eight output columns. The `mgr_grant` check must use the actual configured role. Separately run `sql/07_rls_governance.sql`'s supervisor proof test and record its result before the drop.

## 3. Intentionally drop the fact table

Only after the fresh backup, view check, catalog check, and RLS test are recorded, execute in `psql`:

```sql
DROP TABLE mart.fct_facility_day CASCADE;
```

This intentionally removes dependent objects such as `mart.v_facility_usage`. Save the command result.

## 4. Time a single-table restore and check its partial state

In the PowerShell session where `$BackupFile` is set:

```powershell
Measure-Command {
    & "C:\Program Files\PostgreSQL\18\bin\pg_restore.exe" -U postgres -W -d tedw -n mart -t fct_facility_day $BackupFile
}
```

Record the elapsed time. Reconnect to `tedw` if needed, run the same eight-column catalog check, and save the output. This is the intentionally incomplete, table-only recovery checkpoint. Record whether RLS is off, policies/indexes/primary key/FKs are absent, and dependent views are absent; use actual catalog output rather than assumed values.

## 5. Time the full repair/restore

After saving the single-table checkpoint, run a full restore from the same fresh archive:

```powershell
Measure-Command {
    & "C:\Program Files\PostgreSQL\18\bin\pg_restore.exe" --clean --if-exists --exit-on-error -U postgres -W -d tedw $BackupFile
}
```

Record the elapsed time. `--clean --if-exists` replaces archived objects in the existing `tedw` database. For this drill the PostgreSQL roles remain in place, so the globals backup is not replayed. On a rebuilt cluster, restore globals only through the team's approved process before restoring the database; do not blindly replay them over existing roles.

## 6. Verify full recovery and RLS

Reconnect to `tedw`, set `manager_role` to the same configured role, and run the eight-column check again. Confirm the fact row count and `metric_total` match the pre-drop values, RLS is enabled, expected policies/indexes/FKs and dependent view are present, and the manager grant matches the pre-drop state. Then rerun the supervisor proof test from `sql/07_rls_governance.sql` and record its result. The test should demonstrate that `sup_room` still sees only its permitted facility type.

## Recorded evidence

| Drill step | Recorded evidence |
|---|---|
| Initial backups (taken before the metric view existed) | Database: 3.841 s, 485,741 bytes; globals: 2.253 s, 671 bytes. Not the final recovery point; retake after the view and RLS setup are present. |
| Fresh database and globals backups | Commands, actual elapsed times, and file sizes |
| Before drop | Eight-column catalog check, metric-view existence, and supervisor-role RLS test |
| Intentional break | `DROP TABLE mart.fct_facility_day CASCADE;` output; note that dependent views were dropped |
| Single-table restore | `pg_restore -n mart -t fct_facility_day` command and elapsed time |
| After single-table restore | Eight-column catalog output showing the actual partial-recovery state |
| Full restore | Full `pg_restore --clean --if-exists` command and elapsed time |
| After full restore | Eight-column catalog check, matching fact totals, dependent view, and passing supervisor-role RLS test |

Use actual command output and timings as evidence; do not fill in expected values in advance.

## Backup-file handling

The commands place backups under `$env:TEMP`, outside the repository. The repository ignores `*.dump` files but not SQL backup files. If you save `tedw_globals.sql` inside the repository, ignore that specific backup filename or move it outside the repository before committing. Do not add a blanket `*.sql` ignore rule because the repository's SQL scripts are source files.
