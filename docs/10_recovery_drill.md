# Timed database recovery drill

Run PowerShell commands from the project root using the same PowerShell session, so `$BackupFile` remains set. These commands assume PostgreSQL 18 is installed at `C:\Program Files\PostgreSQL\18\bin` and the database role is `postgres`. Backup files go under `$env:TEMP`, outside the repository.

> **Destructive drill:** `DROP TABLE mart.fct_facility_day CASCADE` also drops dependent objects, including `mart.v_facility_usage`. Do not run it until the view and RLS controls exist in `tedw`, the fresh backup has completed, and the pre-drop evidence is recorded. Do not allow database writes between the backup and full restore.

## 1. Confirm prerequisites and take backups

Apply the approved `mart.v_facility_usage` definition, then run `sql/07_rls_governance.sql` so the supervisor role and RLS policies are configured before taking the recovery backup. That script defines `sup_room` as the supervisor role; if your setup differs, use the configured role consistently in the checks below.

Configure a local PostgreSQL password file for the `postgres` connection before timing these commands. On Windows, PostgreSQL's default passfile is `%APPDATA%\postgresql\pgpass.conf`; restrict access to your Windows account and do not commit or share the file. The commands use `-w` to fail rather than prompt if the passfile does not match. `pg_dumpall` connects to `tedw` so it uses the same passfile entry. Never put the password in this guide, the command line, or a committed file.

Run in PowerShell:

```powershell
$Stamp = Get-Date -Format "yyyyMMdd_HHmmss"
$BackupFile = Join-Path $env:TEMP "tedw_recovery_$Stamp.dump"
$GlobalsFile = Join-Path $env:TEMP "tedw_globals_$Stamp.sql"

$DatabaseBackupTime = Measure-Command {
    & "C:\Program Files\PostgreSQL\18\bin\pg_dump.exe" -w -Fc -U postgres -d tedw -f $BackupFile
}
if ($LASTEXITCODE -ne 0) { throw "pg_dump failed with exit code $LASTEXITCODE" }
$DatabaseBackupTime

$GlobalsBackupTime = Measure-Command {
    & "C:\Program Files\PostgreSQL\18\bin\pg_dumpall.exe" -w --globals-only --database=tedw -U postgres -f $GlobalsFile
}
if ($LASTEXITCODE -ne 0) { throw "pg_dumpall failed with exit code $LASTEXITCODE" }
$GlobalsBackupTime

Get-Item $BackupFile, $GlobalsFile | Select-Object Name, Length
```

Record both elapsed times and file sizes. The globals dump contains cluster-level objects such as roles; retain it securely.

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

The `mgr_grant` check must use the actual configured role. Separately run `sql/07_rls_governance.sql`'s supervisor proof test and record its result before the drop.

## 3. Intentionally drop the fact table

Only after the fresh backup, view check, catalog check, and RLS test are recorded, execute in `psql`:

```sql
DROP TABLE mart.fct_facility_day CASCADE;
```

This intentionally removes dependent objects such as `mart.v_facility_usage`. Save the command result.

## 4. Time a single-table restore and check its partial state

In the PowerShell session where `$BackupFile` is set:

```powershell
$SingleRestoreTime = Measure-Command {
    & "C:\Program Files\PostgreSQL\18\bin\pg_restore.exe" -w -U postgres -d tedw -n mart -t fct_facility_day $BackupFile
}
if ($LASTEXITCODE -ne 0) { throw "Single-table restore failed with exit code $LASTEXITCODE" }
$SingleRestoreTime
```

Record the elapsed time. Reconnect to `tedw` if needed, run the same eight-column catalog check, and save the output. This is the intentionally incomplete, table-only recovery checkpoint. Record whether RLS is off, policies/indexes/primary key/FKs are absent, and dependent views are absent; use actual catalog output rather than assumed values.

## 5. Time the full repair/restore

After saving the single-table checkpoint, run a full restore from the same fresh archive:

```powershell
$FullRestoreTime = Measure-Command {
    & "C:\Program Files\PostgreSQL\18\bin\pg_restore.exe" --clean --if-exists --exit-on-error -w -U postgres -d tedw $BackupFile
}
if ($LASTEXITCODE -ne 0) { throw "Full restore failed with exit code $LASTEXITCODE" }
$FullRestoreTime
```

