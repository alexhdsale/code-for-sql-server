# OPS.mon runbooks

Generated from `build/runbooks.py` (also in the database: `SELECT * FROM OPS.mon.Runbook;`). For any open issue: `EXEC OPS.mon.usp_Diagnose @IssueKey = N'<issue key>';` (MON Editor: Issues tab > Diagnose, or the Runbooks tab). Fix scripts are templates: replace `<...>` and run them yourself.

## FULL - FULL backup overdue

**First step:** Check the backup job / RDS backup task and run a FULL backup.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - last backups, RDS task status, free space.
2. Is the backup job (Ola DatabaseBackup / RDS native backup) enabled and did it fail? Check its history.
3. RDS: EXEC msdb.dbo.rds_task_status @db_name = N'<db>'; - S3 bucket, IAM role, KMS key errors.
4. Take a FULL backup now; the issue resolves at the next 5-minute cycle.
5. If the database does not need backups (scratch / restore copy): Databases tab, Full backup = OFF, or Monitored = OFF.

**How to resolve it well**

```text
USUAL CAUSES
- The backup job is disabled, failed, or its schedule was changed; on RDS the native backup task failed (S3 permission, KMS key, bucket policy, full disk on the S3 side is not possible - look at the task message).
- A new database was created and nobody added it to the backup job (Ola @Databases = 'USER_DATABASES' picks it up, a hard-coded list does not).
- The backup runs but takes longer than the window (database grew) and the next one is skipped.
BEST FIX
1. Run the diagnosis: it shows the last FULL, the RDS task status and its error text.
2. Fix the cause shown (IAM role / option group SQLSERVER_BACKUP_RESTORE, S3 ARN, KMS key) and start a FULL now.
3. Large database: use more files (RDS @number_of_files, Ola @NumberOfFiles) and COMPRESSION so it fits the window.
PREVENT IT
- Back up USER_DATABASES, never a fixed list. Alert on job failure (AGENT_FAIL is on by default).
- RDS: keep automated backups (retention > 0) as the safety net next to native backups.
DON'T
- Don't switch the check off to silence it; set Full backup = OFF only for databases that truly need no backup.
```

```sql
-- RDS native FULL backup to S3 (replace bucket / database):
EXEC msdb.dbo.rds_backup_database @source_db_name = N'<db>', @s3_arn_to_backup_to = N'arn:aws:s3:::<bucket>/<db>_FULL.bak', @type = N'FULL';
-- On-prem / EC2: BACKUP DATABASE [<db>] TO DISK = N'<path>\<db>_FULL.bak' WITH COMPRESSION, CHECKSUM, STATS = 10;
```

## DIFF - DIFF backup overdue

**First step:** Run the differential backup, or switch the DIFF check off if you use FULL + LOG only.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>';
2. If your strategy is FULL + LOG only (RDS automated backups), set diff_backup_enabled = 0 (Overview tab) - DIFF is then never checked.
3. Otherwise check the DIFF job and run it.

**How to resolve it well**

```text
USUAL CAUSES
- The strategy is FULL + LOG (RDS automated backups) and DIFF was never planned - then the check should be off.
- The DIFF job failed or was disabled; a FULL taken WITH COPY_ONLY does not reset the differential base.
BEST FIX
- No DIFF in your strategy: diff_backup_enabled = 0. Otherwise run the DIFF job and fix its failure.
PREVENT IT
- Big databases with few changes: FULL weekly + DIFF daily + LOG every 5-15 minutes keeps restores short.
```

```sql
EXEC msdb.dbo.rds_backup_database @source_db_name = N'<db>', @s3_arn_to_backup_to = N'arn:aws:s3:::<bucket>/<db>_DIFF.bak', @type = N'DIFFERENTIAL';
```

## LOG - LOG backup overdue / chain broken

**First step:** Run a LOG backup; if the chain is broken take a FULL backup first.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - log backups of the last 24 h, recovery model, log_reuse_wait.
2. Log backup job running? On RDS, automated backups do the log backups every 5 minutes - check the instance's backup retention > 0.
3. Recovery model switched to SIMPLE and back? The chain is broken: take a FULL backup.
4. Log keeps growing until log backups run (see LOGUSED).

**How to resolve it well**

