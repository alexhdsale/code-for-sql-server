/* =============================================================================
   SECTION 13b  -  SELF-HEALING  [5.12]
   mon.usp_SelfHeal checks the moving parts of OPS.mon and repairs what is safe to repair:
     * MON - Engine / MON - Digest & Watchdog job disabled      -> enabled again (unless engine_enabled = 0)
     * engine heartbeat stale (job not looping)                -> MON - Engine started
     * DDL capture session MON_DDL missing / stopped           -> re-created / started
     * Database Mail queue stopped                             -> sysmail_start_sp
   It only REPORTS what needs a person (failed install, engine paused on purpose, mail failures,
   collectors that keep failing). Runs every hour from MON - Digest & Watchdog; MON Editor calls it
   from the Doctor (@Fix = 0 = diagnose only). Every repair is written to mon.SelfHealLog.
   ============================================================================= */

IF OBJECT_ID(N'mon.SelfHealLog', N'U') IS NULL
BEGIN
    CREATE TABLE mon.SelfHealLog
    (
        self_heal_id  bigint         IDENTITY(1,1) NOT NULL CONSTRAINT PK_mon_SelfHealLog PRIMARY KEY,
        action_utc    datetime2(0)   NOT NULL CONSTRAINT DF_mon_SHL_Utc DEFAULT SYSUTCDATETIME(),
        check_name    varchar(40)    NOT NULL,
        action        nvarchar(400)  NOT NULL,
        succeeded     bit            NOT NULL,
        detail        nvarchar(2000) NULL,
        done_by       sysname        NOT NULL CONSTRAINT DF_mon_SHL_By DEFAULT ORIGINAL_LOGIN()
    );
END;
GO

