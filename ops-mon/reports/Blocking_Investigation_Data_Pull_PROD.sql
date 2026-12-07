/* =====================================================================================
   Blocking investigation - data pull                    (READ-ONLY)
   Reads OPS.mon history, Query Store of the application database, msdb job info and
   a few DMVs. Creates no permanent objects, changes nothing, sends no mail.
   Output: ONE result set with ONE XML cell. Click it, File > Save As... (any name),
           then parse the JSON inside the <?json ... ?> wrapper.
   SSMS: Tools > Options > Query Results > SQL Server > Results to Grid >
         Maximum Characters Retrieved > XML data = Unlimited   (then open a new query window)
   Typical run time: under a minute. Every section runs in its own TRY/CATCH; a failed
   section is reported inside the output and does not stop the others.
   ===================================================================================== */
SET NOCOUNT ON;
SET DEADLOCK_PRIORITY LOW;
SET LOCK_TIMEOUT 15000;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

/* ---------------- parameters ---------------- */
DECLARE @FromLocal datetime2(0) = '2026-12-04 18:00';      /* window start, local time below */
DECLARE @ToLocal   datetime2(0) = '2026-12-07 10:00';      /* window end                     */
DECLARE @TimeZone  sysname      = N'Eastern Standard Time';
DECLARE @AppDb     sysname      = N'FrontOffice';          /* database with Query Store and the load procedure */
DECLARE @StageDb   sysname      = N'MIO_LOAD';             /* staging database of the load (same as @AppDb if there is none) */
DECLARE @TableLike nvarchar(200) = N'SSO[_]%';              /* LIKE pattern of the tables the load writes */
DECLARE @Proc      nvarchar(300) = N'dbo.PROC_LOAD_SSO_TABLES_AWS';
DECLARE @IncludeProcText bit    = 1;                       /* 0 = do not include the procedure source */
/* -------------------------------------------- */

DECLARE @f datetime2(0) = CAST(@FromLocal AT TIME ZONE @TimeZone AT TIME ZONE 'UTC' AS datetime2(0));
DECLARE @t datetime2(0) = CAST(@ToLocal   AT TIME ZONE @TimeZone AT TIME ZONE 'UTC' AS datetime2(0));
DECLARE @pf datetime2(0) = DATEADD(DAY, -7, @f), @pt datetime2(0) = DATEADD(DAY, -7, @t);   /* same weekdays one week earlier */

IF DB_ID(@StageDb) IS NULL SET @StageDb = @AppDb;
IF DB_ID(@AppDb) IS NULL BEGIN RAISERROR(N'Database %s not found - set @AppDb.', 16, 1, @AppDb); RETURN; END;
IF DB_ID(N'OPS') IS NULL BEGIN RAISERROR(N'Database OPS not found.', 16, 1); RETURN; END;

IF OBJECT_ID(N'tempdb..#sec') IS NOT NULL DROP TABLE #sec;
CREATE TABLE #sec (id int IDENTITY(1,1) PRIMARY KEY, name sysname NOT NULL, in_app bit NOT NULL, q nvarchar(max) NOT NULL,
                   j nvarchar(max) NULL, err nvarchar(2000) NULL, ms int NULL);

INSERT #sec (name, in_app, q) VALUES (N'meta', 0, N'SELECT server_name = @@SERVERNAME, version = @@VERSION, collected_utc = SYSUTCDATETIME(),
       from_utc = @f, to_utc = @t, prev_from_utc = @pf, prev_to_utc = @pt,
       sql_start_utc = (SELECT DATEADD(MINUTE, DATEDIFF(MINUTE, SYSDATETIME(), SYSUTCDATETIME()), sqlserver_start_time) FROM sys.dm_os_sys_info),
       cpu_count = (SELECT cpu_count FROM sys.dm_os_sys_info),
       ram_mb = (SELECT physical_memory_kb / 1024 FROM sys.dm_os_sys_info),
       mon_version = (SELECT TOP (1) version FROM OPS.mon.ReleaseHistory ORDER BY release_id DESC)');
INSERT #sec (name, in_app, q) VALUES (N'databases', 0, N'SELECT database_id, name, is_read_committed_snapshot_on, snapshot_isolation_state_desc, recovery_model_desc, compatibility_level
FROM sys.databases');
INSERT #sec (name, in_app, q) VALUES (N'config', 0, N'SELECT name, value_in_use = CAST(value_in_use AS bigint) FROM sys.configurations
WHERE name IN (N''max degree of parallelism'', N''cost threshold for parallelism'', N''max server memory (MB)'', N''recovery interval (min)'', N''optimize for ad hoc workloads'')');
INSERT #sec (name, in_app, q) VALUES (N'episodes', 0, N'SELECT TOP (3000) episode_id, head_session_id, head_login_time, blocked_since_utc, first_sample_utc, last_seen_utc, ended_utc, is_open,
       sample_count, max_blocked_count, max_wait_s = max_wait_ms / 1000, head_status, head_login, head_host, head_program, head_database,
       head_open_tran_count, head_tran_begin_utc, head_command, head_wait_type,
       head_sql = LEFT(head_sql, 700), head_input_buffer = LEFT(head_input_buffer, 700),
       top_wait_type, top_wait_resource, blocked_sql_sample = LEFT(blocked_sql_sample, 300), databases_affected
