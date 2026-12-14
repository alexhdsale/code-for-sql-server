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
   * [5.12.2] More sources (ddl_sources = AUTO reads every one that exists): other running XE sessions with
     object events, SQL Server Audit files, the default trace incl. logins / users / roles / permissions,
     the error log (database options) and a schema snapshot (sys.objects every 15 min, needs nothing).
   Settings: ddl_capture (own XE session), ddl_sources, ddl_ignore_index_maintenance, retention_ddl_days.
   Read:     EXEC mon.usp_ShowDdlEvents @Hours = 168, @Database = NULL, @Login = NULL;
   ============================================================================= */

INSERT mon.Setting(setting_name, setting_value, value_type, category, description)
SELECT v.n, v.v, v.t, v.c, v.d
FROM (VALUES
    ('ddl_capture',                    N'AUTO', 'text', 'ddl',
     N'[5.12] MON''s own Extended Events session MON_DDL: AUTO / XE = create and keep it running (when allowed); TRACE or OFF = do not create it (other sources in ddl_sources are still read).'),
    ('ddl_ignore_index_maintenance',   N'1',    'bit',  'ddl',
     N'[5.12] 1 = ignore ALTER INDEX REBUILD / REORGANIZE (index maintenance jobs), keep CREATE / DROP INDEX.'),
    ('retention_ddl_days',             N'400',  'int',  'ddl',
     N'[5.12] Days of DDL history kept in mon.DdlEvent.'),
    ('ddl_sources',                    N'AUTO', 'text', 'ddl',
     N'[5.12.2] Where DDL changes are read from: AUTO = every source that exists, or a list of XE, XE_OTHER (existing XE sessions with object events), AUDIT (SQL Server Audit files), TRACE (default trace: objects, logins, users, roles, permissions), ERRORLOG (database options), SNAPSHOT (sys.objects compared every 15 min). OFF = no DDL tracking.')
) AS v(n, v, t, c, d)
WHERE NOT EXISTS (SELECT 1 FROM mon.Setting AS s WHERE s.setting_name = v.n);
UPDATE mon.Setting SET description = N'[5.12] MON''s own Extended Events session MON_DDL: AUTO / XE = create and keep it running (when allowed); TRACE or OFF = do not create it (other sources in ddl_sources are still read).'
WHERE setting_name = 'ddl_capture' AND description NOT LIKE N'%ddl_sources%';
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

/* [5.12.2] schema snapshot: the alternative that needs nothing (no XE, no trace, no audit). Detects created / altered
   (modify_date) / renamed / dropped objects per database by comparing sys.objects with the previous snapshot.
   No login / host (SQL Server does not keep them) - a row is only added when no other source saw the change. */
IF OBJECT_ID(N'mon.ObjectSnapshot', N'U') IS NULL
BEGIN
    CREATE TABLE mon.ObjectSnapshot
    (
        database_name  sysname       NOT NULL,
        object_id      int           NOT NULL,
        schema_name    sysname       NOT NULL,
        object_name    sysname       NOT NULL,
        type_desc      nvarchar(60)  NOT NULL,
        create_utc     datetime2(3)  NOT NULL,
        modify_utc     datetime2(3)  NOT NULL,
        CONSTRAINT PK_mon_ObjectSnapshot PRIMARY KEY (database_name, object_id)
    );
END;
GO
IF OBJECT_ID(N'mon.ObjectSnapshotDb', N'U') IS NULL
BEGIN
    CREATE TABLE mon.ObjectSnapshotDb
    (
        database_name  sysname       NOT NULL CONSTRAINT PK_mon_ObjectSnapshotDb PRIMARY KEY,
        seeded_utc     datetime2(0)  NOT NULL,
        last_utc       datetime2(0)  NOT NULL
    );
END;
GO

/* Insert collected rows (#DdlNew) into mon.DdlEvent, best source first; a row is skipped when a better source already
   recorded the same change (same database / object / action within @WindowSec seconds). */