CREATE OR ALTER PROCEDURE mon.usp_SelfHeal
    @Fix   bit = 1,          /* 0 = diagnose only */
    @Quiet bit = 0           /* 1 = no result set (watchdog) */
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    DECLARE @R TABLE (seq int IDENTITY(1,1), check_name varchar(40), status varchar(10), detail nvarchar(2000), hint nvarchar(1000));
    DECLARE @engine_on bit = ISNULL(mon.fn_SettingInt('engine_enabled'), 1),
            @stale int = ISNULL(mon.fn_SettingInt('collector_stale_minutes'), 15),
            @beat datetime2(3), @job sysname, @en tinyint, @running bit, @msg nvarchar(2000),
            @src varchar(10), @note nvarchar(400), @last_status varchar(20), @last_ver varchar(20);

    /* 1. the two Agent jobs */
    DECLARE j CURSOR LOCAL FAST_FORWARD FOR SELECT n FROM (VALUES (N'MON - Engine'), (N'MON - Digest & Watchdog')) AS v(n);
    OPEN j; FETCH NEXT FROM j INTO @job;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @en = NULL;
        SELECT @en = enabled FROM msdb.dbo.sysjobs WHERE name = @job;
        IF @en IS NULL
            INSERT @R(check_name, status, detail, hint) VALUES ('JOB', 'ERROR', CONCAT(@job, N' does not exist'), N'Run the installer (MON Editor: Doctor > Install / upgrade).');
        ELSE IF @en = 1
            INSERT @R(check_name, status, detail) VALUES ('JOB', 'OK', CONCAT(@job, N' enabled'));
        ELSE IF @engine_on = 0 AND @job = N'MON - Engine'
            INSERT @R(check_name, status, detail, hint) VALUES ('JOB', 'WARN', CONCAT(@job, N' disabled (engine paused: engine_enabled = 0)'), N'Resume the engine.');
        ELSE IF @Fix = 1
        BEGIN
            BEGIN TRY
                EXEC msdb.dbo.sp_update_job @job_name = @job, @enabled = 1;
                INSERT @R(check_name, status, detail) VALUES ('JOB', 'FIXED', CONCAT(@job, N' was disabled - enabled again'));
                INSERT mon.SelfHealLog(check_name, action, succeeded) VALUES ('JOB', CONCAT(N'enabled ', @job), 1);
            END TRY
            BEGIN CATCH
                SET @msg = ERROR_MESSAGE();
                INSERT @R(check_name, status, detail) VALUES ('JOB', 'ERROR', CONCAT(@job, N' disabled; enable failed: ', @msg));
                INSERT mon.SelfHealLog(check_name, action, succeeded, detail) VALUES ('JOB', CONCAT(N'enable ', @job), 0, @msg);
            END CATCH;
        END
        ELSE
            INSERT @R(check_name, status, detail, hint) VALUES ('JOB', 'ERROR', CONCAT(@job, N' is disabled'), N'Fix enables it.');
        FETCH NEXT FROM j INTO @job;
    END;
    CLOSE j; DEALLOCATE j;

    /* 2. engine heartbeat */
    SELECT TOP (1) @beat = last_heartbeat_utc FROM mon.EngineRun ORDER BY engine_run_id DESC;
    IF @engine_on = 0
        INSERT @R(check_name, status, detail, hint) VALUES ('ENGINE', 'WARN', N'Engine paused (engine_enabled = 0): no checks, no alerts.',
                   N'Resume it when the last install passed its self-test (MON Editor: Doctor > Resume engine).');
    ELSE IF @beat IS NOT NULL AND @beat >= DATEADD(MINUTE, -@stale, SYSUTCDATETIME())
        INSERT @R(check_name, status, detail) VALUES ('ENGINE', 'OK', CONCAT(N'heartbeat ', DATEDIFF(SECOND, @beat, SYSUTCDATETIME()), N' s ago'));
    ELSE
    BEGIN
        SET @running = CASE WHEN EXISTS (SELECT 1 FROM msdb.dbo.sysjobs AS jj JOIN msdb.dbo.sysjobactivity AS a ON a.job_id = jj.job_id
                                         WHERE jj.name = N'MON - Engine' AND a.start_execution_date >= DATEADD(HOUR, -2, GETDATE())
                                           AND a.stop_execution_date IS NULL) THEN 1 ELSE 0 END;
        IF @Fix = 1 AND @running = 0
        BEGIN
            BEGIN TRY
                EXEC msdb.dbo.sp_start_job @job_name = N'MON - Engine';
                INSERT @R(check_name, status, detail) VALUES ('ENGINE', 'FIXED', CONCAT(N'no heartbeat since ', ISNULL(CONVERT(varchar(19), @beat, 120), 'never'), N' UTC - MON - Engine started'));
                INSERT mon.SelfHealLog(check_name, action, succeeded) VALUES ('ENGINE', N'started MON - Engine (stale heartbeat)', 1);
            END TRY
            BEGIN CATCH
                SET @msg = ERROR_MESSAGE();
                INSERT @R(check_name, status, detail) VALUES ('ENGINE', 'ERROR', CONCAT(N'stale heartbeat; start failed: ', @msg));
                INSERT mon.SelfHealLog(check_name, action, succeeded, detail) VALUES ('ENGINE', N'start MON - Engine', 0, @msg);
            END CATCH;
        END
        ELSE
            INSERT @R(check_name, status, detail, hint) VALUES ('ENGINE', 'ERROR',
                   CONCAT(N'no heartbeat since ', ISNULL(CONVERT(varchar(19), @beat, 120), 'never'), N' UTC', CASE WHEN @running = 1 THEN N' although the job is running (blocked?)' ELSE N'' END),
                   N'Fix starts MON - Engine; check the job history if it keeps stopping.');
    END;

    /* 3. last install */
    SELECT TOP (1) @last_status = status, @last_ver = version FROM mon.ReleaseHistory ORDER BY release_id DESC;
    IF @last_status = 'FAILED'
        INSERT @R(check_name, status, detail, hint) VALUES ('INSTALL', 'ERROR', CONCAT(N'last install ', @last_ver, N' FAILED its self-test'),
                   N'See the self-test errors (MON Editor: Doctor); usually the Database Mail profile. Fix it and re-run the installer.');
    ELSE IF @last_status = 'INSTALLING'
        INSERT @R(check_name, status, detail) VALUES ('INSTALL', 'WARN', CONCAT(N'install ', @last_ver, N' is running or was interrupted'));
    ELSE
        INSERT @R(check_name, status, detail) VALUES ('INSTALL', 'OK', CONCAT(N'OPS.mon ', @last_ver, N' ', @last_status));

    /* 4. DDL capture */
    IF OBJECT_ID(N'mon.usp_EnsureDdlCapture', N'P') IS NOT NULL
    BEGIN
        DECLARE @was_running bit = CASE WHEN EXISTS (SELECT 1 FROM sys.dm_xe_sessions WHERE name = N'MON_DDL') THEN 1 ELSE 0 END;
        IF @Fix = 1
        BEGIN
            BEGIN TRY
                EXEC mon.usp_EnsureDdlCapture @Source = @src OUTPUT, @Note = @note OUTPUT;
            END TRY
            BEGIN CATCH
                SELECT @src = 'NONE', @note = ERROR_MESSAGE();
            END CATCH;
            IF @src = 'XE' AND @was_running = 0
            BEGIN
                INSERT @R(check_name, status, detail) VALUES ('DDL', 'FIXED', N'DDL session MON_DDL was not running - started');
                INSERT mon.SelfHealLog(check_name, action, succeeded) VALUES ('DDL', N'started XE session MON_DDL', 1);
            END
            ELSE
                INSERT @R(check_name, status, detail) VALUES ('DDL', CASE WHEN @src IN ('XE', 'TRACE', 'OFF') THEN 'OK' ELSE 'WARN' END,
                       CONCAT(N'DDL tracking: ', @src, CASE WHEN @note IS NOT NULL THEN CONCAT(N' - ', @note) ELSE N'' END));
        END
        ELSE
            INSERT @R(check_name, status, detail) VALUES ('DDL', CASE WHEN @was_running = 1 THEN 'OK' ELSE 'WARN' END,
                   CASE WHEN @was_running = 1 THEN N'DDL session MON_DDL running' ELSE N'DDL session MON_DDL not running (or default-trace mode)' END);
    END;

    /* 5. Database Mail queue + failures */
    BEGIN TRY
        DECLARE @mail TABLE (status nvarchar(20));
        INSERT @mail EXEC msdb.dbo.sysmail_help_status_sp;
        IF EXISTS (SELECT 1 FROM @mail WHERE status = N'STOPPED')
        BEGIN
            IF @Fix = 1
            BEGIN
                EXEC msdb.dbo.sysmail_start_sp;
                INSERT @R(check_name, status, detail) VALUES ('MAIL', 'FIXED', N'Database Mail was STOPPED - started');
                INSERT mon.SelfHealLog(check_name, action, succeeded) VALUES ('MAIL', N'sysmail_start_sp', 1);
            END
            ELSE
                INSERT @R(check_name, status, detail, hint) VALUES ('MAIL', 'ERROR', N'Database Mail is STOPPED', N'Fix starts it (sysmail_start_sp).');
        END
        ELSE
            INSERT @R(check_name, status, detail) VALUES ('MAIL', 'OK', N'Database Mail started');
    END TRY
    BEGIN CATCH
        INSERT @R(check_name, status, detail) VALUES ('MAIL', 'WARN', CONCAT(N'Database Mail status not readable: ', ERROR_MESSAGE()));
    END CATCH;
    BEGIN TRY
        DECLARE @failed int = (SELECT COUNT(*) FROM msdb.dbo.sysmail_faileditems WHERE send_request_date >= DATEADD(DAY, -1, GETDATE()));
        IF @failed > 0
            INSERT @R(check_name, status, detail, hint) VALUES ('MAIL', 'WARN', CONCAT(@failed, N' mail(s) failed in the last 24 h'),
                       N'msdb.dbo.sysmail_event_log has the SMTP error (credentials / server / port).');
    END TRY
    BEGIN CATCH
    END CATCH;

    /* 6. collectors that keep failing */
    INSERT @R(check_name, status, detail, hint)
    SELECT 'COLLECTOR', 'WARN', LEFT(CONCAT(component_name, N': ', consecutive_failures, N' failures - ', last_error_message), 2000),
           N'Usually permissions or a dropped object; the message says which.'
    FROM mon.ComponentStatus WHERE consecutive_failures >= 3;

    IF @Quiet = 0
        SELECT check_name, status, detail, hint FROM @R
        ORDER BY CASE status WHEN 'ERROR' THEN 0 WHEN 'FIXED' THEN 1 WHEN 'WARN' THEN 2 ELSE 3 END, seq;
END;
GO
