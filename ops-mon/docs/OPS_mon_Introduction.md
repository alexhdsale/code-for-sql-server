# OPS.mon — SQL Server monitoring, alerting and self-healing

*Introduction for managers and DBAs · OPS.mon 5.13 · MON Editor 2.4*

## 1. In one paragraph

OPS.mon watches every SQL Server we run on Amazon RDS (and anywhere else) around the clock, tells the right people **only when something changes**, explains **what to do next**, and **repairs itself** when its own parts stop. It runs inside each SQL Server — no extra servers, agents, licences or cloud services — and the whole team operates it from one Windows program, **MON Editor**, that finds every server in every AWS account and signs in without passwords.

## 2. Why we built it

| Before | With OPS.mon |
|---|---|
| Problems found by users ("the app is slow", "the report did not arrive") | Found in minutes: blocking every 30 s, everything else every 5 min |
| Many noisy emails, the same alert again and again | Change-only: one mail when a problem opens, escalates or resolves |
| An alert says *what*, not *why* or *what to do* | Every alert: next step + one command that returns the live data; a runbook per check |
| Backups "probably fine" | Backup age, retention depth and restore-chain breaks checked for every database |
| Who changed the database? | Every schema / security change recorded with who, when, from where, statement |
| Each server set up by hand, passwords shared | One exe installs, upgrades and fixes every server; logins come from AWS Secrets Manager |

## 3. What it watches

* **Recoverability** — FULL / DIFF / LOG backup age, backup history depth, LOG chain breaks after the newest FULL (point-in-time restore), CHECKDB age, RDS backup tasks.
* **Availability** — database state, restarts / failovers, SQL Agent job failures and late maintenance jobs, Database Mail.
* **Performance** — blocking (head blocker, statement, owner), long queries, old open transactions, deadlocks, CPU, memory grants, storage I/O latency, tempdb.
* **Capacity** — transaction log fullness and its cause, file growth limits, virtual log files, disk space.
* **Change and security** — configuration drift (recovery model, compatibility level, owner, RCSI …), every DDL / permission / login / role change, failed-login bursts.

30+ checks, each switchable per database or per server, with thresholds the DBA team owns.

## 4. How it works

* Inside each SQL Server: database **OPS**, schema **mon**, two SQL Agent jobs.
  * **MON - Engine** loops continuously: samples blocking every 30 seconds; every 5 minutes collects, evaluates all checks into *issues* and mails only what changed.
  * **MON - Digest & Watchdog** runs hourly: daily report / summary, tempdb check, data purge, the dead-man switch for the engine, and **self-healing** (re-enables jobs, restarts the engine, DDL capture and Database Mail).
* Every finding is an **issue** with a life cycle: *New → Acknowledged / Muted → Resolved*. Acknowledged issues do not send reminders; the person and note are recorded.
* Everything is **audited**: who changed which check or setting, every repair, every schema change.

## 5. What people receive

| Email | When | Who |
|---|---|---|
| **Alert** | an issue opens, escalates or resolves (critical by default). Shows the next step and `EXEC OPS.mon.usp_Diagnose @IssueKey = N'…'` | on-call DBAs |
| **Daily report / summary** | once a day: full report when something is open, a short "all good" summary otherwise | DBA team, leads |
| **tempdb check** | only when yesterday had a tempdb problem | DBA team |
| **Weekly heartbeat** | proof that monitoring itself is alive | DBA team |
| **On demand** | last 1–24 hours, or current activity, from MON Editor in one click | anyone |

## 6. MON Editor — one tool for the team

* **Finds every server**: all SQL Server instances in every AWS account of your sign-in (Production, Stage, QA …) with their login secrets. No passwords are typed or stored; an expired AWS sign-in is one click in the browser.
* **Fleet view**: every server's status on one screen.
* **Doctor**: checks and fixes OPS.mon on connect; installs or upgrades it from the exe.
* **Issues, Diagnose and Runbooks**: from an issue to live data and a fix template in two clicks; fixes are never run automatically.
* **Reports in real time**: blocking now, activity now, last 6 hours, backup retention, configuration drift, DDL changes — save, open in a browser, or email.
* **Deploy SQL**: one script to one or many servers, results per server.
* **Checks, settings, recipients, mail setup**: all editable, every change audited.

## 7. Value

* **Less downtime** — blocking, full logs, failed jobs and storage pressure are caught early, with the owner of the problem named in the alert.
* **Proven recoverability** — backups and restore chains are checked continuously, not assumed.
* **Less noise, faster fixes** — change-only alerts, runbooks and one-command diagnosis shorten the time from alert to action.
* **Audit and accountability** — who changed what and when, for configuration, permissions and schema.
* **Low cost** — no licences, no servers, no cloud services; the code is in our repository and fully transparent.

## 8. Rollout status and next steps

1. **Production**: MS-APP-PROD running; remaining production servers are installed from MON Editor (Doctor → Install) after their Database Mail profile is set (Emails → Mail setup).
2. **Stage and QA**: found automatically through *AWS accounts*; install the same way to catch problems before production.
3. **Team onboarding**: each DBA downloads MON-Editor.exe and runs `aws configure sso` once.
4. **Agree** recipients, alert severity and on-call ownership (acknowledge within an agreed time).

**Links** — Complete guide: `ops-mon/docs/OPS_mon_Complete_Guide.md` · Runbooks: `ops-mon/docs/OPS_mon_Runbooks.md` · Download: <https://github.com/alexhdsale/code-for-sql-server/releases/latest/download/MON-Editor.exe>
