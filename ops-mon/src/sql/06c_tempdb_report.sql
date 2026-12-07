/* =============================================================================
   SECTION 12c  -  DAILY "tempdb check" EMAIL   [rev 5.10]
   Runs daily (tempdb_report_hours_local, default 08:00 local) for yesterday and mails ONLY when something
   needs attention (tempdb_report_mode = issues; 'always' = every day):
     tempdb nearly full, big version store, long transaction holding row versions, file growths,
     one session using a large share, slow tempdb disk, tempdb log filling.
   Every finding says what happened / why it matters / what to do; details only for those findings.
     EXEC OPS.mon.usp_SendTempdbReport @PreviewOnly = 1;                -- yesterday, html only
     EXEC OPS.mon.usp_SendTempdbReport @Date = '2026-10-20', @Force = 1; -- send even if healthy
   ============================================================================= */
USE [OPS];
GO

CREATE OR ALTER FUNCTION mon.fn_FmtMb(@mb decimal(19,2))
RETURNS nvarchar(30)
AS
BEGIN
    RETURN CASE WHEN @mb IS NULL THEN N'-'
                WHEN ABS(@mb) >= 1048576 THEN CONCAT(CONVERT(decimal(19,2), @mb / 1048576.0), N' TB')
                WHEN ABS(@mb) >= 1024 THEN CONCAT(CONVERT(decimal(19,2), @mb / 1024.0), N' GB')
                WHEN ABS(@mb) >= 10 THEN CONCAT(CONVERT(int, ROUND(@mb, 0)), N' MB')
                ELSE CONCAT(CONVERT(decimal(9,1), @mb), N' MB') END;
END;
GO

/* Relative change as a colored badge. @bad_up = 1: growth is bad (tempdb used, version store); 0 = neutral (blue). */
CREATE OR ALTER FUNCTION mon.fn_DeltaPill(@new decimal(19,2), @old decimal(19,2), @bad_up bit)
RETURNS nvarchar(max)
AS
BEGIN
    IF @new IS NULL OR @old IS NULL RETURN mon.fn_Pill(N'n/a', 'NA');
    IF @old = 0 AND @new = 0 RETURN mon.fn_Pill(N'0%', 'NA');
    IF @old = 0 RETURN mon.fn_Pill(N'new', CASE WHEN @bad_up = 1 THEN 'WARN' ELSE 'INFO' END);
    DECLARE @pct decimal(9,1) = (@new - @old) * 100.0 / @old;
    DECLARE @txt nvarchar(20) = CONCAT(CASE WHEN @pct > 0 THEN N'+' ELSE N'' END, CONVERT(int, ROUND(@pct, 0)), N'%');
    IF ABS(@pct) < 5 RETURN mon.fn_Pill(@txt, 'NA');
    IF @bad_up = 0 RETURN mon.fn_Pill(@txt, 'INFO');
    RETURN mon.fn_Pill(@txt, CASE WHEN @pct >= 50 THEN 'CRIT' WHEN @pct >= 20 THEN 'WARN' WHEN @pct <= -20 THEN 'OK' ELSE 'NA' END);
END;
GO

/* Horizontal bar (0-100 %) that renders in Outlook: a two-cell table. */
CREATE OR ALTER FUNCTION mon.fn_Bar(@pct int, @color varchar(7), @label nvarchar(40))
RETURNS nvarchar(max)
AS
BEGIN
    IF @pct IS NULL SET @pct = 0;
    IF @pct < 0 SET @pct = 0;
    IF @pct > 100 SET @pct = 100;
    DECLARE @w int = CASE WHEN @pct = 0 THEN 1 ELSE @pct END;
    RETURN CONCAT(CONVERT(nvarchar(max), N'<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse"><tr>'),
                  N'<td width="', @w, N'%" bgcolor="', @color, N'" style="background:', @color, N';height:12px;line-height:12px;font-size:1px">&nbsp;</td>',
                  N'<td width="', 100 - @w, N'%" style="font-size:11px;padding-left:6px;white-space:nowrap;color:#374151">', mon.fn_HtmlEncode(@label), N'</td>',
                  N'</tr></table>');