```text
USUAL CAUSES
- The log backup job stopped, is blocked behind a long FULL backup of the same database, or failed (path, S3, permissions).
- RDS: the log backup is done by automated backups every 5 minutes - "overdue" usually means backup retention = 0 or the instance was busy restoring / modifying.
- Many databases overdue at the same minute = one shared job did not run (look at the job, not the databases).
- Chain broken: recovery model was switched to SIMPLE and back, or someone took a log backup to an unknown place.
BEST FIX
1. Diagnose shows the last log backups and how they were found (MSDB / DMV_LOG_STATS).
2. Run the log backup job now; if it is blocked by a FULL, let the FULL finish (log backups can run during a FULL since 2005, but not two log backups at once).
3. Chain broken: take a FULL now, then log backups continue.
PREVENT IT
- Separate jobs for FULL and LOG; LOG every 5-15 minutes; alert on job failure.
- Never back up the log to NUL / an ad-hoc folder in production.
DON'T
- Don't switch to SIMPLE recovery to "fix" log growth on a database that needs point-in-time restore.
```

```sql
-- On-prem / EC2:
BACKUP LOG [<db>] TO DISK = N'<path>\<db>_LOG.trn' WITH COMPRESSION, CHECKSUM;
```

## RETENTION - Backup history short / chain broken after the last FULL

**First step:** GAPS: take a FULL backup now. SHORT / POLICY: fix the cleanup or lifecycle rule.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; and the Backup retention tab (Live).
2. GAPS (LOG chain broken after the newest FULL): point-in-time restore does not work until a new FULL - take it now.
3. SHORT: history is shorter than the target (new database? cleanup job too aggressive?).
4. POLICY: the declared storage lifecycle (S3 rule / Ola @CleanupTime) deletes files before the target - align them.
5. A deliberate shorter target: Databases tab, Retention target (d).

**How to resolve it well**

```text
USUAL CAUSES
- GAPS: the LOG chain is broken after the newest FULL (SIMPLE <-> FULL switch, missing log file, out-of-band log backup).
- SHORT: new database, or the cleanup (Ola @CleanupTime, S3 lifecycle rule) deletes files sooner than the target.
- POLICY: the declared retention of the storage is shorter than the database target.
BEST FIX
- GAPS: take a FULL now - point-in-time restore is impossible across the gap until then.
- SHORT / POLICY: align the cleanup / S3 lifecycle with the target, or lower the target on purpose (Databases tab).
PREVENT IT
- One owner for retention: the S3 lifecycle rule and @CleanupTime should be written down next to the target.
```

## CHECKDB - CHECKDB overdue

**First step:** Run DBCC CHECKDB (or the Ola integrity job) and check it found no corruption.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - last known good CHECKDB, Ola runs.
2. Run the integrity job, or DBCC CHECKDB in a quiet window (it is I/O heavy).
3. Corruption found: do not repair first - restore from backup is the safe path; open a ticket / AWS support case.

**How to resolve it well**

```text
USUAL CAUSES
- The integrity job is disabled, fails on one database (offline / restoring) and stops, or was moved off the schedule after it ran too long.
BEST FIX
- Run the Ola IntegrityCheck job (or DBCC CHECKDB WITH PHYSICAL_ONLY on very large databases during the week, full CHECKDB on the weekend).
- Corruption found: STOP. Do not run REPAIR_ALLOW_DATA_LOSS. Find the newest clean backup, restore it side by side, and compare; open an AWS / Microsoft case.
PREVENT IT
- Weekly CHECKDB per database; on RDS restore a snapshot to a test instance and check it there to keep the I/O off production.
```

```sql
DBCC CHECKDB (N'<db>') WITH NO_INFOMSGS, ALL_ERRORMSGS;
```

## LOGUSED - Transaction log almost full

**First step:** Find the log_reuse_wait reason: LOG_BACKUP = run a log backup, ACTIVE_TRANSACTION = find the open transaction.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - log size / used %, log_reuse_wait_desc, oldest transaction, VLFs.
2. LOG_BACKUP: run a log backup (RDS: check automated backups).
3. ACTIVE_TRANSACTION: the diagnosis lists the oldest open transaction - contact the owner; KILL rolls it back (can take long).
4. REPLICATION / AVAILABILITY_REPLICA: the reader is behind - check CDC / replication / secondary.
5. Not enough space: grow the log file (RDS: storage autoscaling); never shrink while the cause is active.

