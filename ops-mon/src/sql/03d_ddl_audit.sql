/* =============================================================================
   SECTION 7d  -  DDL CHANGE TRACKING  [5.12]
   Who created / altered / dropped what, where and when - every database on the server.
   * Source 1 (preferred): Extended Events session MON_DDL (ring buffer, in memory only, no files):
       object_created / object_altered / object_deleted, commit phase only, tempdb and auto
       statistics excluded. Captures login, host, application and the statement text.
   * Source 2 (fallback): the SQL Server default trace (events 46 / 47 / 164) when this login may
       not create event sessions. No statement text there.
   * The engine copies new events into mon.DdlEvent every collect cycle; the session is re-created /
     restarted automatically when it is missing or stopped (self-healing).
   Settings: ddl_capture (AUTO | XE | TRACE | OFF), ddl_ignore_index_maintenance, retention_ddl_days.
   Read:     EXEC mon.usp_ShowDdlEvents @Hours = 168, @Database = NULL, @Login = NULL;
   ============================================================================= */

INSERT mon.Setting(setting_name, setting_value, value_type, category, description)
SELECT v.n, v.v, v.t, v.c, v.d
FROM (VALUES
    ('ddl_capture',                    N'AUTO', 'text', 'ddl',
     N'[5.12] DDL change tracking: AUTO = Extended Events session MON_DDL, or the default trace when XE is not allowed; XE; TRACE; OFF.'),
    ('ddl_ignore_index_maintenance',   N'1',    'bit',  'ddl',
     N'[5.12] 1 = ignore ALTER INDEX REBUILD / REORGANIZE (index maintenance jobs), keep CREATE / DROP INDEX.'),
    ('retention_ddl_days',             N'400',  'int',  'ddl',
     N'[5.12] Days of DDL history kept in mon.DdlEvent.')
) AS v(n, v, t, c, d)
WHERE NOT EXISTS (SELECT 1 FROM mon.Setting AS s WHERE s.setting_name = v.n);
GO

IF OBJECT_ID(N'mon.DdlEvent', N'U') IS NULL
BEGIN
    CREATE TABLE mon.DdlEvent
    (
        ddl_event_id   bigint         IDENTITY(1,1) NOT NULL CONSTRAINT PK_mon_DdlEvent PRIMARY KEY,
        event_utc      datetime2(3)   NOT NULL,
        action         varchar(10)    NOT NULL,          /* CREATE | ALTER | DROP */
        object_type    nvarchar(60)   NULL,
        database_name  sysname        NULL,
        object_name    nvarchar(256)  NULL,
        login_name     nvarchar(256)  NULL,
        host_name      nvarchar(256)  NULL,
        app_name       nvarchar(256)  NULL,
        sql_text       nvarchar(4000) NULL,
        source         varchar(10)    NOT NULL,          /* XE | TRACE */
        collected_utc  datetime2(0)   NOT NULL CONSTRAINT DF_mon_DdlEvent_Col DEFAULT SYSUTCDATETIME(),
        event_hash     binary(32)     NOT NULL
    );
    CREATE UNIQUE INDEX UX_mon_DdlEvent_Hash ON mon.DdlEvent(event_hash) WITH (IGNORE_DUP_KEY = ON);
    CREATE INDEX IX_mon_DdlEvent_Utc ON mon.DdlEvent(event_utc) INCLUDE (database_name, login_name, action);
END;
GO