CREATE OR ALTER PROCEDURE mon.usp_SaveDdlEvents
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @p int = 1;
    WHILE @p <= 6
    BEGIN
        INSERT mon.DdlEvent(event_utc, action, object_type, database_name, object_name, login_name, host_name, app_name, sql_text, source, event_hash)
        SELECT n.event_utc, n.action, n.object_type, n.database_name, NULLIF(n.object_name, N''), n.login_name, n.host_name, n.app_name,
               LEFT(n.sql_text, 4000), n.source,
               HASHBYTES('SHA2_256', CONCAT(CONVERT(nvarchar(30), n.event_utc, 126), N'|', n.action, N'|', n.database_name, N'|',
                                            n.object_name, N'|', n.login_name, N'|', LEFT(n.sql_text, 1000)))
        FROM #DdlNew AS n
        WHERE n.prio = @p
          AND NOT EXISTS (SELECT 1 FROM mon.DdlEvent AS e
                          WHERE e.event_utc BETWEEN DATEADD(SECOND, -n.window_s, n.event_utc) AND DATEADD(SECOND, n.window_s, n.event_utc)
                            AND e.action = n.action
                            AND ISNULL(e.database_name, N'') = ISNULL(n.database_name, N'')
                            AND ISNULL(e.object_name, N'') = ISNULL(NULLIF(n.object_name, N''), N'')
                            AND e.source <> n.source);
        SET @p += 1;
    END;
END;
GO

CREATE OR ALTER PROCEDURE mon.usp_SnapshotObjects
    @MinMinutes int = 15