**How to resolve it well**

```text
USUAL CAUSES (log_reuse_wait_desc tells which)
- LOG_BACKUP: log backups are not running - see LOG.
- ACTIVE_TRANSACTION: one open transaction (often an application session left open, or a huge DELETE / UPDATE / index rebuild).
- REPLICATION / AVAILABILITY_REPLICA: CDC, replication or a secondary is behind.
BEST FIX
1. Diagnose lists the oldest transaction with login, host, program and its SQL.
2. ACTIVE_TRANSACTION: ask the owner to commit; KILL only after agreement - the rollback can take as long as the work done.
3. Big batch jobs: change them to commit in chunks (e.g. DELETE TOP (5000) ... in a loop).
4. If the disk is about to fill: add log space first (grow the file / RDS storage), then fix the cause.
PREVENT IT
- Fixed log growth (1-8 GB), log backups every 5-15 minutes, chunked batch jobs, alert on OPENTRAN.
DON'T
- Don't shrink the log while the cause is active, and don't switch to SIMPLE on production.
```

```sql
-- add log space (adjust size):
ALTER DATABASE [<db>] MODIFY FILE (NAME = N'<log_logical_name>', SIZE = 20GB);
```

## VLF - Too many virtual log files

**First step:** In a quiet window: log backup, shrink the log, grow it back in big fixed steps.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - VLF count and log growth settings.
2. Quiet window: BACKUP LOG (FULL recovery), then DBCC SHRINKFILE on the log, then grow it in 8 GB steps to the needed size.
3. Set a fixed autogrowth (e.g. 1-8 GB), never percent.

**How to resolve it well**

```text
USUAL CAUSES
- Log grew in many small steps (percent growth or 1 MB / 64 MB growth) - thousands of VLFs slow down recovery, restore and log backups.
BEST FIX
- Quiet window: log backup, DBCC SHRINKFILE (log) to a small size, then grow it back in 8 GB steps to the size it needs, and set FILEGROWTH to a fixed 1-8 GB.
PREVENT IT
- Size the log once for the biggest batch (index maintenance) instead of letting it autogrow.
```

```sql
USE [<db>];
DBCC SHRINKFILE (N'<log_logical_name>', 1024);
ALTER DATABASE [<db>] MODIFY FILE (NAME = N'<log_logical_name>', SIZE = 8GB, FILEGROWTH = 1GB);
```

## FILEMAX - File close to MAXSIZE

**First step:** Raise MAXSIZE (or UNLIMITED) before inserts fail.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - file sizes, max sizes, growth.
2. Raise MAXSIZE or set UNLIMITED; check free volume space / RDS allocated storage.

**How to resolve it well**

```text
USUAL CAUSES
- A data or log file has a MAXSIZE set and is close to it; growth will fail with error 1105 / 9002.
BEST FIX
- Raise MAXSIZE (or UNLIMITED) if the disk / RDS storage allows it, or add a file to the filegroup.
- Find what grows: large tables, a runaway log (see LOGUSED).
PREVENT IT
- Use MAXSIZE only on purpose and track growth per month (Backup retention / database size history).
```

```sql
ALTER DATABASE [<db>] MODIFY FILE (NAME = N'<logical_name>', MAXSIZE = UNLIMITED);
```

## DRIFT - Database configuration changed

**First step:** Intended: accept the new baseline (Config drift tab). Not intended: revert it.

1. Config drift tab (or EXEC OPS.mon.usp_ShowConfigDrift @OnlyDrift = 1;) shows baseline vs now and who altered the database.
2. Intended change: EXEC OPS.mon.usp_AcceptConfigBaseline @DatabaseName = N'<db>';
3. Not intended: revert with ALTER DATABASE and ask the person in 'last ALTER by'.

**How to resolve it well**

```text
USUAL CAUSES
- Someone changed a database option (recovery model, auto close / shrink, compatibility level, RCSI, Query Store) - by hand, a deployment, or a restore.
BEST FIX
1. DDL changes tab / Config drift tab: who, when, from which host.
2. Intended: accept it (Config drift tab) so it becomes the new baseline. Not intended: change it back.
PREVENT IT
- Database options in source control and deploy scripts; limit ALTER DATABASE rights.
```