/* Object type code (trace / XE numeric value = two ASCII chars, little-endian) -> readable name. */
CREATE OR ALTER FUNCTION mon.fn_DdlObjectType(@code int)
RETURNS nvarchar(60)
AS
BEGIN
    DECLARE @c varchar(2) = RTRIM(CONCAT(CHAR(@code % 256), CHAR(@code / 256)));
    RETURN CASE @c
        WHEN 'U'  THEN N'TABLE'           WHEN 'V'  THEN N'VIEW'             WHEN 'P'  THEN N'PROCEDURE'
        WHEN 'FN' THEN N'FUNCTION'        WHEN 'IF' THEN N'FUNCTION'         WHEN 'TF' THEN N'FUNCTION'
        WHEN 'TR' THEN N'TRIGGER'         WHEN 'IX' THEN N'INDEX'            WHEN 'SN' THEN N'SYNONYM'
        WHEN 'SO' THEN N'SEQUENCE'        WHEN 'SC' THEN N'SCHEMA'           WHEN 'US' THEN N'USER'
        WHEN 'SL' THEN N'LOGIN'           WHEN 'SU' THEN N'LOGIN'            WHEN 'DB' THEN N'DATABASE'
        WHEN 'TT' THEN N'TABLE TYPE'      WHEN 'TY' THEN N'TYPE'             WHEN 'RL' THEN N'ROLE'
        WHEN 'SG' THEN N'SERVER ROLE'     WHEN 'ST' THEN N'STATISTICS'       WHEN 'D'  THEN N'CONSTRAINT'
        WHEN 'C'  THEN N'CONSTRAINT'      WHEN 'F'  THEN N'CONSTRAINT'       WHEN 'PK' THEN N'CONSTRAINT'
        WHEN 'UQ' THEN N'CONSTRAINT'      WHEN 'AS' THEN N'ASSEMBLY'         WHEN 'PF' THEN N'PARTITION FUNCTION'
        WHEN 'PS' THEN N'PARTITION SCHEME' WHEN 'SQ' THEN N'QUEUE'           WHEN 'SV' THEN N'SERVICE'
        WHEN 'EN' THEN N'EVENT NOTIFICATION' WHEN 'XM' THEN N'XML SCHEMA'    WHEN 'CT' THEN N'CERTIFICATE'
        ELSE NULLIF(CONCAT(N'TYPE ', @c), N'TYPE ') END;
END;
GO