FROM OPS.mon.BlockingEpisode
WHERE last_seen_utc >= @f AND first_sample_utc < @t
ORDER BY first_sample_utc');
INSERT #sec (name, in_app, q) VALUES (N'waiters', 0, N'SELECT TOP (6000) episode_id, session_id, host = MAX(host_name), login = MAX(login_name), db = MAX(database_name),
       first_utc = MIN(sample_utc), last_utc = MAX(sample_utc), samples = COUNT(*), max_wait_s = MAX(wait_ms) / 1000,
       blockers = COUNT(DISTINCT blocking_session_id), last_blocker = MAX(blocking_session_id), lvl = MAX(chain_level),
       wait_type = MAX(wait_type), wait_resource = MAX(wait_resource), stmt = MAX(LEFT(statement_text, 160))
FROM OPS.mon.BlockingSample
WHERE sample_utc >= @f AND sample_utc < @t
GROUP BY episode_id, session_id
ORDER BY MAX(wait_ms) DESC');
INSERT #sec (name, in_app, q) VALUES (N'blocking_timeline', 0, N'SELECT bucket_utc = DATEADD(MINUTE, DATEDIFF(MINUTE, 0, sample_utc) / 10 * 10, 0),
       blocked_sessions = COUNT(DISTINCT session_id), episodes = COUNT(DISTINCT episode_id),
       max_wait_s = MAX(wait_ms) / 1000, samples = COUNT(DISTINCT sample_utc)
FROM OPS.mon.BlockingSample
WHERE sample_utc >= @f AND sample_utc < @t
GROUP BY DATEADD(MINUTE, DATEDIFF(MINUTE, 0, sample_utc) / 10 * 10, 0)');
INSERT #sec (name, in_app, q) VALUES (N'blocking_by_resource', 0, N'SELECT TOP (300) wait_type, wait_resource, db = MAX(database_name), sessions = COUNT(DISTINCT session_id), episodes = COUNT(DISTINCT episode_id),
       first_utc = MIN(sample_utc), last_utc = MAX(sample_utc), max_wait_s = MAX(wait_ms) / 1000, blocked_session_samples = COUNT(*)
FROM OPS.mon.BlockingSample
WHERE sample_utc >= @f AND sample_utc < @t
GROUP BY wait_type, wait_resource
ORDER BY COUNT(*) DESC');
INSERT #sec (name, in_app, q) VALUES (N'blocking_prev_week', 0, N'SELECT TOP (3000) episode_id, head_session_id, blocked_since_utc, first_sample_utc, last_seen_utc, max_blocked_count, max_wait_s = max_wait_ms / 1000,
       head_host, head_database, head_tran_begin_utc, top_wait_type, top_wait_resource, head_sql = LEFT(head_sql, 200)
FROM OPS.mon.BlockingEpisode
WHERE last_seen_utc >= @pf AND first_sample_utc < @pt
ORDER BY first_sample_utc');
INSERT #sec (name, in_app, q) VALUES (N'issues', 0, N'SELECT TOP (2500) issue_id, category, severity, database_name, title, detail = LEFT(detail, 1200), first_seen_utc, last_seen_utc, resolved_utc, is_active
FROM OPS.mon.Issue
WHERE first_seen_utc < @t AND ISNULL(resolved_utc, @t) >= @f AND category NOT IN (''BLOCKING'')
ORDER BY first_seen_utc');
INSERT #sec (name, in_app, q) VALUES (N'errorlog', 0, N'SELECT TOP (1500) log_utc, process_info, error_number, severity, message = LEFT(message, 600)
FROM OPS.mon.ErrorLogEvent WHERE log_utc >= @f AND log_utc < @t ORDER BY log_utc');
INSERT #sec (name, in_app, q) VALUES (N'errorlog_prev_week_flushcache', 0, N'SELECT TOP (500) log_utc, message = LEFT(message, 300)
FROM OPS.mon.ErrorLogEvent WHERE log_utc >= @pf AND log_utc < @pt AND message LIKE N''%FlushCache%'' ORDER BY log_utc');
INSERT #sec (name, in_app, q) VALUES (N'agent_runs', 0, N'SELECT TOP (3000) job_name, run_status, run_start_utc, duration_s, message = LEFT(message, 300)
FROM OPS.mon.AgentJobRun
WHERE run_start_utc < @t AND DATEADD(SECOND, duration_s, run_start_utc) >= @f AND job_name NOT LIKE N''MON - %''
ORDER BY run_start_utc');
INSERT #sec (name, in_app, q) VALUES (N'agent_jobs_long', 0, N'SELECT TOP (60) j.name, runs = COUNT(*), max_s = MAX(h.run_duration / 10000 * 3600 + h.run_duration / 100 % 100 * 60 + h.run_duration % 100),
       first_start = MIN(msdb.dbo.agent_datetime(h.run_date, h.run_time)), last_start = MAX(msdb.dbo.agent_datetime(h.run_date, h.run_time)),
       failed = SUM(CASE WHEN h.run_status = 0 THEN 1 ELSE 0 END), note = N''agent times are server local time''