```sql
EXEC OPS.mon.usp_AcceptConfigBaseline @DatabaseName = N'<db>';
```

## CONFIG - Best-practice setting wrong

**First step:** Switch AUTO_CLOSE / AUTO_SHRINK off and use PAGE_VERIFY CHECKSUM.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>';
2. Apply the fix below in a normal change window (no downtime).

**How to resolve it well**

```text
USUAL CAUSES
- A server or database setting differs from best practice: AUTO_SHRINK / AUTO_CLOSE on, PAGE_VERIFY not CHECKSUM, MAXDOP / cost threshold left at defaults, old compatibility level.
BEST FIX
- The diagnosis shows the setting and the recommended value; change it in a maintenance window (compatibility level and MAXDOP change query plans - test first).
PREVENT IT
- Build new servers from a checked template (RDS parameter group).
```

```sql
ALTER DATABASE [<db>] SET AUTO_CLOSE OFF;
ALTER DATABASE [<db>] SET AUTO_SHRINK OFF;
ALTER DATABASE [<db>] SET PAGE_VERIFY CHECKSUM;
```

## QSTORE - Query Store went READ_ONLY

**First step:** Raise MAX_STORAGE_SIZE_MB or clean it, then set it back to READ_WRITE.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - size, limit, readonly_reason.
2. Raise the limit (or lower retention / purge), then switch back to READ_WRITE.

**How to resolve it well**

```text
USUAL CAUSES
- Query Store reached MAX_STORAGE_SIZE_MB and switched to READ_ONLY; plan forcing still works but no new data is captured.
BEST FIX
- Raise MAX_STORAGE_SIZE_MB (1-4 GB is normal), set SIZE_BASED_CLEANUP_MODE = AUTO and a shorter STALE_QUERY_THRESHOLD_DAYS, then set OPERATION_MODE = READ_WRITE.
PREVENT IT
- QUERY_CAPTURE_MODE = AUTO (not ALL) on busy OLTP databases.
```

```sql
ALTER DATABASE [<db>] SET QUERY_STORE (MAX_STORAGE_SIZE_MB = 2048);
ALTER DATABASE [<db>] SET QUERY_STORE (OPERATION_MODE = READ_WRITE);
```

## BLOCKING - Blocking

**First step:** Find the head blocker (session, login, host, statement), ask the owner, KILL only if needed.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - live chain, head blocker statement, open transaction age; or Reports > Blocking now.
2. A sleeping head blocker with an open transaction = an application that did not COMMIT: contact the owner.
3. If business is impacted and the owner agrees: KILL <head session> (rollback can take as long as the work done).
4. Recurring: index the blocked query, shorten transactions, consider READ_COMMITTED_SNAPSHOT.

**How to resolve it well**

```text
USUAL CAUSES
- The head blocker is in an open transaction doing nothing (status sleeping, open_tran > 0): an application that did not commit, or an SSMS window left open.
- A long write (big DELETE / UPDATE, index rebuild) holds locks that readers need. With RCSI readers are not blocked by writers - then the waits are writer vs writer or schema locks.
- Application locks (sp_getapplock) and schema locks (LCK_M_SCH_S / SCH_M) on temp tables or during DDL serialize work by design - the "blocking" is the application queueing itself.
BEST FIX
1. Diagnose shows the chain: head session, its login / host / program, open transaction age and SQL.
2. Sleeping head with an old transaction: contact the owner; KILL only after agreement (rollback takes time).
3. Running head: let it finish if it will soon; otherwise find why it is slow (missing index, scan) and fix the statement.
4. sp_getapplock / LCK_M_SCH_S in tempdb: a process holds an exclusive app lock (e.g. @LockOwner = 'Session', @LockTimeout = -1 waits forever). Ask the team to use @LockOwner = 'Transaction', a finite @LockTimeout, and to release the lock (sp_releaseapplock) in a CATCH block.
PREVENT IT
- Short transactions, chunked batch jobs, indexes for the WHERE of UPDATE / DELETE, RCSI for read-heavy databases, a lock timeout in the application.
- Raise blocking_alert_minutes for known batch windows instead of muting the check.
```

```sql
-- only after checking with the owner:
KILL <head_session_id>;
```

## LONGQ - Long-running request

