/* =============================================================================
   SECTION 13d  -  DIAGNOSE  [5.13]
   One call for "tell me more" about any warning / failure - read-only, safe on production:
     EXEC OPS.mon.usp_Diagnose @IssueKey = N'BLOCKING:FrontOffice:254';   -- key from the mail / Issues tab
     EXEC OPS.mon.usp_Diagnose @Check = 'LOGUSED', @Database = N'PSA';     -- without an issue
   Result sets: 1. the issue and its runbook (first step, steps, fix template)  2..n. live data for that check.
   ============================================================================= */
CREATE OR ALTER PROCEDURE mon.usp_Diagnose
    @IssueKey nvarchar(400) = NULL,
    @Check    varchar(20)   = NULL,
    @Database sysname       = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET LOCK_TIMEOUT 5000;
    DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time'),
            @sql nvarchar(max), @dbid int, @msg nvarchar(2000);

    IF @IssueKey IS NOT NULL
    BEGIN
        SELECT TOP (1) @Database = COALESCE(@Database, i.database_name)
        FROM mon.Issue AS i WHERE i.issue_key = @IssueKey ORDER BY i.is_active DESC, i.issue_id DESC;
        IF @Check IS NULL
            SELECT TOP (1) @Check = k.check_code FROM mon.CheckCatalog AS k
            WHERE k.key_pattern IS NOT NULL AND @IssueKey LIKE k.key_pattern
            ORDER BY LEN(REPLACE(k.key_pattern, N'%', N'')) DESC;
        IF @Check IS NULL AND @IssueKey LIKE N'BACKUP:FULL:%' SET @Check = 'FULL';
    END;
    SET @Check = UPPER(ISNULL(@Check, ''));
    SET @dbid = DB_ID(@Database);

    /* 1. issue + runbook */
    SELECT ISNULL(@Check, '') AS check_code, @Database AS database_name, i.severity, i.workflow_state, i.title, i.detail,
           CONVERT(varchar(16), mon.fn_UtcToLocal(i.first_seen_utc, @tz), 120) AS first_seen,
           r.title AS runbook, r.first_step, r.steps, r.guide AS how_to_resolve,
           REPLACE(REPLACE(ISNULL(r.fix_sql, N''), N'<db>', ISNULL(@Database, N'<db>')), N'<key>', ISNULL(@IssueKey, N'<key>')) AS fix_template
    FROM (SELECT 1 AS x) AS one
    LEFT JOIN mon.vw_ActiveIssues AS i ON i.issue_key = @IssueKey
    LEFT JOIN mon.Runbook AS r ON r.check_code = @Check;

    BEGIN TRY
        IF @Check IN ('FULL', 'DIFF', 'LOG', 'RETENTION')
        BEGIN
            SELECT TOP (40) b.database_name, CASE b.type WHEN 'D' THEN 'FULL' WHEN 'I' THEN 'DIFF' ELSE 'LOG' END AS backup_type,
                   b.backup_start_date, b.backup_finish_date, b.is_copy_only,
                   CONVERT(decimal(19,1), COALESCE(b.compressed_backup_size, b.backup_size) / 1048576.0) AS size_mb,
                   b.first_lsn, b.last_lsn, m.physical_device_name
            FROM msdb.dbo.backupset AS b
            LEFT JOIN msdb.dbo.backupmediafamily AS m ON m.media_set_id = b.media_set_id AND m.family_sequence_number = 1
            WHERE b.database_name = @Database
            ORDER BY b.backup_finish_date DESC;
            SELECT d.name, d.recovery_model_desc, d.log_reuse_wait_desc, d.state_desc,
                   DATABASEPROPERTYEX(d.name, 'LastGoodCheckDbTime') AS last_good_checkdb
            FROM sys.databases AS d WHERE d.name = @Database;
            BEGIN TRY
                EXEC msdb.dbo.rds_task_status @db_name = @Database;
            END TRY BEGIN CATCH END CATCH;
        END
        ELSE IF @Check = 'CHECKDB'
        BEGIN
            SELECT s.database_name, s.last_checkdb_utc, s.checkdb_source FROM mon.DatabaseStatus AS s WHERE s.database_name = @Database;
            SELECT TOP (20) o.database_name, o.command_type, o.start_utc, o.end_utc, o.error_number, o.error_message
            FROM mon.OlaCommand AS o WHERE o.database_name = @Database AND o.command_type = N'DBCC_CHECKDB'
            ORDER BY o.start_utc DESC;
        END
        ELSE IF @Check IN ('LOGUSED', 'VLF', 'FILEMAX')
        BEGIN
            SELECT d.name, d.recovery_model_desc, d.log_reuse_wait_desc FROM sys.databases AS d WHERE d.database_id = @dbid;
            SELECT f.name AS logical_name, f.type_desc, f.physical_name,
                   CONVERT(decimal(19,1), f.size * 8 / 1024.0) AS size_mb,
                   CASE f.max_size WHEN -1 THEN N'UNLIMITED' ELSE CONVERT(nvarchar(30), CONVERT(decimal(19,1), f.max_size * 8 / 1024.0)) END AS max_mb,
                   CASE WHEN f.is_percent_growth = 1 THEN CONCAT(f.growth, N' %') ELSE CONCAT(f.growth * 8 / 1024, N' MB') END AS growth
            FROM sys.master_files AS f WHERE f.database_id = @dbid;
            SET @sql = N'USE ' + QUOTENAME(@Database) + N';
                SELECT CONVERT(decimal(19,1), total_log_size_in_bytes / 1048576.0) AS log_mb,
                       CONVERT(decimal(9,1), used_log_space_in_percent) AS used_pct,
                       (SELECT COUNT(*) FROM sys.dm_db_log_info(DB_ID())) AS vlf_count,
                       (SELECT COUNT(*) FROM sys.dm_db_log_info(DB_ID()) WHERE vlf_active = 1) AS vlf_active
                FROM sys.dm_db_log_space_usage;';
            IF @dbid IS NOT NULL EXEC sys.sp_executesql @sql;
            SELECT TOP (10) st.session_id, at.transaction_begin_time, DATEDIFF(MINUTE, at.transaction_begin_time, GETDATE()) AS open_min,
                   s.login_name, s.host_name, s.program_name, s.status,
                   CONVERT(decimal(19,1), dt.database_transaction_log_bytes_used / 1048576.0) AS log_mb
            FROM sys.dm_tran_database_transactions AS dt
            JOIN sys.dm_tran_session_transactions AS st ON st.transaction_id = dt.transaction_id
            JOIN sys.dm_tran_active_transactions AS at ON at.transaction_id = dt.transaction_id
            JOIN sys.dm_exec_sessions AS s ON s.session_id = st.session_id
            WHERE dt.database_id = @dbid ORDER BY at.transaction_begin_time;
        END
        ELSE IF @Check IN ('BLOCKING', 'LONGQ', 'OPENTRAN')
        BEGIN
            ;WITH B AS (SELECT DISTINCT blocking_session_id AS sid FROM sys.dm_exec_requests WHERE blocking_session_id > 0)
            SELECT s.session_id,
                   CASE WHEN b.sid IS NOT NULL AND ISNULL(r.blocking_session_id, 0) = 0 THEN 'HEAD BLOCKER'
                        WHEN b.sid IS NOT NULL THEN 'BLOCKED + BLOCKING' ELSE 'BLOCKED' END AS role,
                   NULLIF(r.blocking_session_id, 0) AS blocked_by, DB_NAME(COALESCE(r.database_id, s.database_id)) AS database_name,
                   r.wait_type, r.wait_time / 1000 AS wait_s, s.status, s.open_transaction_count, s.login_name, s.host_name,
                   s.program_name, LEFT(COALESCE(t.text, t2.text), 1000) AS sql_text
            FROM sys.dm_exec_sessions AS s
            LEFT JOIN sys.dm_exec_requests AS r ON r.session_id = s.session_id
            LEFT JOIN B AS b ON b.sid = s.session_id
            LEFT JOIN sys.dm_exec_connections AS c ON c.session_id = s.session_id
            OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
            OUTER APPLY sys.dm_exec_sql_text(c.most_recent_sql_handle) AS t2
            WHERE b.sid IS NOT NULL OR r.blocking_session_id > 0;
            SELECT TOP (25) r.session_id, DB_NAME(r.database_id) AS database_name, r.status, r.command,
                   DATEDIFF(SECOND, r.start_time, GETDATE()) AS running_s, r.wait_type, r.cpu_time / 1000 AS cpu_s, r.logical_reads,
                   s.login_name, s.host_name, s.program_name, LEFT(t.text, 1000) AS sql_text
            FROM sys.dm_exec_requests AS r JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id
            OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
            WHERE s.is_user_process = 1 AND r.session_id <> @@SPID AND (@dbid IS NULL OR r.database_id = @dbid)
            ORDER BY running_s DESC;
            SELECT TOP (25) st.session_id, DB_NAME(dt.database_id) AS database_name, at.transaction_begin_time,
                   DATEDIFF(MINUTE, at.transaction_begin_time, GETDATE()) AS open_min, s.status, s.login_name, s.host_name, s.program_name
            FROM sys.dm_tran_session_transactions AS st
            JOIN sys.dm_tran_active_transactions AS at ON at.transaction_id = st.transaction_id
            LEFT JOIN sys.dm_tran_database_transactions AS dt ON dt.transaction_id = st.transaction_id AND dt.database_id > 4
            JOIN sys.dm_exec_sessions AS s ON s.session_id = st.session_id
            WHERE st.session_id <> @@SPID ORDER BY at.transaction_begin_time;
            SELECT TOP (10) e.episode_id, e.blocked_since_utc, e.last_seen_utc, e.is_open, e.max_blocked_count, e.head_session_id,
                   e.head_login, e.head_host, e.head_program, e.head_database, e.top_wait_type, LEFT(e.head_sql, 1000) AS head_sql
            FROM mon.BlockingEpisode AS e ORDER BY e.blocked_since_utc DESC;
        END
        ELSE IF @Check IN ('DEADLOCK', 'DEADLOCK_STORM')
            SELECT TOP (20) d.event_utc, d.database_name, d.process_count, d.victim_login, d.victim_host, d.victim_app, d.objects,
                   d.victim_sql, d.survivor_sql, d.deadlock_xml
            FROM mon.Deadlock AS d ORDER BY d.event_utc DESC;
        ELSE IF @Check = 'IOLAT'
        BEGIN
            SELECT DB_NAME(v.database_id) AS database_name, f.name AS file_name, f.type_desc,
                   v.num_of_reads, CONVERT(decimal(12,1), v.io_stall_read_ms * 1.0 / NULLIF(v.num_of_reads, 0)) AS avg_read_ms,
                   v.num_of_writes, CONVERT(decimal(12,1), v.io_stall_write_ms * 1.0 / NULLIF(v.num_of_writes, 0)) AS avg_write_ms
            FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS v
            JOIN sys.master_files AS f ON f.database_id = v.database_id AND f.file_id = v.file_id
            ORDER BY (v.io_stall_read_ms + v.io_stall_write_ms) DESC;
            SELECT TOP (15) qs.total_logical_reads + qs.total_logical_writes AS total_io, qs.execution_count,
                   DB_NAME(t.dbid) AS database_name,
                   LEFT(SUBSTRING(t.text, qs.statement_start_offset / 2 + 1,
                        (CASE qs.statement_end_offset WHEN -1 THEN DATALENGTH(t.text) ELSE qs.statement_end_offset END - qs.statement_start_offset) / 2 + 1), 1000) AS statement
            FROM sys.dm_exec_query_stats AS qs CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS t
            ORDER BY total_io DESC;
        END
        ELSE IF @Check IN ('CPU', 'MEMGRANTS')
        BEGIN
            SELECT TOP (60) c.sample_utc, c.sql_cpu_pct, c.other_cpu_pct FROM mon.CpuSample AS c ORDER BY c.sample_utc DESC;
            SELECT TOP (15) qs.total_worker_time / 1000 AS total_cpu_ms, qs.execution_count,
                   qs.total_worker_time / 1000 / NULLIF(qs.execution_count, 0) AS avg_cpu_ms, DB_NAME(t.dbid) AS database_name,
                   LEFT(SUBSTRING(t.text, qs.statement_start_offset / 2 + 1,
                        (CASE qs.statement_end_offset WHEN -1 THEN DATALENGTH(t.text) ELSE qs.statement_end_offset END - qs.statement_start_offset) / 2 + 1), 1000) AS statement
            FROM sys.dm_exec_query_stats AS qs CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS t
            ORDER BY qs.total_worker_time DESC;
            SELECT g.session_id, g.requested_memory_kb / 1024 AS requested_mb, g.granted_memory_kb / 1024 AS granted_mb,
                   g.wait_time_ms / 1000 AS wait_s, g.dop, DB_NAME(t.dbid) AS database_name, LEFT(t.text, 1000) AS sql_text
            FROM sys.dm_exec_query_memory_grants AS g OUTER APPLY sys.dm_exec_sql_text(g.sql_handle) AS t
            ORDER BY g.requested_memory_kb DESC;
        END
        ELSE IF @Check = 'TEMPDB'
        BEGIN
            SELECT CONVERT(decimal(12,1), SUM(u.unallocated_extent_page_count) * 8 / 1024.0) AS free_mb,
                   CONVERT(decimal(12,1), SUM(u.version_store_reserved_page_count) * 8 / 1024.0) AS version_store_mb,
                   CONVERT(decimal(12,1), SUM(u.user_object_reserved_page_count) * 8 / 1024.0) AS user_objects_mb,
                   CONVERT(decimal(12,1), SUM(u.internal_object_reserved_page_count) * 8 / 1024.0) AS internal_objects_mb
            FROM tempdb.sys.dm_db_file_space_usage AS u;
            SELECT TOP (15) su.session_id, s.login_name, s.host_name, s.program_name,
                   (su.user_objects_alloc_page_count - su.user_objects_dealloc_page_count) * 8 / 1024 AS user_mb,
                   (su.internal_objects_alloc_page_count - su.internal_objects_dealloc_page_count) * 8 / 1024 AS internal_mb
            FROM sys.dm_db_session_space_usage AS su JOIN sys.dm_exec_sessions AS s ON s.session_id = su.session_id
            WHERE su.session_id <> @@SPID
            ORDER BY (su.user_objects_alloc_page_count + su.internal_objects_alloc_page_count) DESC;
            SELECT DB_NAME(v.database_id) AS database_name, CONVERT(decimal(12,1), v.reserved_space_kb / 1024.0) AS version_store_mb
            FROM sys.dm_tran_version_store_space_usage AS v ORDER BY v.reserved_space_kb DESC;
        END
        ELSE IF @Check = 'STORAGE'
        BEGIN
            SELECT DISTINCT vs.volume_mount_point, CONVERT(decimal(19,1), vs.total_bytes / 1073741824.0) AS total_gb,
                   CONVERT(decimal(19,1), vs.available_bytes / 1073741824.0) AS free_gb,
                   CONVERT(decimal(5,1), 100.0 * vs.available_bytes / NULLIF(vs.total_bytes, 0)) AS free_pct
            FROM sys.master_files AS f CROSS APPLY sys.dm_os_volume_stats(f.database_id, f.file_id) AS vs;
            SELECT TOP (20) DB_NAME(f.database_id) AS database_name, f.name, f.type_desc, CONVERT(decimal(19,1), f.size * 8 / 1024.0) AS size_mb
            FROM sys.master_files AS f ORDER BY f.size DESC;
        END
        ELSE IF @Check IN ('AGENT_FAIL', 'JOB_SLA', 'JOB_LONG')
        BEGIN
            /* [5.13.3] running jobs right now: wait, blocker, head blocker, both statements */
            DECLARE @job uniqueidentifier = TRY_CONVERT(uniqueidentifier, SUBSTRING(@IssueKey, CHARINDEX(N':', @IssueKey + N':') + 1, 36));
            SELECT a.job_name, a.session_id, a.step_id, a.status, a.wait_type, a.wait_ms / 1000 AS wait_s, a.wait_resource,
                   a.blocking_session_id, a.head_blocker_session_id, a.head_login, a.head_host, a.head_program, a.head_status,
                   a.head_open_tran, a.head_sql, a.job_sql, a.start_time
            FROM mon.vw_AgentJobSessions AS a
            WHERE @job IS NULL OR a.job_id = @job
            ORDER BY CASE WHEN a.blocking_session_id IS NOT NULL THEN 0 ELSE 1 END, a.wait_ms DESC;
            IF @job IS NOT NULL
                SELECT s.step_id, s.step_name, s.subsystem, s.database_name, LEFT(s.command, 4000) AS command
                FROM msdb.dbo.sysjobsteps AS s WHERE s.job_id = @job ORDER BY s.step_id;
            SELECT TOP (30) j.name AS job_name, h.step_id, h.step_name, msdb.dbo.agent_datetime(h.run_date, h.run_time) AS run_at,
                   h.run_duration, CASE h.run_status WHEN 0 THEN 'FAILED' WHEN 1 THEN 'OK' WHEN 3 THEN 'CANCELLED' ELSE 'OTHER' END AS outcome,
                   LEFT(h.message, 2000) AS message
            FROM msdb.dbo.sysjobhistory AS h JOIN msdb.dbo.sysjobs AS j ON j.job_id = h.job_id
            WHERE h.run_status IN (0, 3) ORDER BY h.instance_id DESC;
            SELECT j.name AS job_name, j.enabled, MAX(msdb.dbo.agent_datetime(h.run_date, h.run_time)) AS last_run,
                   SUM(CASE WHEN h.run_status = 0 AND h.step_id = 0 THEN 1 ELSE 0 END) AS failures_in_history
            FROM msdb.dbo.sysjobs AS j LEFT JOIN msdb.dbo.sysjobhistory AS h ON h.job_id = j.job_id
            GROUP BY j.name, j.enabled ORDER BY j.name;
        END
        ELSE IF @Check = 'RDS_TASKS'
            EXEC msdb.dbo.rds_task_status;
        ELSE IF @Check IN ('ERRORLOG', 'RESTART', 'DB_STATE')
        BEGIN
            SELECT sqlserver_start_time FROM sys.dm_os_sys_info;
            SELECT name, state_desc, user_access_desc, is_read_only FROM sys.databases WHERE @dbid IS NULL OR database_id = @dbid;
            SELECT TOP (50) e.log_utc, e.severity, e.error_number, e.message FROM mon.ErrorLogEvent AS e ORDER BY e.log_utc DESC;
        END
        ELSE IF @Check = 'LOGIN_FAIL'
            SELECT f.login_name, f.client_address, f.reason, SUM(f.failures) AS failures, MAX(f.hour_utc) AS last_hour_utc
            FROM mon.LoginFailure AS f WHERE f.hour_utc >= DATEADD(DAY, -1, SYSUTCDATETIME())
            GROUP BY f.login_name, f.client_address, f.reason ORDER BY failures DESC;
        ELSE IF @Check = 'MAIL'
        BEGIN
            BEGIN TRY EXEC msdb.dbo.sysmail_help_status_sp; END TRY BEGIN CATCH END CATCH;
            SELECT TOP (30) l.log_date, l.event_type, l.mailitem_id, LEFT(l.description, 1000) AS description
            FROM msdb.dbo.sysmail_event_log AS l ORDER BY l.log_id DESC;
            SELECT TOP (20) i.mailitem_id, i.sent_status, i.send_request_date, i.recipients, i.subject
            FROM msdb.dbo.sysmail_allitems AS i WHERE i.sent_status <> 'sent' ORDER BY i.mailitem_id DESC;
        END
        ELSE IF @Check IN ('DRIFT', 'CONFIG')
        BEGIN
            EXEC mon.usp_ShowConfigDrift @OnlyDrift = 0;
            SELECT name, recovery_model_desc, compatibility_level, page_verify_option_desc, is_auto_close_on, is_auto_shrink_on,
                   is_read_committed_snapshot_on, snapshot_isolation_state_desc, user_access_desc, SUSER_SNAME(owner_sid) AS owner_name
            FROM sys.databases WHERE @dbid IS NULL OR database_id = @dbid;
        END
        ELSE IF @Check = 'QSTORE'
        BEGIN
            SET @sql = N'USE ' + QUOTENAME(@Database) + N'; SELECT actual_state_desc, desired_state_desc, readonly_reason,
                         current_storage_size_mb, max_storage_size_mb, stale_query_threshold_days FROM sys.database_query_store_options;';
            IF @dbid IS NOT NULL EXEC sys.sp_executesql @sql;
        END
        ELSE IF @Check = 'OLA_LOG'
            SELECT TOP (30) o.database_name, o.command_type, o.start_utc, o.end_utc, o.error_number, o.error_message
            FROM mon.OlaCommand AS o WHERE ISNULL(o.error_number, 0) <> 0 ORDER BY o.start_utc DESC;
        ELSE
            SELECT component_name, last_success_utc, consecutive_failures, last_error_message FROM mon.ComponentStatus
            ORDER BY consecutive_failures DESC, component_name;
    END TRY
    BEGIN CATCH
        SET @msg = ERROR_MESSAGE();
        SELECT N'Diagnosis query failed' AS note, @msg AS error_message;
    END CATCH;
END;
GO