FROM msdb.dbo.sysjobhistory AS h JOIN msdb.dbo.sysjobs AS j ON j.job_id = h.job_id
WHERE h.step_id = 0 AND h.run_date >= CONVERT(int, CONVERT(char(8), @f, 112)) AND h.run_date <= CONVERT(int, CONVERT(char(8), @t, 112))
GROUP BY j.name ORDER BY 3 DESC');
INSERT #sec (name, in_app, q) VALUES (N'cpu', 0, N'SELECT bucket_utc = DATEADD(MINUTE, DATEDIFF(MINUTE, 0, sample_utc) / 15 * 15, 0), avg_sql = AVG(CAST(sql_cpu_pct AS int)), max_sql = MAX(sql_cpu_pct), max_other = MAX(other_cpu_pct), n = COUNT(*)
FROM OPS.mon.CpuSample WHERE sample_utc >= @f AND sample_utc < @t
GROUP BY DATEADD(MINUTE, DATEDIFF(MINUTE, 0, sample_utc) / 15 * 15, 0)');
INSERT #sec (name, in_app, q) VALUES (N'cpu_prev_week', 0, N'SELECT bucket_utc = DATEADD(MINUTE, DATEDIFF(MINUTE, 0, sample_utc) / 60 * 60, 0), avg_sql = AVG(CAST(sql_cpu_pct AS int)), max_sql = MAX(sql_cpu_pct)
FROM OPS.mon.CpuSample WHERE sample_utc >= @pf AND sample_utc < @pt
GROUP BY DATEADD(MINUTE, DATEDIFF(MINUTE, 0, sample_utc) / 60 * 60, 0)');
INSERT #sec (name, in_app, q) VALUES (N'perf', 0, N'SELECT bucket_utc = DATEADD(MINUTE, DATEDIFF(MINUTE, 0, sample_utc) / 15 * 15, 0), min_ple = MIN(ple_sec), max_grants_pending = MAX(memory_grants_pending),
       batches = MAX(batch_requests_total) - MIN(batch_requests_total), max_conn = MAX(user_connections), total_mem_mb = MAX(total_mem_mb), target_mem_mb = MAX(target_mem_mb),
       tempdb_used_mb = MAX(tempdb_used_mb), vs_mb = MAX(tempdb_version_store_mb), n = COUNT(*)
FROM OPS.mon.PerfSample WHERE sample_utc >= @f AND sample_utc < @t
GROUP BY DATEADD(MINUTE, DATEDIFF(MINUTE, 0, sample_utc) / 15 * 15, 0)');
INSERT #sec (name, in_app, q) VALUES (N'waits', 0, N'SELECT hr_utc, wait_type, wait_s, tasks, signal_s FROM (
    SELECT hr_utc, wait_type, wait_s = SUM(d_ms) / 1000, tasks = SUM(d_tasks), signal_s = SUM(d_sig) / 1000,
           rn = ROW_NUMBER() OVER (PARTITION BY hr_utc ORDER BY SUM(d_ms) DESC)
    FROM (
        SELECT hr_utc = DATEADD(HOUR, DATEDIFF(HOUR, 0, snapshot_utc), 0), wait_type,
               d_ms = wait_ms - LAG(wait_ms) OVER (PARTITION BY wait_type ORDER BY snapshot_utc),
               d_tasks = waiting_tasks - LAG(waiting_tasks) OVER (PARTITION BY wait_type ORDER BY snapshot_utc),
               d_sig = signal_ms - LAG(signal_ms) OVER (PARTITION BY wait_type ORDER BY snapshot_utc)
        FROM OPS.mon.WaitStatsSnapshot WHERE snapshot_utc >= DATEADD(HOUR, -1, @f) AND snapshot_utc < @t
    ) AS d WHERE d_ms > 0 AND hr_utc >= @f
    GROUP BY hr_utc, wait_type
) AS x WHERE rn <= 12');
INSERT #sec (name, in_app, q) VALUES (N'waits_prev_week', 0, N'SELECT hr_utc, wait_type, wait_s, tasks, signal_s FROM (
    SELECT hr_utc, wait_type, wait_s = SUM(d_ms) / 1000, tasks = SUM(d_tasks), signal_s = SUM(d_sig) / 1000,
           rn = ROW_NUMBER() OVER (PARTITION BY hr_utc ORDER BY SUM(d_ms) DESC)
    FROM (
        SELECT hr_utc = DATEADD(HOUR, DATEDIFF(HOUR, 0, snapshot_utc), 0), wait_type,
               d_ms = wait_ms - LAG(wait_ms) OVER (PARTITION BY wait_type ORDER BY snapshot_utc),
               d_tasks = waiting_tasks - LAG(waiting_tasks) OVER (PARTITION BY wait_type ORDER BY snapshot_utc),
               d_sig = signal_ms - LAG(signal_ms) OVER (PARTITION BY wait_type ORDER BY snapshot_utc)
        FROM OPS.mon.WaitStatsSnapshot WHERE snapshot_utc >= DATEADD(HOUR, -1, @pf) AND snapshot_utc < @pt
    ) AS d WHERE d_ms > 0 AND hr_utc >= @pf
    GROUP BY hr_utc, wait_type
) AS x WHERE rn <= 6');
INSERT #sec (name, in_app, q) VALUES (N'file_io', 0, N'SELECT hr_utc, db, type_desc, reads = SUM(d_r), writes = SUM(d_w), read_mb = SUM(d_br) / 1048576, write_mb = SUM(d_bw) / 1048576,
       read_ms = CASE WHEN SUM(d_r) > 0 THEN SUM(d_sr) / SUM(d_r) END, write_ms = CASE WHEN SUM(d_w) > 0 THEN SUM(d_sw) / SUM(d_w) END
