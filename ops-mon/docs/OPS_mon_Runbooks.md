# OPS.mon runbooks

Generated from `build/runbooks.py` (also in the database: `SELECT * FROM OPS.mon.Runbook;`). For any open issue: `EXEC OPS.mon.usp_Diagnose @IssueKey = N'<issue key>';` (MON Editor: Issues tab > Diagnose, or the Runbooks tab). Fix scripts are templates: replace `<...>` and run them yourself.

## FULL - FULL backup overdue

**First step:** Check the backup job / RDS backup task and run a FULL backup.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - last backups, RDS task status, free space.
2. Is the backup job (Ola DatabaseBackup / RDS native backup) enabled and did it fail? Check its history.
3. RDS: EXEC msdb.dbo.rds_task_status @db_name = N'<db>'; - S3 bucket, IAM role, KMS key errors.
4. Take a FULL backup now; the issue resolves at the next 5-minute cycle.
5. If the database does not need backups (scratch / restore copy): Databases tab, Full backup = OFF, or Monitored = OFF.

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

```sql
EXEC msdb.dbo.rds_backup_database @source_db_name = N'<db>', @s3_arn_to_backup_to = N'arn:aws:s3:::<bucket>/<db>_DIFF.bak', @type = N'DIFFERENTIAL';
```

## LOG - LOG backup overdue / chain broken

**First step:** Run a LOG backup; if the chain is broken take a FULL backup first.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - log backups of the last 24 h, recovery model, log_reuse_wait.
2. Log backup job running? On RDS, automated backups do the log backups every 5 minutes - check the instance's backup retention > 0.
3. Recovery model switched to SIMPLE and back? The chain is broken: take a FULL backup.
4. Log keeps growing until log backups run (see LOGUSED).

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

## CHECKDB - CHECKDB overdue

**First step:** Run DBCC CHECKDB (or the Ola integrity job) and check it found no corruption.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - last known good CHECKDB, Ola runs.
2. Run the integrity job, or DBCC CHECKDB in a quiet window (it is I/O heavy).
3. Corruption found: do not repair first - restore from backup is the safe path; open a ticket / AWS support case.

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

```sql
-- add log space (adjust size):
ALTER DATABASE [<db>] MODIFY FILE (NAME = N'<log_logical_name>', SIZE = 20GB);
```

## VLF - Too many virtual log files

**First step:** In a quiet window: log backup, shrink the log, grow it back in big fixed steps.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - VLF count and log growth settings.
2. Quiet window: BACKUP LOG (FULL recovery), then DBCC SHRINKFILE on the log, then grow it in 8 GB steps to the needed size.
3. Set a fixed autogrowth (e.g. 1-8 GB), never percent.

```sql
USE [<db>];
DBCC SHRINKFILE (N'<log_logical_name>', 1024);
ALTER DATABASE [<db>] MODIFY FILE (NAME = N'<log_logical_name>', SIZE = 8GB, FILEGROWTH = 1GB);
```

## FILEMAX - File close to MAXSIZE

**First step:** Raise MAXSIZE (or UNLIMITED) before inserts fail.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - file sizes, max sizes, growth.
2. Raise MAXSIZE or set UNLIMITED; check free volume space / RDS allocated storage.

```sql
ALTER DATABASE [<db>] MODIFY FILE (NAME = N'<logical_name>', MAXSIZE = UNLIMITED);
```

## DRIFT - Database configuration changed

**First step:** Intended: accept the new baseline (Config drift tab). Not intended: revert it.

1. Config drift tab (or EXEC OPS.mon.usp_ShowConfigDrift @OnlyDrift = 1;) shows baseline vs now and who altered the database.
2. Intended change: EXEC OPS.mon.usp_AcceptConfigBaseline @DatabaseName = N'<db>';
3. Not intended: revert with ALTER DATABASE and ask the person in 'last ALTER by'.

```sql
EXEC OPS.mon.usp_AcceptConfigBaseline @DatabaseName = N'<db>';
```

## CONFIG - Best-practice setting wrong

**First step:** Switch AUTO_CLOSE / AUTO_SHRINK off and use PAGE_VERIFY CHECKSUM.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>';
2. Apply the fix below in a normal change window (no downtime).

```sql
ALTER DATABASE [<db>] SET AUTO_CLOSE OFF;
ALTER DATABASE [<db>] SET AUTO_SHRINK OFF;
ALTER DATABASE [<db>] SET PAGE_VERIFY CHECKSUM;
```

## QSTORE - Query Store went READ_ONLY

**First step:** Raise MAX_STORAGE_SIZE_MB or clean it, then set it back to READ_WRITE.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - size, limit, readonly_reason.
2. Raise the limit (or lower retention / purge), then switch back to READ_WRITE.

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

```sql
-- only after checking with the owner:
KILL <head_session_id>;
```

## LONGQ - Long-running request

**First step:** Check the plan and waits of the request; decide with the owner whether to stop it.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - the request, waits, CPU, reads, statement.
2. Plan regression? Query Store > Regressed queries; force the last good plan.
3. Stop it only with the owner's agreement.

```sql
KILL <session_id>;
```

## OPENTRAN - Old open transaction

**First step:** Find the session holding the transaction (often an app that forgot COMMIT).

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - session, login, host, transaction age, log used.
2. It blocks log truncation and the tempdb version store. Contact the owner; KILL rolls it back.