/* Create / start the MON_DDL session (or confirm the trace fallback). Safe to call often. */
CREATE OR ALTER PROCEDURE mon.usp_EnsureDdlCapture
    @Source varchar(10) = NULL OUTPUT,           /* XE | TRACE | OFF | NONE */
    @Note   nvarchar(400) = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @mode varchar(10) = UPPER(ISNULL(NULLIF(LTRIM(RTRIM(mon.fn_Setting('ddl_capture'))), N''), N'AUTO')),
            @skip_ix bit = ISNULL(mon.fn_SettingInt('ddl_ignore_index_maintenance'), 1),
            @sql nvarchar(max);
    SET @Note = NULL;

    IF @mode = 'OFF'
    BEGIN
        BEGIN TRY
            IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'MON_DDL')
                EXEC sys.sp_executesql N'DROP EVENT SESSION [MON_DDL] ON SERVER;';
        END TRY BEGIN CATCH END CATCH;
        SELECT @Source = 'OFF', @Note = N'ddl_capture = OFF';
        RETURN;
    END;

    IF @mode IN ('AUTO', 'XE')
    BEGIN
        BEGIN TRY
            IF NOT EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'MON_DDL')
            BEGIN
                /* ddl_phase 1 = commit; database_id 2 = tempdb; object_type 21587 = STATISTICS, 22601 = INDEX */
                DECLARE @where nvarchar(400) = N'[ddl_phase] = (1) AND [database_id] <> (2) AND [object_type] <> (21587)',
                        @act nvarchar(400) = N'sqlserver.server_principal_name, sqlserver.client_hostname, sqlserver.client_app_name, sqlserver.database_name, sqlserver.sql_text';
                SET @sql = CONCAT(N'CREATE EVENT SESSION [MON_DDL] ON SERVER ',
                    N'ADD EVENT sqlserver.object_created (ACTION (', @act, N') WHERE (', @where, N')), ',
                    N'ADD EVENT sqlserver.object_altered (ACTION (', @act, N') WHERE (', @where,
                        CASE WHEN @skip_ix = 1 THEN N' AND [object_type] <> (22601)' ELSE N'' END, N')), ',
                    N'ADD EVENT sqlserver.object_deleted (ACTION (', @act, N') WHERE (', @where, N')) ',
                    N'ADD TARGET package0.ring_buffer (SET max_memory = (4096), max_events_limit = (5000)) ',
                    N'WITH (MAX_MEMORY = 4096 KB, EVENT_RETENTION_MODE = ALLOW_SINGLE_EVENT_LOSS, ',
                    N'MAX_DISPATCH_LATENCY = 5 SECONDS, STARTUP_STATE = ON);');
                EXEC sys.sp_executesql @sql;
            END;
            IF NOT EXISTS (SELECT 1 FROM sys.dm_xe_sessions WHERE name = N'MON_DDL')
                EXEC sys.sp_executesql N'ALTER EVENT SESSION [MON_DDL] ON SERVER STATE = START;';
            SET @Source = 'XE';
            RETURN;
        END TRY
        BEGIN CATCH
            SET @Note = LEFT(CONCAT(N'Extended Events not available (', ERROR_MESSAGE(), N')'), 400);
            IF @mode = 'XE'
            BEGIN
                SET @Source = 'NONE';
                RETURN;
            END;
        END CATCH;
    END;

    /* TRACE (or AUTO fallback): the default trace must exist and be readable */
    BEGIN TRY
        IF EXISTS (SELECT 1 FROM sys.traces WHERE is_default = 1 AND status = 1)
        BEGIN
            DECLARE @probe int, @tpath nvarchar(260) = (SELECT TOP (1) path FROM sys.traces WHERE is_default = 1);
            SELECT TOP (1) @probe = g.EventClass FROM sys.fn_trace_gettable(@tpath, 1) AS g;
            SET @Source = 'TRACE';
        END
        ELSE
            SELECT @Source = 'NONE', @Note = CONCAT(@Note + N'; ', N'the default trace is off');
    END TRY
    BEGIN CATCH
        SELECT @Source = 'NONE', @Note = LEFT(CONCAT(@Note + N'; ', N'default trace not readable (', ERROR_MESSAGE(), N')'), 400);
    END CATCH;
END;
GO