FROM (
    SELECT hr_utc = DATEADD(HOUR, DATEDIFF(HOUR, 0, snapshot_utc), 0), db = ISNULL(database_name, CAST(database_id AS nvarchar(20))), type_desc,
           d_r = num_reads - LAG(num_reads) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc),
           d_w = num_writes - LAG(num_writes) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc),
           d_sr = io_stall_read_ms - LAG(io_stall_read_ms) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc),
           d_sw = io_stall_write_ms - LAG(io_stall_write_ms) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc),
           d_br = bytes_read - LAG(bytes_read) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc),
           d_bw = bytes_written - LAG(bytes_written) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc)
    FROM OPS.mon.FileStatsSnapshot WHERE snapshot_utc >= DATEADD(HOUR, -1, @f) AND snapshot_utc < @t
) AS d WHERE d_r >= 0 AND d_w >= 0 AND hr_utc >= @f
GROUP BY hr_utc, db, type_desc
HAVING SUM(d_r) + SUM(d_w) > 500');
INSERT #sec (name, in_app, q) VALUES (N'file_io_prev_week', 0, N'SELECT hr_utc, db, type_desc, reads = SUM(d_r), writes = SUM(d_w), read_mb = SUM(d_br) / 1048576, write_mb = SUM(d_bw) / 1048576,
       read_ms = CASE WHEN SUM(d_r) > 0 THEN SUM(d_sr) / SUM(d_r) END, write_ms = CASE WHEN SUM(d_w) > 0 THEN SUM(d_sw) / SUM(d_w) END
FROM (
    SELECT hr_utc = DATEADD(HOUR, DATEDIFF(HOUR, 0, snapshot_utc), 0), db = ISNULL(database_name, CAST(database_id AS nvarchar(20))), type_desc,
           d_r = num_reads - LAG(num_reads) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc),
           d_w = num_writes - LAG(num_writes) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc),
           d_sr = io_stall_read_ms - LAG(io_stall_read_ms) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc),
           d_sw = io_stall_write_ms - LAG(io_stall_write_ms) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc),
           d_br = bytes_read - LAG(bytes_read) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc),
           d_bw = bytes_written - LAG(bytes_written) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc)
    FROM OPS.mon.FileStatsSnapshot WHERE snapshot_utc >= DATEADD(HOUR, -1, @pf) AND snapshot_utc < @pt
) AS d WHERE d_r >= 0 AND d_w >= 0 AND hr_utc >= @pf
GROUP BY hr_utc, db, type_desc
HAVING SUM(d_r) + SUM(d_w) > 20000');
INSERT #sec (name, in_app, q) VALUES (N'tempdb', 0, N'SELECT sample_utc, size_mb, used_mb, user_obj_mb, internal_obj_mb, version_store_mb, log_used_pct, vs_active_tran, vs_longest_tran_s, vs_longest_session_id,
       vs_longest_login, vs_longest_database, vs_longest_program, top_session_mb, top_session_id, io_writes, io_stall_write_ms, io_reads, io_stall_read_ms
FROM OPS.mon.TempdbSample WHERE sample_utc >= @f AND sample_utc < @t');
INSERT #sec (name, in_app, q) VALUES (N'tempdb_vs_by_db', 0, N'SELECT hr_utc = DATEADD(HOUR, DATEDIFF(HOUR, 0, sample_utc), 0), database_name, max_reserved_mb = MAX(reserved_mb), max_active_tran = MAX(active_tran), max_longest_tran_s = MAX(longest_tran_s)
FROM OPS.mon.TempdbVersionStoreDb WHERE sample_utc >= @f AND sample_utc < @t
GROUP BY DATEADD(HOUR, DATEDIFF(HOUR, 0, sample_utc), 0), database_name HAVING MAX(reserved_mb) >= 10');
INSERT #sec (name, in_app, q) VALUES (N'tempdb_vs_generators', 0, N'SELECT TOP (40) database_name, object_name, index_name, max_version_mb = MAX(version_mb), first_utc = MIN(sample_utc), last_utc = MAX(sample_utc), samples = COUNT(*)
FROM OPS.mon.TempdbVersionGenerator WHERE sample_utc >= @f AND sample_utc < @t
GROUP BY database_name, object_name, index_name ORDER BY MAX(version_mb) DESC');
INSERT #sec (name, in_app, q) VALUES (N'tempdb_consumers', 0, N'SELECT TOP (60) session_id, login_name = MAX(login_name), host_name = MAX(host_name), program_name = MAX(program_name), database_name = MAX(database_name),
       max_total_mb = MAX(total_mb), max_elapsed_s = MAX(request_elapsed_s), first_utc = MIN(sample_utc), last_utc = MAX(sample_utc), samples = COUNT(*),
       sql_text = MAX(LEFT(sql_text, 300))