Record the elapsed time. `--clean --if-exists` replaces archived objects in the existing `tedw` database. For this drill the PostgreSQL roles remain in place, so the globals backup is not replayed. On a rebuilt cluster, restore globals only through the team's approved process before restoring the database; do not blindly replay them over existing roles.

## 6. Verify full recovery and RLS

Reconnect to `tedw`, set `manager_role` to the same configured role, and run the eight-column check again. Confirm the fact row count and `metric_total` match the pre-drop values, RLS is enabled, expected policies/indexes/FKs and dependent view are present, and the manager grant matches the pre-drop state. Then rerun the supervisor proof test from `sql/07_rls_governance.sql` and record its result. The test should demonstrate that `sup_room` still sees only its permitted facility type. The final permission-denied message from the supervisor write test is expected; the script disables `ON_ERROR_STOP` for that statement and continues to `RESET ROLE`.

## Recorded evidence

| Drill step | Recorded evidence |
|---|---|
| Fresh database backup | `$env:TEMP\tedw_recovery_20261208_140609.dump`; `pg_dump -w -Fc -U postgres -d tedw`; 0.365 s; 510,835 bytes (0.49 MiB). Archive listing verified as custom format with 136 TOC entries. |
| Globals backup | `$env:TEMP\tedw_globals_20261208_140609.sql`; `pg_dumpall -w --globals-only --database=tedw -U postgres`; 0.193 s; 1,059 bytes (1.03 KiB). Roles remained in place, so this file was not replayed. |
| Before drop | Eight-column catalog snapshot below; `mart.v_facility_usage` existed. Supervisor saw 444 ROOM rows / 816 visits in both fact and view, 0 LAB rows, and could not select student PII. |
| Intentional break | `DROP TABLE mart.fct_facility_day CASCADE;` returned `NOTICE: drop cascades to view mart.v_facility_usage` and `DROP TABLE`. |
| Single-table restore | `pg_restore -w -U postgres -d tedw -n mart -t fct_facility_day`; 0.139 s. |
| After single-table restore | Eight-column snapshot below: the 1,776 rows / 12,362 visits returned, but RLS, policy, index, FKs, and dependent view were absent. |
| Full restore | `pg_restore --clean --if-exists --exit-on-error -w -U postgres -d tedw`; 0.634 s. |
| After full restore | Eight-column snapshot matched the pre-drop state. The metric view returned; `fct_library_attendance` had 7,056 rows; supervisor again saw 444 ROOM rows / 816 visits in both fact and view, 0 LAB rows, and no student-PII access. |

### Eight-column catalog snapshots

The `metric_view` column records the separate `to_regclass('mart.v_facility_usage')` check.

| Snapshot | metric_view | fct_rows | metric_total | rls_on | policies | indexes | foreign_keys | views_on_it | mgr_grant |
|---|---|---:|---:|---|---:|---:|---:|---:|---|
| Before drop | `mart.v_facility_usage` | 1,776 | 12,362 | true | 1 | 1 | 3 | 1 | true |
| After single-table restore | `NULL` | 1,776 | 12,362 | false | 0 | 0 | 0 | 0 | true |
| After full restore | `mart.v_facility_usage` | 1,776 | 12,362 | true | 1 | 1 | 3 | 1 | true |

### What this proves

The full restore returned the facility fact totals (1,776 rows and 12,362 visits), library-attendance row count (7,056), dependent metric view, indexes, foreign keys, grants, and RLS policy to the recorded pre-drop state. The supervisor again saw only ROOM data (444 rows / 816 visits) in both the fact and metric view, while LAB rows remained hidden and student PII remained inaccessible.

## Backup-file handling

The commands place backups under `$env:TEMP`, outside the repository. The repository ignores `*.dump` files but not SQL backup files. If you save `tedw_globals.sql` inside the repository, ignore that specific backup filename or move it outside the repository before committing. Do not add a blanket `*.sql` ignore rule because the repository's SQL scripts are source files.