**First step:** Check the plan and waits of the request; decide with the owner whether to stop it.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - the request, waits, CPU, reads, statement.
2. Plan regression? Query Store > Regressed queries; force the last good plan.
3. Stop it only with the owner's agreement.

**How to resolve it well**

```text
USUAL CAUSES
- A plan regression (new plan after statistics update / recompile), a missing index, parameter sniffing, or blocking.
BEST FIX
- Diagnose shows the statement, its wait and the plan handle. Compare with Query Store: if an older plan was faster, force it (sp_query_store_force_plan) and fix the root cause later.
- Waiting on locks: see BLOCKING. Waiting on memory: see MEMGRANTS.
PREVENT IT
- Query Store on, statistics maintenance, review of new deployments' top queries.
```

```sql
KILL <session_id>;
```

## OPENTRAN - Old open transaction

**First step:** Find the session holding the transaction (often an app that forgot COMMIT).

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - session, login, host, transaction age, log used.
2. It blocks log truncation and the tempdb version store. Contact the owner; KILL rolls it back.

**How to resolve it well**

```text
USUAL CAUSES
- A session started a transaction and never committed: application connection pooling bug, an SSMS window with BEGIN TRAN, an interactive tool.
- It blocks log reuse (LOGUSED) and version-store cleanup (TEMPDB with RCSI / snapshot).
BEST FIX
- Diagnose shows the session, host, program and last SQL. Ask the owner to commit / close; KILL after agreement.
PREVENT IT
- SET XACT_ABORT ON in procedures; no implicit transactions in tools; alert threshold vs_tran_warn_minutes.
```

```sql
KILL <session_id>;
```

## DEADLOCK - Deadlock

**First step:** Read the graph (objects, statements); fix access order or indexing.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - recent deadlocks with victim / survivor statements and the XML.
2. Open the deadlock_xml in SSMS (save as .xdl) to see the graph.
3. Typical fixes: same table order in both code paths, covering index, shorter transactions, RCSI.

**How to resolve it well**

```text
USUAL CAUSES
- Two code paths update the same tables in opposite order, or an UPDATE / DELETE scans because of a missing index and locks more rows than needed.
BEST FIX
- Diagnose shows the deadlock graph (victim, both statements, resources). Fix the order of access or add the index the scan needs; RCSI removes reader / writer deadlocks.
- The application must retry error 1205.
PREVENT IT
- Same table order in all procedures; short transactions; covering indexes for foreign-key lookups.
```

## DEADLOCK_STORM - Many deadlocks in one hour

**First step:** Find the repeating pair of statements and fix the pattern.

1. EXEC OPS.mon.usp_Diagnose @Check = 'DEADLOCK';
2. Group by objects / statements: one pattern usually explains most.

**How to resolve it well**

```text
USUAL CAUSES
- A new release or a batch job colliding with OLTP traffic; usually one pair of statements repeated many times.
BEST FIX
- Group the graphs by statement (diagnosis); fix the top pair first. Short term: move the batch job or lower its batch size.
```

## IOLAT - Storage I/O pressure

**First step:** Check RDS storage limits (IOPS / throughput / burst) and the workload at that time.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - latency per file now, pending I/O, top I/O queries.
2. CloudWatch: ReadLatency, WriteLatency, DiskQueueDepth, ReadIOPS / WriteIOPS vs provisioned, BurstBalance (gp2).
3. Short term: move heavy jobs; long term: gp3 with more IOPS / throughput, or tune the top I/O queries.

**How to resolve it well**

```text
USUAL CAUSES
- Storage at its IOPS / throughput limit (RDS gp2 burst credits exhausted, gp3 / io1 provisioned too low), big scans, backups or CHECKDB at the same time as load.
BEST FIX
- Diagnose shows latency per file and the top I/O statements. Tune the top readers (indexes), move heavy jobs off peak, and check CloudWatch (ReadIOPS, WriteIOPS, BurstBalance, DiskQueueDepth).
- Persistently at the limit: gp3 with more IOPS / throughput or io2.
PREVENT IT
- Spread maintenance windows; watch BurstBalance; tempdb on its own fast storage where possible.
```

## DB_STATE - Database not ONLINE

**First step:** Check the error log for the reason before changing anything.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - state, user access, error log lines.
2. RECOVERING: wait (large transactions roll back). RECOVERY_PENDING / SUSPECT: storage or corruption - open a case.
3. SINGLE_USER by mistake: ALTER DATABASE [<db>] SET MULTI_USER;