FROM OPS.mon.TempdbTopConsumer WHERE sample_utc >= @f AND sample_utc < @t
GROUP BY session_id, CONVERT(date, sample_utc) ORDER BY MAX(total_mb) DESC');
INSERT #sec (name, in_app, q) VALUES (N'tempdb_growth', 0, N'SELECT TOP (300) event_utc, file_name, event_type, growth_mb, duration_ms FROM OPS.mon.TempdbGrowthEvent WHERE event_utc >= @f AND event_utc < @t ORDER BY event_utc');
INSERT #sec (name, in_app, q) VALUES (N'engine_runs', 0, N'SELECT engine_run_id, started_utc, last_heartbeat_utc, ended_utc, iterations, full_cycles, end_reason
FROM OPS.mon.EngineRun WHERE started_utc < @t AND ISNULL(ended_utc, last_heartbeat_utc) >= @f');
INSERT #sec (name, in_app, q) VALUES (N'components', 0, N'SELECT component_name, last_attempt_utc, last_success_utc, last_duration_ms, consecutive_failures, last_error_message = LEFT(last_error_message, 400) FROM OPS.mon.ComponentStatus');
INSERT #sec (name, in_app, q) VALUES (N'deadlocks', 0, N'SELECT TOP (100) event_utc, database_name, process_count, victim_host, victim_sql = LEFT(victim_sql, 300), survivor_sql = LEFT(survivor_sql, 300), objects
FROM OPS.mon.Deadlock WHERE event_utc >= @f AND event_utc < @t ORDER BY event_utc');
INSERT #sec (name, in_app, q) VALUES (N'now_applocks', 0, N'SELECT TOP (500) l.request_session_id, db = DB_NAME(l.resource_database_id), l.resource_description, l.request_mode, l.request_status, l.request_owner_type,
       s.login_name, s.host_name, s.program_name, s.status, s.open_transaction_count, s.last_request_start_time, r.wait_type, wait_s = r.wait_time / 1000, r.blocking_session_id