```sql
KILL <session_id>;
```

## DEADLOCK - Deadlock

**First step:** Read the graph (objects, statements); fix access order or indexing.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - recent deadlocks with victim / survivor statements and the XML.
2. Open the deadlock_xml in SSMS (save as .xdl) to see the graph.
3. Typical fixes: same table order in both code paths, covering index, shorter transactions, RCSI.

## DEADLOCK_STORM - Many deadlocks in one hour

**First step:** Find the repeating pair of statements and fix the pattern.

1. EXEC OPS.mon.usp_Diagnose @Check = 'DEADLOCK';
2. Group by objects / statements: one pattern usually explains most.

## IOLAT - Storage I/O pressure

**First step:** Check RDS storage limits (IOPS / throughput / burst) and the workload at that time.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - latency per file now, pending I/O, top I/O queries.
2. CloudWatch: ReadLatency, WriteLatency, DiskQueueDepth, ReadIOPS / WriteIOPS vs provisioned, BurstBalance (gp2).
3. Short term: move heavy jobs; long term: gp3 with more IOPS / throughput, or tune the top I/O queries.

## DB_STATE - Database not ONLINE

**First step:** Check the error log for the reason before changing anything.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - state, user access, error log lines.
2. RECOVERING: wait (large transactions roll back). RECOVERY_PENDING / SUSPECT: storage or corruption - open a case.
3. SINGLE_USER by mistake: ALTER DATABASE [<db>] SET MULTI_USER;

```sql
ALTER DATABASE [<db>] SET MULTI_USER;
```

## AGENT_FAIL - SQL Agent job failed

**First step:** Read the failed step's message in the job history and re-run after the fix.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - failed steps with full messages.
2. Fix the cause (data, permissions, timeout), then start the job again.
3. Re-mailed daily until the job succeeds, is disabled, or the issue is acknowledged (Issues tab).

```sql
EXEC msdb.dbo.sp_start_job @job_name = N'<job name>';
```

## JOB_SLA - Maintenance job late / disabled / missing

**First step:** Re-enable or re-create the maintenance job.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - job list with last run / outcome / enabled.
2. Enable the job or fix its schedule.

```sql
EXEC msdb.dbo.sp_update_job @job_name = N'<job name>', @enabled = 1;
```

## JOB_LONG - Job running much longer than usual

**First step:** Check what the job session waits on (blocking, I/O).

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - running jobs, their sessions and waits.
2. Blocked? see BLOCKING. Plan change? Query Store.

## RDS_TASKS - RDS native backup / restore task failed

**First step:** Read the task_info of rds_task_status.

1. EXEC msdb.dbo.rds_task_status; (or usp_Diagnose) - task_info has the error.
2. Usual causes: S3 bucket policy, IAM role of the option group, KMS key, file already exists.

## ERRORLOG - Serious error log entry

**First step:** 823 / 824 / 825 = I/O or corruption: run CHECKDB now. 9002 = log full. 17883 = scheduler.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - recent high-signal error log lines.
2. 823/824/825: DBCC CHECKDB on the database, check storage, open an AWS case.
3. 9002: see LOGUSED.

## LOGIN_FAIL - Burst of failed logins

**First step:** See which login and client fail - usually an app with an old password after a rotation.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - failures per login / client / reason.
2. Old password after a secret rotation: update the application. Unknown client: security team.

## CPU - High CPU

**First step:** Find the top CPU queries now and in Query Store.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - running requests by CPU, top CPU statements, last hour of samples.
2. Plan regression: force the last good plan in Query Store. Missing index: check the plan.
3. Sustained growth: larger instance class.

## MEMGRANTS - Queries waiting for memory

**First step:** Find the queries with huge memory grants.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - grants waiting / granted.
2. Big sorts / hashes from bad estimates: update statistics, add indexes, MAX_GRANT_PERCENT hint as a stop-gap.

## TEMPDB - tempdb filling up

**First step:** Find the consumer: version store (long transaction), internal objects (sorts / hashes) or user objects (#tables).

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - space by type, top sessions, version store per database.
2. Version store: find the oldest open transaction (OPENTRAN).
3. Internal / user objects: the session in the list - contact the owner.

## STORAGE - Low free space

**First step:** Increase RDS allocated storage (or enable autoscaling) or free space.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - volumes and biggest files.
2. RDS: Modify > Allocated storage (online), or enable storage autoscaling.

## RESTART - SQL Server restarted / failed over

**First step:** Check RDS events for the reason.

1. RDS console > Events (maintenance, failover, reboot, storage full).
2. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - start time, error log around it.

## MAIL - Database Mail failing

**First step:** Read sysmail_event_log; usually SMTP credentials, server or port.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; - mail queue status, failed items, event log.
2. MON Editor: Emails > Mail setup, then Delivery test. Doctor > Fix starts a stopped queue.

```sql
EXEC msdb.dbo.sysmail_start_sp;
```

## OLA_LOG - Ola Hallengren command failed

**First step:** Read the error of the failed command in dbo.CommandLog.

1. EXEC OPS.mon.usp_Diagnose @IssueKey = N'<key>'; or the Ola CommandLog tab.
2. Fix and re-run the job step.
