/* =====================================================================================
   Blocking investigation - data pull PART 2             (READ-ONLY)
   Reads OPS.mon history, Query Store of the application database, msdb job info and
   a few DMVs. Creates no permanent objects, changes nothing, sends no mail.
   Run it when part 1 is cut at 2 MB by SSMS (XML data limit): this part is small and
   carries the Query Store details plus Availability Group and database settings.
   Output: ONE result set with ONE XML cell. Save it the same way as part 1.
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

INSERT #sec (name, in_app, q) VALUES (N'ag_replicas', 0, N'SELECT ag = g.name, r.replica_server_name, r.availability_mode_desc, r.failover_mode_desc, r.seeding_mode_desc, r.create_date, r.modify_date,
       s.role_desc, s.connected_state_desc, s.synchronization_health_desc, s.last_connect_error_description
FROM sys.availability_replicas AS r JOIN sys.availability_groups AS g ON g.group_id = r.group_id
LEFT JOIN sys.dm_hadr_availability_replica_states AS s ON s.replica_id = r.replica_id');
INSERT #sec (name, in_app, q) VALUES (N'ag_databases', 0, N'SELECT db = DB_NAME(d.database_id), d.is_local, d.is_primary_replica, d.synchronization_state_desc, d.synchronization_health_desc,
       d.log_send_queue_size, d.log_send_rate, d.redo_queue_size, d.redo_rate, d.last_hardened_time, d.last_commit_time, d.secondary_lag_seconds, d.suspend_reason_desc
FROM sys.dm_hadr_database_replica_states AS d');
INSERT #sec (name, in_app, q) VALUES (N'mirroring', 0, N'SELECT db = DB_NAME(database_id), mirroring_state_desc, mirroring_role_desc, mirroring_safety_level_desc FROM sys.database_mirroring WHERE mirroring_guid IS NOT NULL');
INSERT #sec (name, in_app, q) VALUES (N'db_settings', 0, N'SELECT name, create_date, target_recovery_time_in_seconds, log_reuse_wait_desc, is_read_committed_snapshot_on, delayed_durability_desc, is_auto_update_stats_async_on,
       is_auto_update_stats_on, page_verify_option_desc, is_query_store_on, replica_id, is_accelerated_database_recovery_on
FROM sys.databases');
INSERT #sec (name, in_app, q) VALUES (N'db_files', 0, N'SELECT db = DB_NAME(mf.database_id), mf.name, mf.type_desc, size_gb = mf.size / 131072, growth = CASE WHEN mf.is_percent_growth = 1 THEN CONCAT(mf.growth, N'' %'') ELSE CONCAT(mf.growth / 128, N'' MB'') END,
       drive = LEFT(mf.physical_name, 3)
FROM sys.master_files AS mf WHERE DB_NAME(mf.database_id) IN (@appdb, @stagedb, N''tempdb'')');
INSERT #sec (name, in_app, q) VALUES (N'log_stats', 0, N'SELECT db = DB_NAME(d.database_id), ls.total_vlf_count, ls.active_vlf_count, log_gb = ls.total_log_size_mb / 1024, active_gb = ls.active_log_size_mb / 1024, ls.log_truncation_holdup_reason, ls.log_backup_time
FROM sys.databases AS d CROSS APPLY sys.dm_db_log_stats(d.database_id) AS ls WHERE d.name IN (@appdb, @stagedb)');
INSERT #sec (name, in_app, q) VALUES (N'config_changes', 0, N'SELECT TOP (200) * FROM OPS.mon.DatabaseConfigBaseline');
INSERT #sec (name, in_app, q) VALUES (N'long_job_steps', 0, N'SELECT j.name, j.date_created, j.date_modified, s.step_id, s.step_name, s.database_name, command = LEFT(s.command, 3000)
FROM msdb.dbo.sysjobs AS j JOIN msdb.dbo.sysjobsteps AS s ON s.job_id = j.job_id
WHERE j.name IN (SELECT r.job_name FROM OPS.mon.AgentJobRun AS r WHERE r.run_start_utc >= @f AND r.run_start_utc < @t AND r.duration_s >= 600)');
INSERT #sec (name, in_app, q) VALUES (N'job_history_prev_week', 0, N'SELECT TOP (200) job_name, run_start_utc, duration_s, run_status FROM OPS.mon.AgentJobRun
WHERE run_start_utc >= @pf AND run_start_utc < @pt AND duration_s >= 600 AND job_name NOT LIKE N''MON - %'' ORDER BY run_start_utc');
INSERT #sec (name, in_app, q) VALUES (N'perf_prev_week', 0, N'SELECT bucket_utc = DATEADD(MINUTE, DATEDIFF(MINUTE, 0, sample_utc) / 30 * 30, 0), min_ple = MIN(ple_sec), batches = MAX(batch_requests_total) - MIN(batch_requests_total),
       max_conn = MAX(user_connections), total_mem_mb = MAX(total_mem_mb), vs_mb = MAX(tempdb_version_store_mb), n = COUNT(*)
FROM OPS.mon.PerfSample WHERE sample_utc >= @pf AND sample_utc < @pt
GROUP BY DATEADD(MINUTE, DATEDIFF(MINUTE, 0, sample_utc) / 30 * 30, 0)');
INSERT #sec (name, in_app, q) VALUES (N'waits_prev_week_logpath', 0, N'SELECT hr_utc = DATEADD(HOUR, DATEDIFF(HOUR, 0, snapshot_utc), 0), wait_type, wait_s = SUM(d_ms) / 1000, tasks = SUM(d_tasks) FROM (
    SELECT snapshot_utc, wait_type, d_ms = wait_ms - LAG(wait_ms) OVER (PARTITION BY wait_type ORDER BY snapshot_utc),
           d_tasks = waiting_tasks - LAG(waiting_tasks) OVER (PARTITION BY wait_type ORDER BY snapshot_utc)
    FROM OPS.mon.WaitStatsSnapshot
    WHERE snapshot_utc >= DATEADD(DAY, -22, @f) AND snapshot_utc < @t
      AND wait_type IN (N''HADR_SYNC_COMMIT'', N''WRITELOG'', N''LOGBUFFER'', N''BTREE_INSERT_FLOW_CONTROL'', N''PAGEIOLATCH_EX'', N''PAGEIOLATCH_SH'', N''IO_COMPLETION'', N''LCK_M_X'', N''LCK_M_SCH_S'', N''CXPACKET'')
) AS d WHERE d_ms > 0
GROUP BY DATEADD(HOUR, DATEDIFF(HOUR, 0, snapshot_utc), 0), wait_type HAVING SUM(d_ms) >= 60000');
INSERT #sec (name, in_app, q) VALUES (N'file_io_3_weeks_daily', 0, N'SELECT day_utc = CONVERT(date, snapshot_utc), db, type_desc, reads_k = SUM(d_r) / 1000, writes_k = SUM(d_w) / 1000, read_gb = SUM(d_br) / 1073741824, write_gb = SUM(d_bw) / 1073741824,
       read_ms = CASE WHEN SUM(d_r) > 0 THEN SUM(d_sr) / SUM(d_r) END, write_ms = CASE WHEN SUM(d_w) > 0 THEN SUM(d_sw) / SUM(d_w) END
FROM (
    SELECT snapshot_utc, db = ISNULL(database_name, CAST(database_id AS nvarchar(20))), type_desc,
           d_r = num_reads - LAG(num_reads) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc),
           d_w = num_writes - LAG(num_writes) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc),
           d_sr = io_stall_read_ms - LAG(io_stall_read_ms) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc),
           d_sw = io_stall_write_ms - LAG(io_stall_write_ms) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc),
           d_br = bytes_read - LAG(bytes_read) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc),
           d_bw = bytes_written - LAG(bytes_written) OVER (PARTITION BY database_id, file_id ORDER BY snapshot_utc)
    FROM OPS.mon.FileStatsSnapshot WHERE snapshot_utc >= DATEADD(DAY, -22, @f) AND snapshot_utc < @t AND database_name IN (@appdb, @stagedb, N''tempdb'')
) AS d WHERE d_r >= 0 AND d_w >= 0
GROUP BY CONVERT(date, snapshot_utc), db, type_desc');
INSERT #sec (name, in_app, q) VALUES (N'qs_proc_waits', 1, N'SELECT wk = CASE WHEN i.start_time >= @f THEN ''this'' ELSE ''prev'' END, p.query_id, cat = ws.wait_category_desc,
       wait_s = CAST(SUM(ws.total_query_wait_time_ms) / 1000.0 AS decimal(19,1))
FROM sys.query_store_wait_stats AS ws
JOIN sys.query_store_plan AS p ON p.plan_id = ws.plan_id
JOIN sys.query_store_query AS q ON q.query_id = p.query_id
JOIN sys.query_store_runtime_stats_interval AS i ON i.runtime_stats_interval_id = ws.runtime_stats_interval_id
WHERE ((i.start_time >= @f AND i.start_time < @t) OR (i.start_time >= @pf AND i.start_time < @pt)) AND q.object_id = OBJECT_ID(@proc)
GROUP BY CASE WHEN i.start_time >= @f THEN ''this'' ELSE ''prev'' END, p.query_id, ws.wait_category_desc
HAVING SUM(ws.total_query_wait_time_ms) >= 1000');
INSERT #sec (name, in_app, q) VALUES (N'qs_proc_texts', 1, N'SELECT q.query_id, q.query_hash, param = q.query_parameterization_type_desc, txt = LEFT(qt.query_sql_text, 450)
FROM sys.query_store_query AS q JOIN sys.query_store_query_text AS qt ON qt.query_text_id = q.query_text_id
WHERE q.object_id = OBJECT_ID(@proc)');
INSERT #sec (name, in_app, q) VALUES (N'load_tables', 1, N'SELECT tbl = o.name, idx = i.name, i.type_desc, i.fill_factor, i.is_unique, seq_key = MAX(CAST(i.optimize_for_sequential_key AS int)), compression = MAX(pt.data_compression_desc), rows = SUM(CASE WHEN ps.index_id = i.index_id THEN ps.row_count END),
       reserved_mb = SUM(ps.reserved_page_count) / 128,
       cols = (SELECT STRING_AGG(CAST(c.name + CASE WHEN ic.is_included_column = 1 THEN N'' (inc)'' ELSE N'''' END AS nvarchar(max)), N'', '') WITHIN GROUP (ORDER BY ic.is_included_column, ic.key_ordinal)
               FROM sys.index_columns AS ic JOIN sys.columns AS c ON c.object_id = ic.object_id AND c.column_id = ic.column_id WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id)
FROM sys.objects AS o JOIN sys.indexes AS i ON i.object_id = o.object_id
JOIN sys.dm_db_partition_stats AS ps ON ps.object_id = i.object_id AND ps.index_id = i.index_id
JOIN sys.partitions AS pt ON pt.partition_id = ps.partition_id
WHERE o.type = ''U'' AND o.name LIKE @tl
GROUP BY o.name, i.name, i.type_desc, i.fill_factor, i.is_unique, seq_key = MAX(CAST(i.optimize_for_sequential_key AS int)), compression = MAX(pt.data_compression_desc), i.object_id, i.index_id');
INSERT #sec (name, in_app, q) VALUES (N'load_table_stats', 1, N'SELECT TOP (600) tbl = o.name, stat = s.name, sp.last_updated, sp.rows, sp.rows_sampled, sp.modification_counter
FROM sys.objects AS o JOIN sys.stats AS s ON s.object_id = o.object_id
CROSS APPLY sys.dm_db_stats_properties(o.object_id, s.stats_id) AS sp
WHERE o.type = ''U'' AND o.name LIKE @tl');
INSERT #sec (name, in_app, q) VALUES (N'load_table_triggers', 1, N'SELECT tbl = OBJECT_NAME(t.parent_id), t.name, t.is_disabled, t.is_instead_of_trigger FROM sys.triggers AS t WHERE OBJECT_NAME(t.parent_id) LIKE @tl');
INSERT #sec (name, in_app, q) VALUES (N'proc_stats_cache', 1, N'SELECT name = OBJECT_NAME(ps.object_id), ps.cached_time, ps.last_execution_time, ps.execution_count,
       avg_elapsed_s = ps.total_elapsed_time / NULLIF(ps.execution_count, 0) / 1000000, max_elapsed_s = ps.max_elapsed_time / 1000000, last_elapsed_s = ps.last_elapsed_time / 1000000,
       avg_cpu_s = ps.total_worker_time / NULLIF(ps.execution_count, 0) / 1000000, avg_reads = ps.total_logical_reads / NULLIF(ps.execution_count, 0)
FROM sys.dm_exec_procedure_stats AS ps WHERE ps.database_id = DB_ID() AND (ps.object_id = OBJECT_ID(@proc) OR OBJECT_NAME(ps.object_id) LIKE @tl)');
INSERT #sec (name, in_app, q) VALUES (N'modules_using_applock', 1, N'SELECT TOP (100) name = OBJECT_SCHEMA_NAME(m.object_id) + N''.'' + OBJECT_NAME(m.object_id), o.type_desc, o.modify_date
FROM sys.sql_modules AS m JOIN sys.objects AS o ON o.object_id = m.object_id
WHERE m.definition LIKE N''%sp[_]getapplock%'' OR m.definition LIKE N''%'' + PARSENAME(@proc, 1) + N''%''');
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
INSERT #sec (name, in_app, q) VALUES (N'stage_tables', 0, N'SELECT tbl = o.name, idx = i.name, i.type_desc, i.fill_factor, seq_key = i.optimize_for_sequential_key, rows = SUM(ps.row_count), reserved_mb = SUM(ps.reserved_page_count) / 128
FROM {StageDb}.sys.objects AS o JOIN {StageDb}.sys.indexes AS i ON i.object_id = o.object_id
JOIN {StageDb}.sys.dm_db_partition_stats AS ps ON ps.object_id = i.object_id AND ps.index_id = i.index_id
WHERE o.type = ''U'' AND o.name LIKE @tl
GROUP BY o.name, i.name, i.type_desc, i.fill_factor, i.optimize_for_sequential_key');
INSERT #sec (name, in_app, q) VALUES (N'qs_proc_by_hour', 1, N'SELECT TOP (1200) hr_utc = CAST(i.start_time AS datetime2(0)), q.query_id, p.plan_id, ex_type = rs.execution_type,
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
INSERT #sec (name, in_app, q) VALUES (N'proc_definition', 1, N'SELECT name = @proc, modify_date = (SELECT modify_date FROM sys.objects WHERE object_id = OBJECT_ID(@proc)), definition = OBJECT_DEFINITION(OBJECT_ID(@proc))');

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