FROM sys.dm_tran_locks AS l JOIN sys.dm_exec_sessions AS s ON s.session_id = l.request_session_id
LEFT JOIN sys.dm_exec_requests AS r ON r.session_id = l.request_session_id
WHERE l.resource_type = N''APPLICATION''');
INSERT #sec (name, in_app, q) VALUES (N'now_requests', 0, N'SELECT TOP (200) r.session_id, s.login_name, s.host_name, s.program_name, db = DB_NAME(r.database_id), r.status, r.command, r.start_time, elapsed_s = r.total_elapsed_time / 1000,
       cpu_s = r.cpu_time / 1000, r.logical_reads, r.writes, r.wait_type, wait_s = r.wait_time / 1000, r.blocking_session_id, r.open_transaction_count, r.dop,
       stmt = LEFT(t.text, 400)
FROM sys.dm_exec_requests AS r JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
WHERE s.is_user_process = 1 AND r.session_id <> @@SPID AND r.total_elapsed_time > 60000
ORDER BY r.total_elapsed_time DESC');
INSERT #sec (name, in_app, q) VALUES (N'qs_options', 1, N'SELECT actual_state_desc, readonly_reason, current_storage_size_mb, max_storage_size_mb, interval_length_minutes, query_capture_mode_desc, stale_query_threshold_days FROM sys.database_query_store_options');
INSERT #sec (name, in_app, q) VALUES (N'qs_proc_by_plan', 1, N'SELECT TOP (1500) wk = CASE WHEN i.start_time >= @f THEN ''this'' ELSE ''prev'' END, q.query_id, p.plan_id, ex_type = rs.execution_type_desc,
       execs = SUM(rs.count_executions),
       avg_dur_ms = CAST(SUM(rs.avg_duration * rs.count_executions) / NULLIF(SUM(rs.count_executions), 0) / 1000.0 AS decimal(19,1)),
       max_dur_ms = CAST(MAX(rs.max_duration) / 1000.0 AS decimal(19,1)),
       total_dur_s = CAST(SUM(rs.avg_duration * rs.count_executions) / 1000000.0 AS decimal(19,1)),
       avg_cpu_ms = CAST(SUM(rs.avg_cpu_time * rs.count_executions) / NULLIF(SUM(rs.count_executions), 0) / 1000.0 AS decimal(19,1)),
       avg_reads = CAST(SUM(rs.avg_logical_io_reads * rs.count_executions) / NULLIF(SUM(rs.count_executions), 0) AS bigint),
       max_reads = CAST(MAX(rs.max_logical_io_reads) AS bigint),
       avg_writes = CAST(SUM(rs.avg_logical_io_writes * rs.count_executions) / NULLIF(SUM(rs.count_executions), 0) AS bigint),
       avg_phys_reads = CAST(SUM(rs.avg_physical_io_reads * rs.count_executions) / NULLIF(SUM(rs.count_executions), 0) AS bigint),
       avg_rows = CAST(SUM(rs.avg_rowcount * rs.count_executions) / NULLIF(SUM(rs.count_executions), 0) AS bigint),
       max_rows = CAST(MAX(rs.max_rowcount) AS bigint),
       avg_tempdb_pages = CAST(SUM(rs.avg_tempdb_space_used * rs.count_executions) / NULLIF(SUM(rs.count_executions), 0) AS bigint),
       max_dop = MAX(rs.max_dop), max_mem_mb = CAST(MAX(rs.max_query_max_used_memory) * 8 / 1024.0 AS decimal(19,1)),
       first_utc = MIN(CAST(i.start_time AS datetime2(0))), last_utc = MAX(CAST(i.start_time AS datetime2(0))),
       forced = MAX(CAST(p.is_forced_plan AS int)), plan_compiled_utc = MAX(CAST(p.last_compile_start_time AS datetime2(0)))

FROM sys.query_store_query AS q
JOIN sys.query_store_plan AS p ON p.query_id = q.query_id
JOIN sys.query_store_runtime_stats AS rs ON rs.plan_id = p.plan_id
JOIN sys.query_store_runtime_stats_interval AS i ON i.runtime_stats_interval_id = rs.runtime_stats_interval_id

WHERE ((i.start_time >= @f AND i.start_time < @t) OR (i.start_time >= @pf AND i.start_time < @pt)) AND q.object_id = OBJECT_ID(@proc)
GROUP BY CASE WHEN i.start_time >= @f THEN ''this'' ELSE ''prev'' END, q.query_id, p.plan_id, rs.execution_type_desc
ORDER BY SUM(rs.avg_duration * rs.count_executions) DESC');
INSERT #sec (name, in_app, q) VALUES (N'qs_proc_by_hour', 1, N'SELECT TOP (5000) hr_utc = CAST(i.start_time AS datetime2(0)), q.query_id, p.plan_id, ex_type = rs.execution_type,
       execs = SUM(rs.count_executions),
       total_dur_s = CAST(SUM(rs.avg_duration * rs.count_executions) / 1000000.0 AS decimal(19,1)),
       max_dur_s = CAST(MAX(rs.max_duration) / 1000000.0 AS decimal(19,1)),
       total_cpu_s = CAST(SUM(rs.avg_cpu_time * rs.count_executions) / 1000000.0 AS decimal(19,1)),
       total_reads = CAST(SUM(rs.avg_logical_io_reads * rs.count_executions) AS bigint),
       total_phys_reads = CAST(SUM(rs.avg_physical_io_reads * rs.count_executions) AS bigint),
       total_writes = CAST(SUM(rs.avg_logical_io_writes * rs.count_executions) AS bigint),
       total_rows = CAST(SUM(rs.avg_rowcount * rs.count_executions) AS bigint)

FROM sys.query_store_query AS q
JOIN sys.query_store_plan AS p ON p.query_id = q.query_id
JOIN sys.query_store_runtime_stats AS rs ON rs.plan_id = p.plan_id
JOIN sys.query_store_runtime_stats_interval AS i ON i.runtime_stats_interval_id = rs.runtime_stats_interval_id

WHERE ((i.start_time >= @f AND i.start_time < @t) OR (i.start_time >= @pf AND i.start_time < @pt)) AND q.object_id = OBJECT_ID(@proc)
GROUP BY CAST(i.start_time AS datetime2(0)), q.query_id, p.plan_id, rs.execution_type
ORDER BY SUM(rs.avg_duration * rs.count_executions) DESC');
INSERT #sec (name, in_app, q) VALUES (N'qs_proc_texts', 1, N'SELECT q.query_id, q.query_hash, param = q.query_parameterization_type_desc, txt = LEFT(qt.query_sql_text, 900)
FROM sys.query_store_query AS q JOIN sys.query_store_query_text AS qt ON qt.query_text_id = q.query_text_id
WHERE q.object_id = OBJECT_ID(@proc)');
INSERT #sec (name, in_app, q) VALUES (N'qs_proc_waits', 1, N'SELECT wk = CASE WHEN i.start_time >= @f THEN ''this'' ELSE ''prev'' END, p.query_id, cat = ws.wait_category_desc,
       wait_s = CAST(SUM(ws.total_query_wait_time_ms) / 1000.0 AS decimal(19,1))
FROM sys.query_store_wait_stats AS ws
JOIN sys.query_store_plan AS p ON p.plan_id = ws.plan_id
JOIN sys.query_store_query AS q ON q.query_id = p.query_id
JOIN sys.query_store_runtime_stats_interval AS i ON i.runtime_stats_interval_id = ws.runtime_stats_interval_id
WHERE ((i.start_time >= @f AND i.start_time < @t) OR (i.start_time >= @pf AND i.start_time < @pt)) AND q.object_id = OBJECT_ID(@proc)
GROUP BY CASE WHEN i.start_time >= @f THEN ''this'' ELSE ''prev'' END, p.query_id, ws.wait_category_desc
HAVING SUM(ws.total_query_wait_time_ms) >= 1000');
INSERT #sec (name, in_app, q) VALUES (N'qs_top_queries', 1, N'SELECT x.*, obj = OBJECT_NAME(q.object_id), txt = LEFT(qt.query_sql_text, 250) FROM (
    SELECT TOP (40) p.query_id, plans = COUNT(DISTINCT p.plan_id), execs = SUM(rs.count_executions),
           total_dur_s = CAST(SUM(rs.avg_duration * rs.count_executions) / 1000000.0 AS decimal(19,1)),
           avg_dur_ms = CAST(SUM(rs.avg_duration * rs.count_executions) / NULLIF(SUM(rs.count_executions), 0) / 1000.0 AS decimal(19,1)),
           max_dur_s = CAST(MAX(rs.max_duration) / 1000000.0 AS decimal(19,1)),
           total_cpu_s = CAST(SUM(rs.avg_cpu_time * rs.count_executions) / 1000000.0 AS decimal(19,1)),
           total_reads = CAST(SUM(rs.avg_logical_io_reads * rs.count_executions) AS bigint),
           total_writes = CAST(SUM(rs.avg_logical_io_writes * rs.count_executions) AS bigint),
           aborted = SUM(CASE WHEN rs.execution_type <> 0 THEN rs.count_executions ELSE 0 END)
    FROM sys.query_store_plan AS p
    JOIN sys.query_store_runtime_stats AS rs ON rs.plan_id = p.plan_id
    JOIN sys.query_store_runtime_stats_interval AS i ON i.runtime_stats_interval_id = rs.runtime_stats_interval_id
    WHERE i.start_time >= @f AND i.start_time < @t
    GROUP BY p.query_id ORDER BY SUM(rs.avg_duration * rs.count_executions) DESC
) AS x JOIN sys.query_store_query AS q ON q.query_id = x.query_id JOIN sys.query_store_query_text AS qt ON qt.query_text_id = q.query_text_id');
INSERT #sec (name, in_app, q) VALUES (N'qs_top_queries_prev_week', 1, N'SELECT x.*, obj = OBJECT_NAME(q.object_id), txt = LEFT(qt.query_sql_text, 250) FROM (
    SELECT TOP (40) p.query_id, plans = COUNT(DISTINCT p.plan_id), execs = SUM(rs.count_executions),
           total_dur_s = CAST(SUM(rs.avg_duration * rs.count_executions) / 1000000.0 AS decimal(19,1)),
           avg_dur_ms = CAST(SUM(rs.avg_duration * rs.count_executions) / NULLIF(SUM(rs.count_executions), 0) / 1000.0 AS decimal(19,1)),
           max_dur_s = CAST(MAX(rs.max_duration) / 1000000.0 AS decimal(19,1)),
           total_cpu_s = CAST(SUM(rs.avg_cpu_time * rs.count_executions) / 1000000.0 AS decimal(19,1)),
           total_reads = CAST(SUM(rs.avg_logical_io_reads * rs.count_executions) AS bigint),
           total_writes = CAST(SUM(rs.avg_logical_io_writes * rs.count_executions) AS bigint),
           aborted = SUM(CASE WHEN rs.execution_type <> 0 THEN rs.count_executions ELSE 0 END)
    FROM sys.query_store_plan AS p
    JOIN sys.query_store_runtime_stats AS rs ON rs.plan_id = p.plan_id
    JOIN sys.query_store_runtime_stats_interval AS i ON i.runtime_stats_interval_id = rs.runtime_stats_interval_id
    WHERE i.start_time >= @pf AND i.start_time < @pt
    GROUP BY p.query_id ORDER BY SUM(rs.avg_duration * rs.count_executions) DESC
) AS x JOIN sys.query_store_query AS q ON q.query_id = x.query_id JOIN sys.query_store_query_text AS qt ON qt.query_text_id = q.query_text_id');
INSERT #sec (name, in_app, q) VALUES (N'proc_stats_cache', 1, N'SELECT name = OBJECT_NAME(ps.object_id), ps.cached_time, ps.last_execution_time, ps.execution_count,
       avg_elapsed_s = ps.total_elapsed_time / NULLIF(ps.execution_count, 0) / 1000000, max_elapsed_s = ps.max_elapsed_time / 1000000, last_elapsed_s = ps.last_elapsed_time / 1000000,
       avg_cpu_s = ps.total_worker_time / NULLIF(ps.execution_count, 0) / 1000000, avg_reads = ps.total_logical_reads / NULLIF(ps.execution_count, 0)
FROM sys.dm_exec_procedure_stats AS ps WHERE ps.database_id = DB_ID() AND (ps.object_id = OBJECT_ID(@proc) OR OBJECT_NAME(ps.object_id) LIKE @tl)');
INSERT #sec (name, in_app, q) VALUES (N'proc_definition', 1, N'SELECT name = @proc, modify_date = (SELECT modify_date FROM sys.objects WHERE object_id = OBJECT_ID(@proc)), definition = OBJECT_DEFINITION(OBJECT_ID(@proc))');
INSERT #sec (name, in_app, q) VALUES (N'modules_using_applock', 1, N'SELECT TOP (100) name = OBJECT_SCHEMA_NAME(m.object_id) + N''.'' + OBJECT_NAME(m.object_id), o.type_desc, o.modify_date
FROM sys.sql_modules AS m JOIN sys.objects AS o ON o.object_id = m.object_id
WHERE m.definition LIKE N''%sp[_]getapplock%'' OR m.definition LIKE N''%'' + PARSENAME(@proc, 1) + N''%''');
INSERT #sec (name, in_app, q) VALUES (N'load_tables', 1, N'SELECT tbl = o.name, idx = i.name, i.type_desc, i.fill_factor, i.is_unique, rows = SUM(CASE WHEN ps.index_id = i.index_id THEN ps.row_count END),
       reserved_mb = SUM(ps.reserved_page_count) / 128,
       cols = (SELECT STRING_AGG(CAST(c.name + CASE WHEN ic.is_included_column = 1 THEN N'' (inc)'' ELSE N'''' END AS nvarchar(max)), N'', '') WITHIN GROUP (ORDER BY ic.is_included_column, ic.key_ordinal)
               FROM sys.index_columns AS ic JOIN sys.columns AS c ON c.object_id = ic.object_id AND c.column_id = ic.column_id WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id)
FROM sys.objects AS o JOIN sys.indexes AS i ON i.object_id = o.object_id
JOIN sys.dm_db_partition_stats AS ps ON ps.object_id = i.object_id AND ps.index_id = i.index_id
WHERE o.type = ''U'' AND o.name LIKE @tl
GROUP BY o.name, i.name, i.type_desc, i.fill_factor, i.is_unique, i.object_id, i.index_id');
INSERT #sec (name, in_app, q) VALUES (N'load_table_stats', 1, N'SELECT TOP (600) tbl = o.name, stat = s.name, sp.last_updated, sp.rows, sp.rows_sampled, sp.modification_counter
FROM sys.objects AS o JOIN sys.stats AS s ON s.object_id = o.object_id
CROSS APPLY sys.dm_db_stats_properties(o.object_id, s.stats_id) AS sp
WHERE o.type = ''U'' AND o.name LIKE @tl');
INSERT #sec (name, in_app, q) VALUES (N'load_table_triggers', 1, N'SELECT tbl = OBJECT_NAME(t.parent_id), t.name, t.is_disabled, t.is_instead_of_trigger FROM sys.triggers AS t WHERE OBJECT_NAME(t.parent_id) LIKE @tl');

IF @IncludeProcText = 0 DELETE FROM #sec WHERE name = N'proc_definition';

DECLARE @id int, @in_app bit, @q nvarchar(max), @sql nvarchar(max), @j nvarchar(max), @t0 datetime2(3);
DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT id, in_app, q FROM #sec ORDER BY id;
OPEN c;
FETCH NEXT FROM c INTO @id, @in_app, @q;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @j = NULL; SET @t0 = SYSUTCDATETIME();
    SET @sql = CASE WHEN @in_app = 1 THEN N'USE ' + QUOTENAME(@AppDb) + N'; ' ELSE N'' END
             + N'SET @j = (' + REPLACE(@q, N'{StageDb}', QUOTENAME(@StageDb)) + N' FOR JSON PATH, INCLUDE_NULL_VALUES);';
    BEGIN TRY
        EXEC sys.sp_executesql @sql,
             N'@f datetime2(0), @t datetime2(0), @pf datetime2(0), @pt datetime2(0), @proc nvarchar(300), @appdb sysname, @stagedb sysname, @tl nvarchar(200), @j nvarchar(max) OUTPUT',
             @f = @f, @t = @t, @pf = @pf, @pt = @pt, @proc = @Proc, @appdb = @AppDb, @stagedb = @StageDb, @tl = @TableLike, @j = @j OUTPUT;
        UPDATE #sec SET j = @j, ms = DATEDIFF(MILLISECOND, @t0, SYSUTCDATETIME()) WHERE id = @id;
    END TRY
    BEGIN CATCH
        UPDATE #sec SET err = LEFT(CONCAT(N'Msg ', ERROR_NUMBER(), N' line ', ERROR_LINE(), N': ', ERROR_MESSAGE()), 2000),
                        ms = DATEDIFF(MILLISECOND, @t0, SYSUTCDATETIME()) WHERE id = @id;
    END CATCH;
    FETCH NEXT FROM c INTO @id, @in_app, @q;
END;
CLOSE c; DEALLOCATE c;

DECLARE @doc nvarchar(max);
SELECT @doc = N'{' + STRING_AGG(CAST(N'"' + name + N'":' + ISNULL(j, N'[]') AS nvarchar(max)), N',') WITHIN GROUP (ORDER BY id)
            + N',"_sections":' + (SELECT name, rows_kb = DATALENGTH(j) / 2048, ms, err FROM #sec ORDER BY id FOR JSON PATH, INCLUDE_NULL_VALUES)
            + N'}'
FROM #sec;

/* progress / errors in the Messages tab */
DECLARE @msg nvarchar(max) = (SELECT STRING_AGG(CAST(CONCAT(name, N': ', ISNULL(N'ERROR ' + err, CONCAT(DATALENGTH(j) / 2048, N' KB, ', ms, N' ms'))) AS nvarchar(max)), NCHAR(13) + NCHAR(10)) WITHIN GROUP (ORDER BY id) FROM #sec);
PRINT @msg;
PRINT CONCAT(N'Total size: ', DATALENGTH(@doc) / 2048, N' KB');

BEGIN TRY
    SELECT blocking_data = CAST(N'<?json ' + REPLACE(@doc, N'?>', N'? >') + N' ?>' AS xml);
END TRY
BEGIN CATCH
    /* fallback: plain text in 30000-character rows (Results to Grid, then Save Results As... CSV) */
    PRINT N'XML wrapper failed (' + ERROR_MESSAGE() + N') - returning text chunks instead.';
    ;WITH n AS (SELECT TOP (CAST(LEN(@doc) / 30000 + 1 AS int)) rn = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b)
    SELECT chunk_no = rn, chunk = SUBSTRING(@doc, (rn - 1) * 30000 + 1, 30000) FROM n ORDER BY rn;
END CATCH;
DROP TABLE #sec;