**How to resolve it well**

```text
USUAL CAUSES
- RESTORING (a restore is running or stopped half way), RECOVERING after a restart (big log), SUSPECT / RECOVERY_PENDING (file missing, disk full, corruption), OFFLINE on purpose.
BEST FIX
- RECOVERING: wait, watch the error log for progress. RECOVERY_PENDING: check disk space and file paths. SUSPECT: restore from backup - EMERGENCY mode repair is the last resort.
- Intended OFFLINE: set Monitored = OFF for that database.
```

```sql
ALTER DATABASE [<db>] SET MULTI_USER;
```

## AGENT_FAIL - SQL Agent job failed

**First step:** Read the failed step's message in the job history and re-run after the fix.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - failed steps with full messages.
2. Fix the cause (data, permissions, timeout), then start the job again.
3. Re-mailed daily until the job succeeds, is disabled, or the issue is acknowledged (Issues tab).

**How to resolve it well**

```text
USUAL CAUSES
- The step's error is in the job history (permissions, missing object after a deployment, timeout, deadlock victim, linked server down).
- A test or retired job that nobody owns any more keeps failing for months.
BEST FIX
1. Diagnose shows the failed steps with the full message.
2. Fix and rerun; for transient errors add step retries (retry_attempts / retry_interval).
3. Old / test jobs (e.g. _test_job): disable or delete them - then the issue resolves. Or mute the issue with a reason.
PREVENT IT
- Every job has an owner and a notification; review failing jobs weekly.
```

```sql
EXEC msdb.dbo.sp_start_job @job_name = N'<job name>';
```

## JOB_SLA - Maintenance job late / disabled / missing

**First step:** Re-enable or re-create the maintenance job.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - job list with last run / outcome / enabled.
2. Enable the job or fix its schedule.

**How to resolve it well**

```text
USUAL CAUSES
- A maintenance job (backup, integrity, index) is disabled, has no schedule, or did not run within its SLA window.
BEST FIX
- Enable / reschedule the job, or adjust the SLA in the Server checks tab if the schedule changed on purpose.
```

```sql
EXEC msdb.dbo.sp_update_job @job_name = N'<job name>', @enabled = 1;
```

## JOB_LONG - Job running much longer than usual

**First step:** Check what the job session waits on (blocking, I/O).

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - running jobs, their sessions and waits.
2. Blocked? see BLOCKING. Plan change? Query Store.

**How to resolve it well**

```text
USUAL CAUSES
- The job waits on blocking, does much more work than usual (data volume, a missed run before), or got a worse plan.
- Jobs whose median is ~0-1 s (data collection / logging jobs such as sp_WhoIsActive to a table, IndexOperationalStats) run long when the server is busy or the target table is large and unindexed.
- Statistics / monitoring jobs that read metadata (OBJECT_NAME(), sys.objects, sys.indexes, sys.partitions) in a database
  wait behind DDL or schema locks taken by application code (CREATE INDEX / TRUNCATE / ALTER / SELECT INTO inside a long
  transaction). Since 5.13.3 the issue says "Job blocked: ..." and names the head blocker and both statements.
BEST FIX
1. Diagnose shows the job's session now (wait type, wait_resource, direct blocker, head of the chain, both statements) and
   the job's step commands.
2. Blocked by an application transaction: see BLOCKING - the job is the victim, the head blocker is the problem.
3. Busy on a big table: add an index / purge the history table it writes to.
4. Collection jobs that overlap with themselves: make the schedule less frequent or add a "skip if already running" check.
MAKE A COLLECTION JOB NON-BLOCKING (pattern used by OPS.mon)
- SET LOCK_TIMEOUT 3000 and SET DEADLOCK_PRIORITY LOW at the top; wrap each database in TRY / CATCH and on error 1222
  skip that database for this run (log it) instead of waiting.
- Collect IDs only from the DMV (database_id, object_id, index_id + counters) - no OBJECT_NAME() / sys.objects joins in the
  big query. Resolve names afterwards in a separate, short step per database (with the lock timeout), or from a name cache
  table refreshed when it can get the locks; unresolved rows keep the IDs and are filled in on the next run.
- Query one database at a time (sys.dm_db_index_operational_stats(DB_ID(N'db'), NULL, NULL, NULL)), not all at once,
  and store deltas between runs instead of the cumulative counters.
- READ UNCOMMITTED / NOLOCK does not help here: metadata functions and catalog views still take schema-stability locks.
PREVENT IT
- Purge history tables of logging jobs; keep monitoring collectors light (OPS.mon pauses its own expensive collectors automatically).
- job_blocked_minutes (default 5) raises the issue as soon as a job is blocked, without waiting for the duration baseline.
```