CREATE OR ALTER PROCEDURE mon.usp_CollectDdlEvents
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    SET DEADLOCK_PRIORITY LOW;
    DECLARE @started datetime2(3) = SYSUTCDATETIME(), @src varchar(10), @note nvarchar(400),
            @skip_ix bit = ISNULL(mon.fn_SettingInt('ddl_ignore_index_maintenance'), 1),
            @since datetime2(3);

    BEGIN TRY
        EXEC mon.usp_EnsureDdlCapture @Source = @src OUTPUT, @Note = @note OUTPUT;   /* self-healing: re-create / restart */
        IF @src = 'OFF'
        BEGIN
            DELETE mon.ComponentStatus WHERE component_name = 'DDL_CAPTURE';
            RETURN;
        END;
        IF @src = 'NONE'
        BEGIN
            EXEC mon.usp_SetComponentStatus 'DDL_CAPTURE', 0, @started, 50000, @note;
            RETURN;
        END;

        SET @since = DATEADD(MINUTE, -10, ISNULL((SELECT MAX(event_utc) FROM mon.DdlEvent WHERE source = @src), '19000101'));

        CREATE TABLE #E (event_utc datetime2(3), action varchar(10), object_type nvarchar(60), database_name sysname NULL,
                         object_name nvarchar(256) NULL, login_name nvarchar(256) NULL, host_name nvarchar(256) NULL,
                         app_name nvarchar(256) NULL, sql_text nvarchar(4000) NULL);

        IF @src = 'XE'
        BEGIN
            DECLARE @x xml;
            SELECT @x = TRY_CONVERT(xml, t.target_data)
            FROM sys.dm_xe_sessions AS s
            JOIN sys.dm_xe_session_targets AS t ON t.event_session_address = s.address
            WHERE s.name = N'MON_DDL' AND t.target_name = N'ring_buffer';

            INSERT #E(event_utc, action, object_type, database_name, object_name, login_name, host_name, app_name, sql_text)
            SELECT e.utc,
                   CASE e.ev WHEN N'object_created' THEN 'CREATE' WHEN N'object_altered' THEN 'ALTER' ELSE 'DROP' END,
                   COALESCE(mon.fn_DdlObjectType(e.otype), e.otype_text),
                   COALESCE(e.dbname, DB_NAME(e.dbid)), e.oname, e.login, e.host, e.app, LEFT(e.stmt, 4000)
            FROM (SELECT n.value(N'@name', N'nvarchar(60)') AS ev,
                         n.value(N'@timestamp', N'datetime2(3)') AS utc,
                         n.value(N'(data[@name="object_type"]/value)[1]', N'int') AS otype,
                         n.value(N'(data[@name="object_type"]/text)[1]', N'nvarchar(60)') AS otype_text,
                         n.value(N'(data[@name="database_id"]/value)[1]', N'int') AS dbid,
                         n.value(N'(action[@name="database_name"]/value)[1]', N'sysname') AS dbname,
                         n.value(N'(data[@name="object_name"]/value)[1]', N'nvarchar(256)') AS oname,
                         n.value(N'(action[@name="server_principal_name"]/value)[1]', N'nvarchar(256)') AS login,
                         n.value(N'(action[@name="client_hostname"]/value)[1]', N'nvarchar(256)') AS host,
                         n.value(N'(action[@name="client_app_name"]/value)[1]', N'nvarchar(256)') AS app,
                         n.value(N'(action[@name="sql_text"]/value)[1]', N'nvarchar(max)') AS stmt
                  FROM @x.nodes(N'/RingBufferTarget/event') AS q(n)) AS e
            WHERE e.utc >= @since;
        END
        ELSE
        BEGIN
            DECLARE @path nvarchar(260) = (SELECT TOP (1) path FROM sys.traces WHERE is_default = 1),
                    @offset_min int = DATEDIFF(MINUTE, GETDATE(), GETUTCDATE()), @base nvarchar(260);
            /* <folder>\log.trc reads every rollover file still on disk (log_NNN.trc); fall back to the current file */
            SET @base = CONCAT(LEFT(@path, LEN(@path) - CHARINDEX(N'\', REVERSE(@path)) + 1), N'log.trc');
            BEGIN TRY
                SELECT TOP (1) @offset_min = @offset_min FROM sys.fn_trace_gettable(@base, DEFAULT);
                SET @path = @base;
            END TRY
            BEGIN CATCH
            END CATCH;
            INSERT #E(event_utc, action, object_type, database_name, object_name, login_name, host_name, app_name, sql_text)
            SELECT DATEADD(MINUTE, @offset_min, g.StartTime),
                   CASE g.EventClass WHEN 46 THEN 'CREATE' WHEN 164 THEN 'ALTER' ELSE 'DROP' END,
                   mon.fn_DdlObjectType(g.ObjectType), g.DatabaseName,
                   CONCAT(g.ObjectName, N''), g.LoginName, g.HostName, g.ApplicationName, NULL
            FROM sys.fn_trace_gettable(@path, DEFAULT) AS g
            WHERE g.EventClass IN (46, 47, 164)
              AND g.EventSubClass = 1                 /* commit */
              AND ISNULL(g.DatabaseID, 0) <> 2
              AND ISNULL(g.ObjectType, 0) <> 21587
              AND DATEADD(MINUTE, @offset_min, g.StartTime) >= @since;
            IF @skip_ix = 1
                DELETE #E WHERE action = 'ALTER' AND object_type = N'INDEX';
        END;

        /* index maintenance noise (Ola / maintenance plans) when the session was created before the setting changed */
        IF @skip_ix = 1
            DELETE #E WHERE action = 'ALTER' AND object_type = N'INDEX'
                       AND (sql_text IS NULL OR sql_text LIKE N'%REBUILD%' OR sql_text LIKE N'%REORGANIZE%');

        INSERT mon.DdlEvent(event_utc, action, object_type, database_name, object_name, login_name, host_name, app_name, sql_text, source, event_hash)
        SELECT event_utc, action, object_type, database_name, NULLIF(object_name, N''), login_name, host_name, app_name, sql_text, @src,
               HASHBYTES('SHA2_256', CONCAT(CONVERT(nvarchar(30), event_utc, 126), N'|', action, N'|', database_name, N'|',
                                            object_name, N'|', login_name, N'|', LEFT(sql_text, 1000)))
        FROM #E;

        EXEC mon.usp_SetComponentStatus 'DDL_CAPTURE', 1, @started;
    END TRY
    BEGIN CATCH
        DECLARE @en int = ERROR_NUMBER(), @em nvarchar(2000) = ERROR_MESSAGE();
        EXEC mon.usp_SetComponentStatus 'DDL_CAPTURE', 0, @started, @en, @em;
    END CATCH;
END;
GO

/* Who changed what: newest first, times in display_time_zone. */
CREATE OR ALTER PROCEDURE mon.usp_ShowDdlEvents
    @Hours    int = 168,
    @Database sysname = NULL,
    @Login    nvarchar(256) = NULL,
    @Top      int = 2000
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @tz nvarchar(100) = ISNULL(mon.fn_Setting('display_time_zone'), N'Eastern Standard Time'),
            @cut datetime2(3) = DATEADD(HOUR, -ABS(ISNULL(@Hours, 168)), SYSUTCDATETIME());
    SELECT TOP (ISNULL(@Top, 2000))
           CONVERT(varchar(19), mon.fn_UtcToLocal(e.event_utc, @tz), 120) AS [when],
           e.action, e.object_type, e.database_name, e.object_name, e.login_name, e.host_name, e.app_name,
           e.sql_text, e.source
    FROM mon.DdlEvent AS e
    WHERE e.event_utc >= @cut
      AND (@Database IS NULL OR e.database_name = @Database)
      AND (@Login IS NULL OR e.login_name LIKE @Login)
    ORDER BY e.event_utc DESC, e.ddl_event_id DESC;

    /* summary: who / where / how many */
    SELECT e.database_name, e.login_name, COUNT(*) AS changes,
           SUM(CASE WHEN e.action = 'CREATE' THEN 1 ELSE 0 END) AS creates,
           SUM(CASE WHEN e.action = 'ALTER' THEN 1 ELSE 0 END) AS alters,
           SUM(CASE WHEN e.action = 'DROP' THEN 1 ELSE 0 END) AS drops,
           CONVERT(varchar(19), mon.fn_UtcToLocal(MAX(e.event_utc), @tz), 120) AS last_change
    FROM mon.DdlEvent AS e
    WHERE e.event_utc >= @cut
      AND (@Database IS NULL OR e.database_name = @Database)
      AND (@Login IS NULL OR e.login_name LIKE @Login)
    GROUP BY e.database_name, e.login_name
    ORDER BY changes DESC;
END;
GO

/* start capturing right away (the engine keeps it running) */
BEGIN TRY
    DECLARE @ddl_src varchar(10), @ddl_note nvarchar(400);
    EXEC mon.usp_EnsureDdlCapture @Source = @ddl_src OUTPUT, @Note = @ddl_note OUTPUT;
    PRINT CONCAT(N'DDL change tracking: ', @ddl_src, CASE WHEN @ddl_note IS NOT NULL THEN CONCAT(N' (', @ddl_note, N')') ELSE N'' END, N'.');
END TRY
BEGIN CATCH
    PRINT CONCAT(N'DDL change tracking not started: ', ERROR_MESSAGE());
END CATCH;
GO