AS
BEGIN
    SET NOCOUNT ON;
    SET DEADLOCK_PRIORITY LOW;
    SET LOCK_TIMEOUT 5000;
    DECLARE @started datetime2(3) = SYSUTCDATETIME(), @db sysname, @sql nvarchar(max), @now datetime2(0) = SYSUTCDATETIME(),
            @off int = DATEDIFF(MINUTE, GETDATE(), GETUTCDATE());
    IF EXISTS (SELECT 1 FROM mon.ComponentStatus WHERE component_name = 'DDL_SNAPSHOT'
               AND last_success_utc > DATEADD(MINUTE, -@MinMinutes, SYSUTCDATETIME()))
        RETURN;
    BEGIN TRY
        CREATE TABLE #O (database_name sysname, object_id int, schema_name sysname, object_name sysname, type_desc nvarchar(60),
                         create_utc datetime2(3), modify_utc datetime2(3), PRIMARY KEY (database_name, object_id));
        DECLARE d CURSOR LOCAL FAST_FORWARD FOR
            SELECT name FROM sys.databases
            WHERE state_desc = N'ONLINE' AND database_id > 4 AND name NOT IN (N'rdsadmin') AND HAS_DBACCESS(name) = 1;
        OPEN d; FETCH NEXT FROM d INTO @db;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @sql = CONCAT(N'SELECT @db, o.object_id, s.name, o.name, o.type_desc, DATEADD(MINUTE, @off, o.create_date), ',
                              N'DATEADD(MINUTE, @off, o.modify_date) FROM ', QUOTENAME(@db), N'.sys.objects AS o JOIN ', QUOTENAME(@db),
                              N'.sys.schemas AS s ON s.schema_id = o.schema_id WHERE o.is_ms_shipped = 0 ',
                              N'AND o.type IN (''U'', ''V'', ''P'', ''FN'', ''IF'', ''TF'', ''TR'', ''SN'', ''SO'', ''TT'', ''PC'', ''FS'', ''FT'');');
            BEGIN TRY
                INSERT #O EXEC sys.sp_executesql @sql, N'@db sysname, @off int', @db = @db, @off = @off;
            END TRY
            BEGIN CATCH
            END CATCH;
            FETCH NEXT FROM d INTO @db;
        END;
        CLOSE d; DEALLOCATE d;

        CREATE TABLE #DdlNew (event_utc datetime2(3), action varchar(10), object_type nvarchar(60), database_name sysname NULL,
                              object_name nvarchar(256) NULL, login_name nvarchar(256) NULL, host_name nvarchar(256) NULL,
                              app_name nvarchar(256) NULL, sql_text nvarchar(max) NULL, source varchar(10), prio int, window_s int);
        /* only databases seen before (the first snapshot of a database only seeds it) */
        INSERT #DdlNew
        SELECT o.create_utc, 'CREATE', REPLACE(o.type_desc, N'SQL_', N''), o.database_name, o.object_name, NULL, NULL, NULL,
               CONCAT(N'-- detected by the schema snapshot: ', o.schema_name, N'.', o.object_name, N' created'), 'SNAPSHOT', 6, 300
        FROM #O AS o
        JOIN mon.ObjectSnapshotDb AS sd ON sd.database_name = o.database_name
        WHERE NOT EXISTS (SELECT 1 FROM mon.ObjectSnapshot AS p WHERE p.database_name = o.database_name AND p.object_id = o.object_id)
        UNION ALL
        SELECT o.modify_utc, 'ALTER', REPLACE(o.type_desc, N'SQL_', N''), o.database_name, o.object_name, NULL, NULL, NULL,
               CONCAT(N'-- detected by the schema snapshot: ', o.schema_name, N'.', o.object_name,
                      CASE WHEN p.object_name <> o.object_name OR p.schema_name <> o.schema_name
                           THEN CONCAT(N' renamed / moved from ', p.schema_name, N'.', p.object_name) ELSE N' modified' END),
               'SNAPSHOT', 6, 300
        FROM #O AS o
        JOIN mon.ObjectSnapshot AS p ON p.database_name = o.database_name AND p.object_id = o.object_id
        WHERE o.modify_utc > p.modify_utc OR p.object_name <> o.object_name OR p.schema_name <> o.schema_name
        UNION ALL
        SELECT @now, 'DROP', REPLACE(p.type_desc, N'SQL_', N''), p.database_name, p.object_name, NULL, NULL, NULL,
               CONCAT(N'-- detected by the schema snapshot: ', p.schema_name, N'.', p.object_name, N' no longer exists (dropped since ',
                      CONVERT(varchar(16), sd.last_utc, 120), N' UTC)'), 'SNAPSHOT', 6, 1800
        FROM mon.ObjectSnapshot AS p
        JOIN mon.ObjectSnapshotDb AS sd ON sd.database_name = p.database_name
        WHERE EXISTS (SELECT 1 FROM #O AS x WHERE x.database_name = p.database_name)      /* database was readable now */
          AND NOT EXISTS (SELECT 1 FROM #O AS o WHERE o.database_name = p.database_name AND o.object_id = p.object_id);
        EXEC mon.usp_SaveDdlEvents;

        /* new snapshot */
        DELETE p FROM mon.ObjectSnapshot AS p
        WHERE EXISTS (SELECT 1 FROM #O AS x WHERE x.database_name = p.database_name)
          AND NOT EXISTS (SELECT 1 FROM #O AS o WHERE o.database_name = p.database_name AND o.object_id = p.object_id);
        UPDATE p SET schema_name = o.schema_name, object_name = o.object_name, type_desc = o.type_desc, modify_utc = o.modify_utc
        FROM mon.ObjectSnapshot AS p JOIN #O AS o ON o.database_name = p.database_name AND o.object_id = p.object_id
        WHERE o.modify_utc <> p.modify_utc OR p.object_name <> o.object_name OR p.schema_name <> o.schema_name;
        INSERT mon.ObjectSnapshot(database_name, object_id, schema_name, object_name, type_desc, create_utc, modify_utc)
        SELECT o.database_name, o.object_id, o.schema_name, o.object_name, o.type_desc, o.create_utc, o.modify_utc
        FROM #O AS o
        WHERE NOT EXISTS (SELECT 1 FROM mon.ObjectSnapshot AS p WHERE p.database_name = o.database_name AND p.object_id = o.object_id);
        MERGE mon.ObjectSnapshotDb AS t
        USING (SELECT DISTINCT database_name FROM #O) AS s ON t.database_name = s.database_name
        WHEN MATCHED THEN UPDATE SET last_utc = @now
        WHEN NOT MATCHED THEN INSERT (database_name, seeded_utc, last_utc) VALUES (s.database_name, @now, @now);
        EXEC mon.usp_SetComponentStatus 'DDL_SNAPSHOT', 1, @started;
    END TRY
    BEGIN CATCH
        DECLARE @en int = ERROR_NUMBER(), @em nvarchar(2000) = ERROR_MESSAGE();
        EXEC mon.usp_SetComponentStatus 'DDL_SNAPSHOT', 0, @started, @en, @em;
    END CATCH;
END;
GO

/* [5.12.2] DDL from every place SQL Server already keeps it (ddl_sources; AUTO = all that exist):
     XE        MON's own session MON_DDL (ring buffer)              login, host, app, statement
     XE_OTHER  any OTHER running XE session that captures object_created / altered / deleted
               (ring buffer or event_file target) - e.g. a DBA session that already exists
     AUDIT     SQL Server Audit files (schema / database object, permission, principal and role changes)
     TRACE     the default trace: object changes + logins / users / roles / GRANT-DENY-REVOKE (no statement for objects)
     ERRORLOG  "Setting database option ... for database ..." (read by the error-log collector, no login)
     SNAPSHOT  sys.objects compared with the previous snapshot every 15 minutes (no login; catches what nothing else saw)
   The same change seen by several sources is stored once (best source first). */
CREATE OR ALTER PROCEDURE mon.usp_CollectDdlEvents
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    SET DEADLOCK_PRIORITY LOW;
    SET LOCK_TIMEOUT 5000;          /* [5.13.3] never wait behind application locks */
    DECLARE @started datetime2(3) = SYSUTCDATETIME(), @src varchar(10), @note nvarchar(400), @err nvarchar(2000) = NULL,
            @skip_ix bit = ISNULL(mon.fn_SettingInt('ddl_ignore_index_maintenance'), 1),
            @sources nvarchar(200) = UPPER(REPLACE(ISNULL(NULLIF(LTRIM(RTRIM(mon.fn_Setting('ddl_sources'))), N''), N'AUTO'), N' ', N'')),
            @since datetime2(3), @used nvarchar(200) = N'', @x xml, @sql nvarchar(max), @path nvarchar(520), @sess sysname,
            @major int = CONVERT(int, SERVERPROPERTY('ProductMajorVersion'));
    DECLARE @all bit = CASE WHEN @sources = N'AUTO' THEN 1 ELSE 0 END;
    SET @sources = CONCAT(N',', @sources, N',');

    IF @sources = N',OFF,'
    BEGIN
        DELETE mon.ComponentStatus WHERE component_name IN ('DDL_CAPTURE', 'DDL_SNAPSHOT');
        RETURN;
    END;

    BEGIN TRY
        CREATE TABLE #DdlNew (event_utc datetime2(3), action varchar(10), object_type nvarchar(60), database_name sysname NULL,
                              object_name nvarchar(256) NULL, login_name nvarchar(256) NULL, host_name nvarchar(256) NULL,
                              app_name nvarchar(256) NULL, sql_text nvarchar(max) NULL, source varchar(10), prio int, window_s int);
        CREATE TABLE #Ev (ev xml, src varchar(10));
        SET @since = DATEADD(MINUTE, -15, ISNULL((SELECT MAX(event_utc) FROM mon.DdlEvent WHERE source <> 'SNAPSHOT'),
                                                 DATEADD(DAY, -1, SYSUTCDATETIME())));

        /* ---- XE: MON_DDL (created / restarted here = self-healing) ---- */
        IF @all = 1 OR CHARINDEX(N',XE,', @sources) > 0
        BEGIN
            BEGIN TRY
                EXEC mon.usp_EnsureDdlCapture @Source = @src OUTPUT, @Note = @note OUTPUT;
                IF @src = 'XE'
                BEGIN
                    SELECT @x = TRY_CONVERT(xml, t.target_data)
                    FROM sys.dm_xe_sessions AS s JOIN sys.dm_xe_session_targets AS t ON t.event_session_address = s.address
                    WHERE s.name = N'MON_DDL' AND t.target_name = N'ring_buffer';
                    INSERT #Ev(ev, src) SELECT q.n.query('.'), 'XE' FROM @x.nodes(N'/RingBufferTarget/event') AS q(n);
                    SET @used += N'XE ';
                END
                ELSE IF @note IS NOT NULL
                    SET @err = CONCAT(@err + N'; ', @note);
            END TRY
            BEGIN CATCH
                SET @err = CONCAT(@err + N'; ', N'XE: ', ERROR_MESSAGE());
            END CATCH;
        END;

        /* ---- XE_OTHER: existing sessions of others that capture object_* events ---- */
        IF @all = 1 OR CHARINDEX(N',XE_OTHER,', @sources) > 0
        BEGIN
            BEGIN TRY
                DECLARE xs CURSOR LOCAL FAST_FORWARD FOR
                    SELECT DISTINCT s.name
                    FROM sys.dm_xe_sessions AS s
                    JOIN sys.dm_xe_session_events AS e ON e.event_session_address = s.address
                    WHERE s.name NOT IN (N'MON_DDL', N'system_health', N'AlwaysOn_health', N'telemetry_xevents', N'sp_server_diagnostics session')
                      AND e.event_name IN (N'object_created', N'object_altered', N'object_deleted');
                OPEN xs; FETCH NEXT FROM xs INTO @sess;
                WHILE @@FETCH_STATUS = 0
                BEGIN
                    BEGIN TRY
                        SET @x = NULL;
                        SELECT @x = TRY_CONVERT(xml, t.target_data)
                        FROM sys.dm_xe_sessions AS s JOIN sys.dm_xe_session_targets AS t ON t.event_session_address = s.address
                        WHERE s.name = @sess AND t.target_name = N'ring_buffer';
                        IF @x IS NOT NULL
                            INSERT #Ev(ev, src) SELECT q.n.query('.'), 'XE_OTHER' FROM @x.nodes(N'/RingBufferTarget/event') AS q(n);
                        SET @path = NULL;
                        SELECT @path = CONVERT(nvarchar(520), c.column_value)
                        FROM sys.dm_xe_sessions AS s
                        JOIN sys.dm_xe_session_object_columns AS c ON c.event_session_address = s.address
                        WHERE s.name = @sess AND c.object_name = N'event_file' AND c.column_name = N'filename';
                        IF @path IS NOT NULL
                        BEGIN
                            IF @path NOT LIKE N'%.xel' SET @path += N'.xel';
                            SET @path = CONCAT(LEFT(@path, LEN(@path) - 4), N'*.xel');
                            SET @sql = N'SELECT TRY_CONVERT(xml, f.event_data), ''XE_OTHER'' FROM sys.fn_xe_file_target_read_file(@p, NULL, NULL, NULL) AS f
                                         WHERE f.object_name IN (N''object_created'', N''object_altered'', N''object_deleted'')'
                                       + CASE WHEN @major >= 14 THEN N' AND f.timestamp_utc >= @since;' ELSE N';' END;
                            INSERT #Ev(ev, src) EXEC sys.sp_executesql @sql, N'@p nvarchar(520), @since datetime2(3)', @p = @path, @since = @since;
                        END;
                        SET @used += CONCAT(N'XE_OTHER(', @sess, N') ');
                    END TRY
                    BEGIN CATCH
                        SET @err = CONCAT(@err + N'; ', N'XE session ', @sess, N': ', ERROR_MESSAGE());
                    END CATCH;
                    FETCH NEXT FROM xs INTO @sess;
                END;
                CLOSE xs; DEALLOCATE xs;
            END TRY
            BEGIN CATCH
                SET @err = CONCAT(@err + N'; ', N'XE_OTHER: ', ERROR_MESSAGE());
            END CATCH;
        END;

        /* parse every XE event (ring buffer or file) the same way */
        INSERT #DdlNew
        SELECT e.utc,
               CASE e.ev WHEN N'object_created' THEN 'CREATE' WHEN N'object_altered' THEN 'ALTER' ELSE 'DROP' END,
               COALESCE(mon.fn_DdlObjectType(e.otype), e.otype_text),
               COALESCE(e.dbname, DB_NAME(e.dbid)), e.oname, e.login, e.host, e.app, e.stmt, v.src,
               CASE v.src WHEN 'XE' THEN 1 ELSE 2 END, 5
        FROM #Ev AS v
        CROSS APPLY v.ev.nodes(N'/event') AS q(n)
        CROSS APPLY (SELECT q.n.value(N'@name', N'nvarchar(60)') AS ev,
                            q.n.value(N'@timestamp', N'datetime2(3)') AS utc,
                            q.n.value(N'(data[@name="object_type"]/value)[1]', N'int') AS otype,
                            q.n.value(N'(data[@name="object_type"]/text)[1]', N'nvarchar(60)') AS otype_text,
                            q.n.value(N'(data[@name="ddl_phase"]/value)[1]', N'int') AS phase,
                            q.n.value(N'(data[@name="database_id"]/value)[1]', N'int') AS dbid,
                            q.n.value(N'(action[@name="database_name"]/value)[1]', N'sysname') AS dbname,
                            q.n.value(N'(data[@name="object_name"]/value)[1]', N'nvarchar(256)') AS oname,
                            q.n.value(N'(action[@name="server_principal_name"]/value)[1]', N'nvarchar(256)') AS login,
                            q.n.value(N'(action[@name="client_hostname"]/value)[1]', N'nvarchar(256)') AS host,
                            q.n.value(N'(action[@name="client_app_name"]/value)[1]', N'nvarchar(256)') AS app,
                            q.n.value(N'(action[@name="sql_text"]/value)[1]', N'nvarchar(max)') AS stmt) AS e
        WHERE e.utc >= @since
          AND ISNULL(e.phase, 1) = 1                   /* commit only (other sessions may capture begin / rollback too) */
          AND ISNULL(e.dbid, 0) <> 2 AND ISNULL(e.otype, 0) <> 21587;

        /* ---- AUDIT: SQL Server Audit files that are running ---- */
        IF @all = 1 OR CHARINDEX(N',AUDIT,', @sources) > 0
        BEGIN
            BEGIN TRY
                DECLARE au CURSOR LOCAL FAST_FORWARD FOR
                    SELECT CONCAT(f.log_file_path, CASE WHEN RIGHT(f.log_file_path, 1) = N'\' THEN N'' ELSE N'\' END, f.name, N'*.sqlaudit')
                    FROM sys.server_file_audits AS f
                    JOIN sys.dm_server_audit_status AS st ON st.audit_id = f.audit_id
                    WHERE st.status_desc = N'STARTED';
                OPEN au; FETCH NEXT FROM au INTO @path;
                WHILE @@FETCH_STATUS = 0
                BEGIN
                    BEGIN TRY
                        INSERT #DdlNew
                        SELECT CONVERT(datetime2(3), a.event_time),
                               CASE WHEN a.action_id IN ('CR') THEN 'CREATE' WHEN a.action_id IN ('AL') THEN 'ALTER'
                                    WHEN a.action_id IN ('DR') THEN 'DROP' WHEN a.action_id IN ('G', 'GWG') THEN 'GRANT'
                                    WHEN a.action_id = 'D' THEN 'DENY' WHEN a.action_id = 'R' THEN 'REVOKE'
                                    WHEN a.action_id = 'APRL' THEN 'ADD MEMBER' ELSE 'DROP MEMBER' END,
                               ISNULL(m.class_type_desc, a.class_type), NULLIF(a.database_name, N''),
                               NULLIF(a.object_name, N''), a.server_principal_name, NULL, NULL, a.statement, 'AUDIT', 3, 5
                        FROM sys.fn_get_audit_file(@path, DEFAULT, DEFAULT) AS a
                        LEFT JOIN sys.dm_audit_class_type_map AS m ON m.class_type = a.class_type
                        WHERE a.event_time >= @since AND a.succeeded = 1
                          AND a.action_id IN ('CR', 'AL', 'DR', 'G', 'GWG', 'D', 'R', 'APRL', 'DPRL')
                          AND ISNULL(a.database_name, N'') <> N'tempdb';
                        SET @used += N'AUDIT ';
                    END TRY
                    BEGIN CATCH
                        SET @err = CONCAT(@err + N'; ', N'audit ', @path, N': ', ERROR_MESSAGE());
                    END CATCH;
                    FETCH NEXT FROM au INTO @path;
                END;
                CLOSE au; DEALLOCATE au;
            END TRY
            BEGIN CATCH
                SET @err = CONCAT(@err + N'; ', N'AUDIT: ', ERROR_MESSAGE());
            END CATCH;
        END;

        /* ---- TRACE: default trace - objects + security (logins, users, roles, permissions) ---- */
        IF @all = 1 OR CHARINDEX(N',TRACE,', @sources) > 0
        BEGIN
            BEGIN TRY
                DECLARE @tpath nvarchar(260) = (SELECT TOP (1) path FROM sys.traces WHERE is_default = 1 AND status = 1),
                        @offset_min int = DATEDIFF(MINUTE, GETDATE(), GETUTCDATE()), @base nvarchar(260);
                IF @tpath IS NOT NULL
                BEGIN
                    SET @base = CONCAT(LEFT(@tpath, LEN(@tpath) - CHARINDEX(N'\', REVERSE(@tpath)) + 1), N'log.trc');
                    BEGIN TRY
                        SELECT TOP (1) @offset_min = @offset_min FROM sys.fn_trace_gettable(@base, DEFAULT);
                        SET @tpath = @base;
                    END TRY
                    BEGIN CATCH
                    END CATCH;
                    INSERT #DdlNew
                    SELECT DATEADD(MINUTE, @offset_min, g.StartTime),
                           CASE WHEN g.EventClass = 46 THEN 'CREATE' WHEN g.EventClass = 47 THEN 'DROP' WHEN g.EventClass = 164 THEN 'ALTER'
                                WHEN g.EventClass IN (102, 103, 105) THEN CASE g.EventSubClass WHEN 1 THEN 'GRANT' WHEN 2 THEN 'REVOKE' ELSE 'DENY' END
                                WHEN g.EventClass IN (104, 109) THEN CASE g.EventSubClass WHEN 1 THEN 'CREATE' WHEN 2 THEN 'DROP'
                                                                                          WHEN 3 THEN 'GRANT' ELSE 'REVOKE' END
                                WHEN g.EventClass IN (108, 110) THEN CASE g.EventSubClass WHEN 1 THEN 'ADD MEMBER' ELSE 'DROP MEMBER' END
                                WHEN g.EventClass = 106 THEN 'ALTER'
                                WHEN g.EventClass = 152 THEN 'ALTER' ELSE 'ALTER' END,
                           CASE g.EventClass WHEN 102 THEN N'DATABASE PERMISSION' WHEN 103 THEN N'OBJECT PERMISSION'
                                             WHEN 105 THEN N'LOGIN PERMISSION' WHEN 104 THEN N'LOGIN' WHEN 106 THEN N'LOGIN'
                                             WHEN 109 THEN N'USER' WHEN 108 THEN N'SERVER ROLE' WHEN 110 THEN N'DATABASE ROLE'
                                             WHEN 152 THEN N'DATABASE OWNER'
                                             ELSE mon.fn_DdlObjectType(g.ObjectType) END,
                           g.DatabaseName,
                           CASE WHEN g.EventClass IN (104, 105, 106) THEN COALESCE(g.TargetLoginName, g.ObjectName)
                                WHEN g.EventClass IN (108, 110) THEN CONCAT(g.TargetLoginName, g.TargetUserName, N' -> ', g.RoleName)
                                WHEN g.EventClass = 109 THEN COALESCE(g.TargetUserName, g.ObjectName)
                                ELSE CONCAT(g.ObjectName, N'') END,
                           g.LoginName, g.HostName, g.ApplicationName, CONVERT(nvarchar(max), g.TextData), 'TRACE', 4, 5
                    FROM sys.fn_trace_gettable(@tpath, DEFAULT) AS g
                    WHERE DATEADD(MINUTE, @offset_min, g.StartTime) >= @since
                      AND ISNULL(g.DatabaseID, 0) <> 2
                      AND ((g.EventClass IN (46, 47, 164) AND g.EventSubClass = 1 AND ISNULL(g.ObjectType, 0) <> 21587)
                           OR g.EventClass IN (102, 103, 104, 105, 106, 108, 109, 110, 152));
                    SET @used += N'TRACE ';
                END;
            END TRY
            BEGIN CATCH
                SET @err = CONCAT(@err + N'; ', N'TRACE: ', ERROR_MESSAGE());
            END CATCH;
        END;

        /* index maintenance noise (Ola / maintenance plans) */
        IF @skip_ix = 1
            DELETE #DdlNew WHERE action = 'ALTER' AND object_type = N'INDEX'
                              AND (sql_text IS NULL OR sql_text LIKE N'%REBUILD%' OR sql_text LIKE N'%REORGANIZE%');

        EXEC mon.usp_SaveDdlEvents;
        DROP TABLE #DdlNew;              /* usp_SnapshotObjects creates its own */

        /* ---- SNAPSHOT (every 15 minutes) ---- */
        IF @all = 1 OR CHARINDEX(N',SNAPSHOT,', @sources) > 0
        BEGIN
            EXEC mon.usp_SnapshotObjects;
            SET @used += N'SNAPSHOT ';
        END;
        IF @all = 1 OR CHARINDEX(N',ERRORLOG,', @sources) > 0
            SET @used += N'ERRORLOG ';

        IF @used = N''
            EXEC mon.usp_SetComponentStatus 'DDL_CAPTURE', 0, @started, 50000, @err;
        ELSE
        BEGIN
            EXEC mon.usp_SetComponentStatus 'DDL_CAPTURE', 1, @started;
            UPDATE mon.ComponentStatus SET last_error_message = LEFT(CONCAT(N'sources: ', RTRIM(@used),
                                                   CASE WHEN @err IS NOT NULL THEN CONCAT(N' | skipped: ', @err) END), 2000)
            WHERE component_name = 'DDL_CAPTURE';
        END;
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