## RDS_TASKS - RDS native backup / restore task failed

**First step:** Read the task_info of rds_task_status.

1. EXEC msdb.dbo.rds_task_status; (or usp_Diagnose) - task_info has the error.
2. Usual causes: S3 bucket policy, IAM role of the option group, KMS key, file already exists.

**How to resolve it well**

```text
USUAL CAUSES
- Error text in rds_task_status: S3 access denied (IAM role, bucket policy, KMS key), wrong ARN, the database is in use (restore), or a write failure to S3 (error 18210 / 3041 "BackupVirtualDeviceFile ... Flush failure") - a network / S3 throttling problem or a backup larger than the configured file count can handle.
- Several databases failing in the same minute = one shared cause (role, bucket, network), not per-database problems.
BEST FIX
1. Diagnose shows the task id, its % complete and the full task_info message.
2. Access / KMS errors: check the option group (SQLSERVER_BACKUP_RESTORE) role and its policy on the bucket and key.
3. 18210 / 3041 write failure: rerun the backup with @number_of_files = 4-10 (smaller parts per file), check S3 request throttling, and avoid many large backups at the same minute.
4. Rerun the task; the issue resolves when a newer task for the database succeeds.
PREVENT IT
- Stagger native backups; multi-file backups for databases > 100 GB; one alert per failed task (the matching error log lines are the same event).
```

## ERRORLOG - Serious error log entry

**First step:** 823 / 824 / 825 = I/O or corruption: run CHECKDB now. 9002 = log full. 17883 = scheduler.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - recent high-signal error log lines.
2. 823/824/825: DBCC CHECKDB on the database, check storage, open an AWS case.
3. 9002: see LOGUSED.

**How to resolve it well**

```text
USUAL CAUSES
- Severity 16+ messages: backup failures (18210, 3041 - usually the same event as a failed backup task), I/O errors (823 / 824 / 825 - treat as urgent), memory or tempdb errors (701, 1105, 9002).
BEST FIX
- 18210 / 3041: see RDS_TASKS / LOG / FULL - fix the backup and the error log entries stop.
- 823 / 824 / 825: run CHECKDB on the database at once and check the storage.
- 9002 / 1105: see LOGUSED / FILEMAX / STORAGE.
PREVENT IT
- Known harmless messages: Issues tab > Mute ... with a reason, so real errors stand out.
```

## LOGIN_FAIL - Burst of failed logins

**First step:** See which login and client fail - usually an app with an old password after a rotation.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - failures per login / client / reason.
2. Old password after a secret rotation: update the application. Unknown client: security team.

**How to resolve it well**

```text
USUAL CAUSES
- An application with an old password after a secret rotation, a disabled / dropped login, a wrong default database, or someone guessing passwords.
BEST FIX
- Diagnose shows the login, client IP and state. State 8 = wrong password, 5 = unknown login, 38 / 40 = default database missing. Fix the application's secret or the login.
- Unknown source IPs with many logins: tighten the security group and tell security.
```

## CPU - High CPU

**First step:** Find the top CPU queries now and in Query Store.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - running requests by CPU, top CPU statements, last hour of samples.
2. Plan regression: force the last good plan in Query Store. Missing index: check the plan.
3. Sustained growth: larger instance class.

**How to resolve it well**

```text
USUAL CAUSES
- A few expensive statements (scans, plan regression), a parallel batch job, or too many compiles; on RDS also an undersized instance class.
BEST FIX
- Diagnose shows top CPU statements now and from Query Store. Tune the top one first (index / rewrite / force a good plan).
- Check MAXDOP and cost threshold for parallelism (50 is a good start).
PREVENT IT
- Review new releases' top queries; keep statistics current.
```

## MEMGRANTS - Queries waiting for memory

