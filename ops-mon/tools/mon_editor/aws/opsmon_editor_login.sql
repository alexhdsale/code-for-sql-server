/* =============================================================================
   Least-privilege SQL login for MON Editor (instead of the RDS master login).
   Run on each instance as the RDS master user, then store the login in AWS Secrets Manager:
       aws secretsmanager create-secret --name prod/sql/opsmon --region us-east-1 ^
           --secret-string "{\"username\":\"opsmon_editor\",\"password\":\"<generated>\"}"
   (rotation: Secrets Manager "Amazon RDS SQL Server single user" rotation function).
   The editor reads only the [mon] schema. "Backups > Live" re-reads msdb and needs the
   master login; the default (stored data) works with this login.
   ============================================================================= */
USE [master];
GO
IF SUSER_ID(N'opsmon_editor') IS NULL
    CREATE LOGIN [opsmon_editor] WITH PASSWORD = N'<<GENERATE-A-LONG-PASSWORD>>', CHECK_POLICY = ON;
GO
USE [OPS];
GO
IF USER_ID(N'opsmon_editor') IS NULL
    CREATE USER [opsmon_editor] FOR LOGIN [opsmon_editor];
GO
GRANT SELECT  ON SCHEMA::mon TO [opsmon_editor];        -- every page
GRANT EXECUTE ON SCHEMA::mon TO [opsmon_editor];        -- usp_Show*, usp_AckIssue / ResolveIssue / MuteIssue, usp_CloseDisabledIssues
GRANT UPDATE  ON mon.DatabaseCheck TO [opsmon_editor];  -- check matrix
GRANT UPDATE  ON mon.ServerCheck   TO [opsmon_editor];  -- server checks
GRANT UPDATE  ON mon.Setting       TO [opsmon_editor];  -- settings and the global DIFF / Ola switches
GO