END;
GO

CREATE OR ALTER PROCEDURE mon.usp_SendTempdbReport
    @Date        date = NULL,          /* local day to report; default yesterday */
    @PreviewOnly bit  = 0,
    @Force       bit  = 0              /* 1 = send even when nothing needs attention */
AS
BEGIN
    /* [5.10] "tempdb check": one short mail, only when yesterday had something that needs attention
       (tempdb_report_mode = issues). Each finding says what happened, why it matters and what to do;
       details are shown only for the findings that need them. No baselines, no before/after RCSI. */
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;

    DECLARE @now datetime2(0) = SYSUTCDATETIME(), @started datetime2(3) = SYSUTCDATETIME();
    DECLARE @profile sysname = mon.fn_Setting('mail_profile'),
            @recipients nvarchar(4000) = COALESCE(NULLIF(mon.fn_Setting('tempdb_report_recipients'), N''), mon.fn_Setting('report_recipients')),
            @server nvarchar(128) = ISNULL(mon.fn_Setting('server_label'), @@SERVERNAME),
            @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time'),
            @tzl nvarchar(20) = ISNULL(mon.fn_Setting('display_time_zone_label'), N'ET'),
            @mode nvarchar(20) = LOWER(ISNULL(NULLIF(LTRIM(RTRIM(mon.fn_Setting('tempdb_report_mode'))), N''), N'issues')),
            @used_warn int = ISNULL(mon.fn_SettingInt('tempdb_used_warn_pct'), 80),
            @vs_warn int = ISNULL(mon.fn_SettingInt('tempdb_vs_warn_pct'), 50),
            @vs_crit int = ISNULL(mon.fn_SettingInt('tempdb_vs_crit_pct'), 75),
            @tr_warn int = ISNULL(mon.fn_SettingInt('vs_tran_warn_minutes'), 30),
            @tr_crit int = ISNULL(mon.fn_SettingInt('vs_tran_crit_minutes'), 120),
            @lat_warn int = ISNULL(mon.fn_SettingInt('tempdb_latency_warn_ms'), 20),
            @sess_warn int = ISNULL(mon.fn_SettingInt('tempdb_session_warn_pct'), 50),
            @log_warn int = ISNULL(mon.fn_SettingInt('log_used_warn_pct'), 80);
    DECLARE @local_now datetime2(0) = mon.fn_UtcToLocal(@now, @tz);
    IF @Date IS NULL SET @Date = DATEADD(DAY, -1, CONVERT(date, @local_now));

    IF @Force = 0 AND @PreviewOnly = 0 AND ISNULL(mon.fn_SettingInt('tempdb_report_enabled'), 1) = 0 RETURN;

    DECLARE @d0 datetime2(0) = CONVERT(datetime2(0), (CONVERT(datetime2(0), @Date) AT TIME ZONE @tz) AT TIME ZONE 'UTC'),
            @d1 datetime2(0) = CONVERT(datetime2(0), (CONVERT(datetime2(0), DATEADD(DAY, 1, @Date)) AT TIME ZONE @tz) AT TIME ZONE 'UTC');

    BEGIN TRY EXEC mon.usp_SnapshotTempdbDaily; END TRY BEGIN CATCH END CATCH;
    IF NOT EXISTS (SELECT 1 FROM mon.TempdbDaily WHERE report_date = @Date)
       AND EXISTS (SELECT 1 FROM mon.TempdbSample WHERE sample_utc >= @d0 AND sample_utc < @d1)
    BEGIN
        BEGIN TRY EXEC mon.usp_SnapshotTempdbDaily @Date = @Date; END TRY BEGIN CATCH END CATCH;
    END;

    DECLARE @samples int, @size decimal(19,2), @used decimal(19,2), @vs decimal(19,2), @tran int, @growth int,
            @top decimal(19,2), @log decimal(9,2), @rd_ms decimal(9,2), @wr_ms decimal(9,2);
    SELECT @samples = samples, @size = size_max_mb, @used = used_max_mb, @vs = vs_max_mb, @tran = vs_tran_max_s,
           @growth = growth_events, @top = top_session_max_mb, @log = log_used_max_pct,
           @rd_ms = io_read_ms_avg, @wr_ms = io_write_ms_avg
    FROM mon.TempdbDaily WHERE report_date = @Date;

    IF ISNULL(@samples, 0) = 0
    BEGIN
        IF @PreviewOnly = 1
            SELECT CONCAT(N'[', @server, N'] tempdb check ', CONVERT(nvarchar(10), @Date, 120), N' | no samples') AS subject, N'' AS html_body, 0 AS body_kb;
        ELSE
            INSERT mon.Notification(notification_type, created_utc, report_date_local, change_count)
            VALUES ('TEMPDB_SKIPPED', @now, @Date, 0);
        RETURN;
    END;

    DECLARE @used_pct int = CONVERT(int, @used * 100.0 / NULLIF(@size, 0)),
            @vs_pct int   = CONVERT(int, @vs * 100.0 / NULLIF(@size, 0)),
            @top_pct int  = CONVERT(int, @top * 100.0 / NULLIF(@size, 0)),
            @lat decimal(9,1) = (SELECT MAX(x) FROM (VALUES (@rd_ms), (@wr_ms)) AS v(x)),
            @growth_mb decimal(19,2) = (SELECT SUM(growth_mb) FROM mon.TempdbGrowthEvent WHERE event_utc >= @d0 AND event_utc < @d1);

    /* longest versioning transaction of the day: who */
    DECLARE @tran_who nvarchar(400) = (
        SELECT TOP (1) CONCAT(N'session ', s.vs_longest_session_id, N' (', ISNULL(s.vs_longest_login, N'?'), N') in ', ISNULL(s.vs_longest_database, N'?'),
                              N', seen ', mon.fn_FmtLocal(s.sample_utc, @tz), N' ', @tzl)
        FROM mon.TempdbSample AS s WHERE s.sample_utc >= @d0 AND s.sample_utc < @d1 AND s.vs_longest_tran_s IS NOT NULL
        ORDER BY s.vs_longest_tran_s DESC);

    /* ---------------- findings ---------------- */
    CREATE TABLE #F (sort int PRIMARY KEY, code varchar(10), lvl varchar(4), short nvarchar(200), what nvarchar(1000), why nvarchar(1000), todo nvarchar(1000));

    IF @used_pct >= @used_warn
        INSERT #F VALUES (10, 'FULL', CASE WHEN @used_pct >= 95 THEN 'CRIT' ELSE 'WARN' END,
            CONCAT(N'tempdb ', @used_pct, N'% full'),
            CONCAT(N'tempdb was nearly full: at the peak ', mon.fn_FmtMb(@used), N' of ', mon.fn_FmtMb(@size), N' were in use (', @used_pct, N'%).'),
            N'When tempdb is full, queries that sort, hash, use #temp tables or row versions fail (error 1105 / 3958 / 9002).',
            N'See "Who used tempdb" below and tune the top statement (missing index, huge sort or hash, big #temp table), or give tempdb more space.');

    IF @vs_pct >= @vs_warn
        INSERT #F VALUES (20, 'VS', CASE WHEN @vs_pct >= @vs_crit THEN 'CRIT' ELSE 'WARN' END,
            CONCAT(N'row versions ', @vs_pct, N'% of tempdb'),
            CONCAT(N'Row versions (RCSI / snapshot isolation) took ', mon.fn_FmtMb(@vs), N' = ', @vs_pct, N'% of tempdb at the peak.'),
            N'With RCSI every UPDATE / DELETE keeps the old row in tempdb until the OLDEST open transaction ends. They are cleaned up automatically - unless a transaction stays open.',
            N'Check the longest transaction (next line) and the tables that produce the versions (below).');

    IF @tran >= @tr_warn * 60
        INSERT #F VALUES (30, 'TRAN', CASE WHEN @tran >= @tr_crit * 60 THEN 'CRIT' ELSE 'WARN' END,
            CONCAT(N'transaction open ', mon.fn_Duration(@tran)),
            CONCAT(N'A transaction stayed open for ', mon.fn_Duration(@tran), N' while row versioning was on', CASE WHEN @tran_who IS NOT NULL THEN CONCAT(N': ', @tran_who) END, N'.'),
            N'While it is open, no row version newer than its start can be removed, so tempdb keeps growing behind it.',
            N'Ask the application owner to commit sooner. "implicit_transaction" from a JDBC / ODBC driver usually means autocommit is off and the code never commits. The real-time "Open transaction" alert names the session.');

    IF @growth >= 1
        INSERT #F VALUES (40, 'GROWTH', 'WARN',
            CONCAT(N'tempdb grew ', @growth, N'x'),
            CONCAT(N'tempdb files had to grow ', @growth, N' time(s)', CASE WHEN @growth_mb > 0 THEN CONCAT(N' (+', mon.fn_FmtMb(@growth_mb), N')') END, N'.'),
            N'Growth means the pre-sized space ran out. Each growth pauses the queries that need space, and the extra size is lost at the next restart / failover.',
            N'Pre-size the tempdb files to at least the peak shown below, or reduce what filled it.');

    IF @top_pct >= @sess_warn
        INSERT #F VALUES (50, 'SESSION', 'WARN',
            CONCAT(N'one session used ', mon.fn_FmtMb(@top)),
            CONCAT(N'One session alone used ', mon.fn_FmtMb(@top), N' (', @top_pct, N'% of tempdb).'),
            N'A single big sort / hash spill or #temp table can fill tempdb for everybody.',
            N'The statement is listed under "Who used tempdb" below.');

    IF @lat >= @lat_warn
        INSERT #F VALUES (60, 'LATENCY', 'WARN',
            CONCAT(N'tempdb disk ', CONVERT(int, @lat), N' ms'),
            CONCAT(N'tempdb storage was slow: average read ', ISNULL(CONVERT(nvarchar(20), @rd_ms), N'-'), N' ms, write ', ISNULL(CONVERT(nvarchar(20), @wr_ms), N'-'), N' ms per I/O (healthy: under ', @lat_warn, N' ms).'),
            N'Everything that spills to tempdb (sorts, hashes, #temp tables, row versions) runs at disk speed.',
            N'Check RDS CloudWatch Read/WriteLatency, DiskQueueDepth and the volume IOPS / throughput limit; on instance classes with local NVMe storage tempdb can live there.');

    IF @log >= @log_warn
        INSERT #F VALUES (70, 'LOG', 'WARN',
            CONCAT(N'tempdb log ', CONVERT(int, @log), N'% full'),
            CONCAT(N'The tempdb transaction log was ', CONVERT(int, @log), N'% full at the peak.'),
            N'A long transaction that uses #temp tables keeps the tempdb log from being reused; when it is full tempdb work fails (9002).',
            N'Look for the long transaction above / in the open transaction alerts.');

    DECLARE @n int = (SELECT COUNT(*) FROM #F);
    IF @n = 0 AND @mode <> N'always' AND @Force = 0 AND @PreviewOnly = 0
    BEGIN
        INSERT mon.Notification(notification_type, created_utc, report_date_local, change_count)
        VALUES ('TEMPDB_SKIPPED', @now, @Date, 0);              /* healthy day: no mail */
        RETURN;
    END;

    DECLARE @level varchar(4) = CASE WHEN EXISTS (SELECT 1 FROM #F WHERE lvl = 'CRIT') THEN 'CRIT' WHEN @n > 0 THEN 'WARN' ELSE 'OK' END;
    DECLARE @color varchar(7) = CASE @level WHEN 'CRIT' THEN '#DC2626' WHEN 'WARN' THEN '#D97706' ELSE '#15803D' END;

    /* 1. what needs attention */
    /* [5.11.1] FOR XML PATH, not "SELECT @v = @v + ... ORDER BY <expression>": that form may keep only ONE row */
    DECLARE @f_rows nvarchar(max) = ISNULL((
        SELECT CONCAT(N'<tr>',
            mon.fn_Td(mon.fn_Pill(CASE f.lvl WHEN 'CRIT' THEN N'CRITICAL' ELSE N'WARNING' END, f.lvl), f.lvl),
            mon.fn_Td(CONCAT(N'<b>', mon.fn_HtmlEncode(f.what), N'</b>'), NULL),
            mon.fn_Td(mon.fn_HtmlEncode(f.why), NULL),
            mon.fn_Td(mon.fn_HtmlEncode(f.todo), NULL),
            N'</tr>')
        FROM #F AS f ORDER BY CASE f.lvl WHEN 'CRIT' THEN 0 ELSE 1 END, f.sort
        FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), N'');
    IF @f_rows = N'' SET @f_rows = mon.fn_EmptyRow(4, N'Nothing needs attention - tempdb was healthy all day.');

    /* 2. the day at a glance: peak value vs limit */
    DECLARE @g_rows nvarchar(max) = N'';
    SELECT @g_rows = @g_rows + CONCAT(N'<tr>',
        mon.fn_Td(mon.fn_HtmlEncode(g.metric), NULL),
        mon.fn_Td(mon.fn_Nw(CONCAT(N'<b>', g.val, N'</b>')), f.lvl),
        mon.fn_Td(mon.fn_Small(mon.fn_HtmlEncode(g.lim)), NULL),
        mon.fn_Td(mon.fn_Pill(CASE f.lvl WHEN 'CRIT' THEN N'CRITICAL' WHEN 'WARN' THEN N'CHECK' ELSE N'OK' END, ISNULL(f.lvl, 'OK')), NULL),
        N'</tr>')
    FROM (VALUES
        (1, 'FULL',    N'tempdb used (peak)', CONCAT(mon.fn_FmtMb(@used), N' of ', mon.fn_FmtMb(@size), N' (', ISNULL(@used_pct, 0), N'%)'), CONCAT(N'warn at ', @used_warn, N'%')),
        (2, 'VS',      N'Row versions (peak)', CONCAT(mon.fn_FmtMb(@vs), N' (', ISNULL(@vs_pct, 0), N'% of tempdb)'), CONCAT(N'warn at ', @vs_warn, N'%')),
        (3, 'TRAN',    N'Longest open transaction with row versioning', ISNULL(mon.fn_Duration(@tran), N'-'), CONCAT(N'warn at ', @tr_warn, N' min')),
        (4, 'SESSION', N'Biggest single session', CONCAT(mon.fn_FmtMb(@top), N' (', ISNULL(@top_pct, 0), N'%)'), CONCAT(N'warn at ', @sess_warn, N'% of tempdb')),
        (5, 'GROWTH',  N'tempdb file growths', CONVERT(nvarchar(20), ISNULL(@growth, 0)), N'should be 0 (pre-sized)'),
        (6, 'LATENCY', N'tempdb disk latency (avg read / write)', CONCAT(ISNULL(CONVERT(nvarchar(20), @rd_ms), N'-'), N' / ', ISNULL(CONVERT(nvarchar(20), @wr_ms), N'-'), N' ms'), CONCAT(N'warn at ', @lat_warn, N' ms')),
        (7, 'LOG',     N'tempdb log used (peak)', CONCAT(ISNULL(CONVERT(nvarchar(20), CONVERT(int, @log)), N'-'), N'%'), CONCAT(N'warn at ', @log_warn, N'%'))
    ) AS g(sort, code, metric, val, lim)
    LEFT JOIN #F AS f ON f.code = g.code
    ORDER BY g.sort;

    DECLARE @body nvarchar(max) = CONCAT(
        mon.fn_Section(N'What needs attention', N'Each line: what happened, why it matters, what to do.',
                       N'Level|What happened|Why it matters|What to do', @f_rows),
        mon.fn_Section(CONCAT(N'The day at a glance - ', CONVERT(nvarchar(10), @Date, 120)),
                       CONCAT(N'Peak values of the day (', @samples, N' samples every ', ISNULL(mon.fn_SettingInt('collect_interval_minutes'), 5), N' min).'),
                       N'What|Peak|Limit|Status', @g_rows));

    /* 3. details - only for the findings that need them */
    IF EXISTS (SELECT 1 FROM #F WHERE code IN ('VS', 'TRAN'))
    BEGIN
        DECLARE @vsdb_rows nvarchar(max) = N'';
        SELECT TOP (10) @vsdb_rows = @vsdb_rows + CONCAT(N'<tr>',
            mon.fn_Td(mon.fn_HtmlEncode(v.database_name), NULL),
            mon.fn_Td(mon.fn_Nw(CONCAT(N'<b>', mon.fn_FmtMb(v.vs_max), N'</b>')), NULL),
            mon.fn_Td(mon.fn_Nw(mon.fn_Duration(v.tran_max)), CASE WHEN v.tran_max >= @tr_crit * 60 THEN 'CRIT' WHEN v.tran_max >= @tr_warn * 60 THEN 'WARN' END),
            N'</tr>')
        FROM (SELECT database_name, MAX(reserved_mb) AS vs_max, MAX(longest_tran_s) AS tran_max
              FROM mon.TempdbVersionStoreDb WHERE sample_utc >= @d0 AND sample_utc < @d1 GROUP BY database_name) AS v
        WHERE v.vs_max > 0 OR v.tran_max > 0
        ORDER BY v.vs_max DESC;
        IF @vsdb_rows = N'' SET @vsdb_rows = mon.fn_EmptyRow(3, N'No per-database data for this day.');

        DECLARE @gen_rows nvarchar(max) = N'';
        SELECT TOP (10) @gen_rows = @gen_rows + CONCAT(N'<tr>',
            mon.fn_Td(mon.fn_HtmlEncode(g.database_name), NULL),
            mon.fn_Td(CONCAT(N'<code>', mon.fn_HtmlEncode(g.object_name), N'</code>'), NULL),
            mon.fn_Td(mon.fn_Nw(CONCAT(N'<b>', mon.fn_FmtMb(g.mx), N'</b>')), NULL),
            N'</tr>')
        FROM (SELECT database_name, object_name, MAX(version_mb) AS mx
              FROM mon.TempdbVersionGenerator WHERE sample_utc >= @d0 AND sample_utc < @d1
              GROUP BY database_name, object_name) AS g
        ORDER BY g.mx DESC;
        IF @gen_rows = N'' SET @gen_rows = mon.fn_EmptyRow(3, N'No table produced notable row versions on this day.');

        SET @body = CONCAT(@body,
            mon.fn_Section(N'Where the row versions came from', N'Per database: peak row versions and the longest open transaction.',
                           N'Database|Row versions (peak)|Longest transaction', @vsdb_rows),
            mon.fn_Section(N'Tables that changed the most rows', N'UPDATE / DELETE targets whose old rows filled the version store.',
                           N'Database|Table|Row versions (peak)', @gen_rows));
    END;

    IF EXISTS (SELECT 1 FROM #F WHERE code IN ('FULL', 'SESSION', 'GROWTH', 'LOG'))
    BEGIN
        DECLARE @top_rows nvarchar(max) = N'';
        SELECT TOP (10) @top_rows = @top_rows + CONCAT(N'<tr>',
            mon.fn_Td(CONCAT(mon.fn_HtmlEncode(ISNULL(c.login_name, N'?')), N'<br>', mon.fn_Small(CONCAT(mon.fn_HtmlEncode(ISNULL(c.host_name, N'')), N' &middot; ', mon.fn_HtmlEncode(LEFT(ISNULL(c.program_name, N''), 60))))), NULL),
            mon.fn_Td(mon.fn_HtmlEncode(ISNULL(c.database_name, N'')), NULL),
            mon.fn_Td(mon.fn_Nw(CONCAT(N'<b>', mon.fn_FmtMb(c.mx), N'</b>')), NULL),
            mon.fn_Td(mon.fn_Nw(mon.fn_FmtLocal(c.at_utc, @tz)), NULL),
            mon.fn_Td(CASE WHEN c.sql_text IS NULL THEN mon.fn_Small(N'(no statement captured)') ELSE CONCAT(N'<code>', mon.fn_OneLine(c.sql_text, 220), N'</code>') END, NULL),
            N'</tr>')
        FROM (SELECT login_name, host_name, program_name, database_name, query_hash,
                     MAX(total_mb) AS mx, MAX(sample_utc) AS at_utc, MAX(sql_text) AS sql_text
              FROM mon.TempdbTopConsumer WHERE sample_utc >= @d0 AND sample_utc < @d1
              GROUP BY login_name, host_name, program_name, database_name, query_hash) AS c
        ORDER BY c.mx DESC;
        IF @top_rows = N'' SET @top_rows = mon.fn_EmptyRow(5, N'No single session held a large amount of tempdb.');
        SET @body = CONCAT(@body,
            mon.fn_Section(N'Who used tempdb', N'Biggest tempdb users of the day (sorts, hashes, #temp tables), grouped by login / program / statement.',
                           N'Login / host / program|Database|tempdb (peak)|Last seen|Statement', @top_rows));
    END;

    IF EXISTS (SELECT 1 FROM #F WHERE code = 'GROWTH')
    BEGIN
        DECLARE @file_rows nvarchar(max) = N'', @last_sample datetime2(0) = (SELECT MAX(sample_utc) FROM mon.TempdbFileSample WHERE sample_utc < @d1);
        SELECT @file_rows = @file_rows + CONCAT(N'<tr>',
            mon.fn_Td(mon.fn_HtmlEncode(f.logical_name), NULL),
            mon.fn_Td(mon.fn_Nw(mon.fn_FmtMb(f.size_mb)), NULL),
            mon.fn_Td(mon.fn_HtmlEncode(f.growth_desc), NULL),
            mon.fn_Td(CASE WHEN g.n IS NULL THEN N'0' ELSE CONCAT(N'<b>', g.n, N'</b> (+', mon.fn_FmtMb(g.mb), N')') END, CASE WHEN g.n > 0 THEN 'WARN' END),
            N'</tr>')
        FROM mon.TempdbFileSample AS f
        LEFT JOIN (SELECT file_name, COUNT(*) AS n, SUM(growth_mb) AS mb FROM mon.TempdbGrowthEvent WHERE event_utc >= @d0 AND event_utc < @d1 GROUP BY file_name) AS g
               ON g.file_name = f.logical_name
        WHERE f.sample_utc = @last_sample
        ORDER BY f.type_desc DESC, f.file_id;
        IF @file_rows = N'' SET @file_rows = mon.fn_EmptyRow(4, N'No file sample for this day.');
        SET @body = CONCAT(@body,
            mon.fn_Section(N'tempdb files', N'Size now and growths on the reported day. Pre-size all data files equally to at least the peak above.',
                           N'File|Size|Growth setting|Growths', @file_rows));
    END;

    DECLARE @short nvarchar(400) = ISNULL(STUFF((
        SELECT N'; ' + f.short
        FROM #F AS f ORDER BY CASE f.lvl WHEN 'CRIT' THEN 0 ELSE 1 END, f.sort
        FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 2, N''), N'');
    DECLARE @subject nvarchar(255) = LEFT(CONCAT(N'[', @server, N'] tempdb ', CONVERT(nvarchar(10), @Date, 120), N': ',
        CASE WHEN @n = 0 THEN N'OK' ELSE @short END), 255);

    DECLARE @footer nvarchar(max) = CONCAT(
        N'<b>tempdb check</b> runs daily at ', ISNULL(NULLIF(mon.fn_Setting('tempdb_report_hours_local'), N''), N'8'), N':00 ', @tzl,
        CASE WHEN @mode = N'always' THEN N' and mails every day (tempdb_report_mode = always).'
             ELSE N' and mails only when something needs attention (tempdb_report_mode = issues; set it to ''always'' for a daily mail).' END,
        N' Limits: tempdb_used_warn_pct, tempdb_vs_warn_pct, vs_tran_warn_minutes, tempdb_session_warn_pct, tempdb_latency_warn_ms. ',
        N'Live problems (tempdb full, version store, autogrowth bursts) still come at once through the normal alert mail.<br>',
        N'SSMS details: <code>EXEC OPS.mon.usp_ShowTempdb;</code> &middot; re-send: <code>EXEC OPS.mon.usp_SendTempdbReport @Date = ''', CONVERT(nvarchar(10), @Date, 120), N''', @Force = 1;</code>');

    DECLARE @html nvarchar(max) = mon.fn_EmailShell(@color, CONCAT(@server, N' - tempdb check'),
        CASE WHEN @n = 0 THEN N'tempdb was healthy' WHEN @n = 1 THEN N'1 thing needs attention' ELSE CONCAT(@n, N' things need attention') END,
        CONCAT(N'Day ', CONVERT(nvarchar(10), @Date, 120), N' &middot; generated ', CONVERT(nvarchar(16), @local_now, 120), N' ', @tzl),
        @body, @footer);

    IF @PreviewOnly = 1
    BEGIN
        SELECT @subject AS subject, @html AS html_body, DATALENGTH(@html) / 2048 AS body_kb;
        RETURN;
    END;

    DECLARE @mailitem_id int;
    BEGIN TRY
        EXEC msdb.dbo.sp_send_dbmail
             @profile_name = @profile, @recipients = @recipients,
             @subject = @subject, @body = @html, @body_format = 'HTML',
             @importance = 'Normal', @mailitem_id = @mailitem_id OUTPUT;
        INSERT mon.Notification(notification_type, created_utc, report_date_local, subject, recipients, mailitem_id, send_ok, body_kb)
        VALUES ('TEMPDB_REPORT', @now, @Date, @subject, @recipients, @mailitem_id, 1, DATALENGTH(@html) / 2048);
        EXEC mon.usp_SetComponentStatus 'TEMPDB_MAIL', 1, @started;
    END TRY
    BEGIN CATCH
        DECLARE @em nvarchar(2000) = ERROR_MESSAGE(), @en int = ERROR_NUMBER();
        INSERT mon.Notification(notification_type, created_utc, report_date_local, subject, recipients, send_ok, error_message)
        VALUES ('TEMPDB_REPORT', @now, @Date, @subject, @recipients, 0, @em);
        EXEC mon.usp_SetComponentStatus 'TEMPDB_MAIL', 0, @started, @en, @em;
    END CATCH;
END;
GO

/* Scheduler: called by the hourly job (MON - Digest & Watchdog, :02). */
CREATE OR ALTER PROCEDURE mon.usp_RunTempdbReport
AS
BEGIN
    SET NOCOUNT ON;
    BEGIN TRY EXEC mon.usp_SnapshotTempdbDaily; END TRY BEGIN CATCH END CATCH;

    IF ISNULL(mon.fn_SettingInt('tempdb_report_enabled'), 1) = 0 RETURN;
    DECLARE @now datetime2(0) = SYSUTCDATETIME(),
            @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time');
    DECLARE @local_now datetime2(0) = mon.fn_UtcToLocal(@now, @tz);
    DECLARE @hour int = DATEPART(HOUR, @local_now),
            @iso_wd int = (DATEPART(WEEKDAY, @local_now) + @@DATEFIRST - 2) % 7 + 1,
            @yday date = DATEADD(DAY, -1, CONVERT(date, @local_now));

    IF mon.fn_InIntList(ISNULL(NULLIF(LTRIM(mon.fn_Setting('tempdb_report_hours_local')), N''), N'8'), @hour) = 0 RETURN;
    IF mon.fn_InIntList(ISNULL(mon.fn_Setting('tempdb_report_weekdays'), N'1,2,3,4,5,6,7'), @iso_wd) = 0 RETURN;
    IF EXISTS (SELECT 1 FROM mon.Notification
               WHERE notification_type IN ('TEMPDB_REPORT', 'TEMPDB_SKIPPED') AND report_date_local = @yday
                 AND (send_ok = 1 OR notification_type = 'TEMPDB_SKIPPED')) RETURN;   /* once per day */

    EXEC mon.usp_SendTempdbReport @Date = @yday;
END;
GO