**First step:** Find the queries with huge memory grants.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - grants waiting / granted.
2. Big sorts / hashes from bad estimates: update statistics, add indexes, MAX_GRANT_PERCENT hint as a stop-gap.

**How to resolve it well**

```text
USUAL CAUSES
- Queries asking for big memory grants (large sorts / hashes, bad row estimates) wait on RESOURCE_SEMAPHORE.
BEST FIX
- Diagnose lists the waiting queries and their requested grant. Fix estimates (statistics, avoid table variables / functions on columns), add indexes that remove sorts; SQL 2019+ memory grant feedback helps over time.
- Short term: Resource Governor REQUEST_MAX_MEMORY_GRANT_PERCENT for the offending workload.
```

## TEMPDB - tempdb filling up

**First step:** Find the consumer: version store (long transaction), internal objects (sorts / hashes) or user objects (#tables).

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - space by type, top sessions, version store per database.
2. Version store: find the oldest open transaction (OPENTRAN).
3. Internal / user objects: the session in the list - contact the owner.

**How to resolve it well**

```text
USUAL CAUSES
- Version store (RCSI / snapshot) kept alive by one old transaction - the diagnosis shows it.
- One session with big temp tables / spills (sorts, hashes) - shown as top consumer.
- Monitoring that reads the whole version store (sys.dm_tran_top_version_generators, sys.dm_tran_version_store): on a large version store it reads millions of pages and spills into tempdb itself. OPS.mon 5.13.2 ranks generators only when the version store is <= tempdb_generators_max_vs_mb and pauses itself if it is slow.
BEST FIX
1. Version store: end the old transaction (OPENTRAN); the store is cleaned up within a minute.
2. Session: fix its statement (spill = bad estimate / missing index) or move it off peak.
3. Add tempdb space only after the cause is known.
PREVENT IT
- Equal-size tempdb files (1 per core up to 8), fixed growth, short transactions on RCSI databases.
```

## STORAGE - Low free space

**First step:** Increase RDS allocated storage (or enable autoscaling) or free space.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - volumes and biggest files.
2. RDS: Modify > Allocated storage (online), or enable storage autoscaling.

**How to resolve it well**

```text
USUAL CAUSES
- Data growth, a log that cannot be reused (LOGUSED), forgotten backup files on local disk, tempdb growth.
BEST FIX
- RDS: enable storage autoscaling or modify allocated storage (it takes effect online but only once per 6 hours).
- Find the biggest files / tables (diagnosis) and purge or archive old data.
```

## RESTART - SQL Server restarted / failed over

**First step:** Check RDS events for the reason.

1. RDS console > Events (maintenance, failover, reboot, storage full).
2. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - start time, error log around it.

**How to resolve it well**

```text
USUAL CAUSES
- RDS maintenance window patching, Multi-AZ failover, instance class change, or a crash (look for a stack dump / 17066 in the error log).
BEST FIX
- Check RDS events (console / CloudWatch) for the reason; after a failover check that jobs, logins and linked servers work on the new primary.
PREVENT IT
- Put the RDS maintenance window in a quiet time and announce it.
```

## MAIL - Database Mail failing

**First step:** Read sysmail_event_log; usually SMTP credentials, server or port.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - mail queue status, failed items, event log.
2. MON Editor: Emails > Mail setup, then Delivery test. Doctor > Fix starts a stopped queue.

**How to resolve it well**

```text
USUAL CAUSES
- SMTP credentials expired / rotated, the SES identity not verified, port 587 blocked, or the Database Mail profile was renamed.
BEST FIX
- Diagnose shows sysmail_event_log. Fix the account (Emails tab, Database Mail setup) and send a test mail.
- Messages sent while mail was broken are not resent - check the Issues tab.
```

```sql
EXEC msdb.dbo.sysmail_start_sp;
```

## OLA_LOG - Ola Hallengren command failed

**First step:** Read the error of the failed command in dbo.CommandLog.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; or the Ola CommandLog tab.
2. Fix and re-run the job step.

**How to resolve it well**

```text
USUAL CAUSES
- An index / statistics / backup command in Ola's CommandLog failed: lock timeout, deadlock victim, a dropped object, or not enough log space.
BEST FIX
- Ola CommandLog tab shows the command and error. Lock timeouts: run IndexOptimize in a quieter window or with @LockTimeout and @TimeLimit. Log space: see LOGUSED.
```
