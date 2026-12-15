# MON Editor (Python)

Desktop console for OPS.mon 5.9+ (2.0: install, self-fix, test emails, DDL audit, SQL deploy - see below), **laid out like the PowerShell MON Check Editor** (`tools/MON-CheckEditor.ps1`, still works):

- **Connection bar**: Server (saved profile or endpoint) · Login (AWS Secrets Manager secret / SQL login + password / Windows) · Trust server certificate · **Connect** · *Profiles...* (port, database, AWS profile / region, ODBC driver).
- **Action bar**: Filter · **Check selected** · **Uncheck selected** · Discard changes · Refresh (F5) · **APPLY (n)** (Ctrl+S).
- **Tabs** (same order): **Databases** (badge matrix, Last good CHECKDB, CHECKDB source) · **Server checks** · **Settings** · **Backup retention** (totals + per database/type, *Live* = msdb now) · **Ola CommandLog** (note + 4 grids) · **Emails** (4 grids) · **Change log** — plus two new ones: **Issues** (acknowledge / un-acknowledge / mute / resolve) and **Overview** (KPIs, global DIFF / Ola switches, collector health, last 7 days).
- **Badges** as in PowerShell: green **ON**, red **OFF**, grey **n/a** (not monitored, dropped, SIMPLE recovery for Log backup, or overridden by a global switch), orange frame **ON \*** = changed, not applied. Legend in the status bar.

Changes are staged and written only by APPLY: one transaction, optimistic concurrency (a row changed by someone else since it was loaded is not overwritten - nothing is saved), every change audited by the server triggers in `mon.CheckChangeLog`, and switching a check off closes its open issues immediately and silently (`mon.usp_CloseDisabledIssues`). Light theme by default (◐ = dark).

## For the team (2.7) - download, Connect with AWS, done

1. **Download** (always the newest): <https://github.com/alexhdsale/code-for-sql-server/releases/latest/download/MON-Editor.exe>.
   One file, no install, no admin rights, no Python, no AWS CLI. Needs the Microsoft ODBC Driver 17/18 for SQL Server
   (SSMS 19+ installs it). SmartScreen on an unsigned exe: *More info → Run anyway*.
2. **Connect with AWS ...** (top bar):
   1. *Sign in*: pick your AWS sign-in, or paste the AWS access portal URL (`https://<company>.awsapps.com/start`).
      A browser page asks you to confirm the code and **Allow** - MON Editor writes the AWS profiles itself.
   2. *Find SQL Servers* in the ticked accounts (Production / Stage / QA ...): endpoint and Secrets Manager login secret.
   3. Pick a server: **Connect** (saved in your server list), or copy its **connection string** - ODBC, ADO.NET / SSMS
      or sqlcmd - with the password hidden, or deliberately *with* it (clipboard cleared after 60 s).
3. **Team file (optional):** *Profiles... → Share with team ...* writes `mon_team.json` (servers + AWS sign-in settings,
   no passwords). Put it next to `MON-Editor.exe` in a shared folder, in `%APPDATA%\MON`, or point `MON_TEAM_CONFIG`
   at it: every start imports it when it changed (adds servers and AWS profiles, never removes or overwrites).
   Keep it inside the company - not in this public repository.
4. **Version:** title bar and status bar (bottom right, click = About: editor version, OPS.mon installer inside it,
   OPS.mon on the server). A newer release shows a *download* button in the status bar.

## Run

- **Option A – no Python (recommended):** download **MON-Editor.exe** from https://github.com/alexhdsale/code-for-sql-server/releases/latest and run it. GitHub Actions builds it on Windows after every change to `tools/mon_editor` and runs the tests first (`.github/workflows/mon-editor-exe.yml`). The exe is unsigned: if SmartScreen warns, choose *More info → Run anyway*.
- **Option B – run from source:** double-click `run_mon_editor.bat`. The first run creates a `.venv` folder and installs `requirements.txt`. If Python 3.10+ is missing, it offers to install Python 3.12 for your user with winget (no admin).
- **Option C – build the exe yourself:** `build_exe.bat` (same Python check) produces `dist\MON-Editor.exe`; it prints "BUILD FAILED" and stops if any step fails.

Either way, the PC needs **Microsoft ODBC Driver 18 (or 17) for SQL Server**. SSMS 19+ already installs driver 18. The app uses the newest driver it finds, or the one chosen in the profile.

## Login from AWS Secrets Manager (no Lambda)

The app calls `secretsmanager:GetSecretValue` directly, as **you**. It uses the AWS profile in the server profile: IAM Identity Center/SSO, access keys, or an EC2 instance role.

- **Password handling:** the password is kept in memory only, for at most 15 minutes. It is never written to disk.
- **Rotation:** after a rotation, the next Connect re-reads the secret. A "Login failed" also drops the cached copy automatically.
- **Who can connect:** IAM decides who may read the secret, and CloudTrail logs every read.

A Lambda that only returned the password would add infrastructure but no security, because the password would still reach the desktop. A Lambda that runs the SQL inside the VPC would make sense only if desktops must not reach port 1433. That can be added later behind the same `MonRepository` interface.

Supported secret formats: the RDS-managed master secret (`{"username","password"}`), the console's "Credentials for Amazon RDS database" secret (which also has `host` and `port`), or any JSON with user and password keys. If **Endpoint** is empty, the `host` from the secret is used.

Setup:

1. **Grant access.** Ask the AWS admin for `aws/iam_policy_read_mon_secret.json`, with your account, region and secret names filled in. Add `kms:Decrypt` if the secret uses a customer-managed KMS key.
2. **Sign in to AWS** with one of:
   - `aws configure sso` once, then `aws sso login --profile <name>` each day.
   - Access keys in `~/.aws/credentials`.
3. **Create the profile in MON Editor.** In **Switch server**, choose **+ New**:
   - Endpoint (or leave it empty to use the secret's `host`).
   - Database `OPS`.
   - Login: *AWS Secrets Manager*.
   - The secret's name or ARN. **Browse…** lists names only; it never reads values.
   - AWS profile and region.
   - Click **Test secret**, then **Connect**.
4. **Use a dedicated login (recommended).** Instead of the RDS master user, create a least-privilege login with `aws/opsmon_editor_login.sql` and store it as its own secret.

Server profiles are saved in `%APPDATA%\MON\mon_editor.json`. That file contains no passwords.

## All servers, no passwords (1.2)

- **Find servers** (top bar; or *Profiles… → Find all servers in AWS*) lists every SQL Server RDS instance in your AWS account and finds each one's login secret in Secrets Manager. It then adds them to the **Server** list.
  - Matching order: the RDS-managed master secret first, then a secret whose name or description contains the instance name (CDK style: `rds-inv-ms-mssql-prod` ↔ `/prod/cf-secretrds-rds-inv-ms-mssql-dbsecret`), then the secret's `host` / `dbInstanceIdentifier`.
  - Servers with OPS.mon installed are named after their `server_label` (e.g. `AB-PROD`); the others are named after the RDS instance.
  - Your own profiles keep their names and settings, and nothing is ever deleted.
- **Automatic at start-up:** MON Editor searches the AWS accounts it already knows (the AWS profile / region of your Secrets Manager profiles) and adds new servers on its own. The start-up search never opens a browser.
- **Expired AWS sign-in:** when the SSO session has expired, *Connect* / *Find servers* run `aws sso login --profile <profile>` for you. The browser opens the AWS access portal; if you are already signed in to the company login, one click on **Allow** is enough. No password is typed into MON Editor, ever. The CLI's refresh token keeps the session alive in between, so this happens at most once per SSO session (the IAM Identity Center session length, set by the AWS admin, typically 8–12 h).
- **Other AWS accounts (Stage, QA, Dev ...)** [2.2]: nothing to set up. *AWS accounts...* (top bar) lists every account your SSO sign-in can open, adds an AWS profile for each to `~/.aws/config` and *Find servers* searches the ticked ones. Untick an account you do not want searched. The role used is the same as your current one (e.g. DBA-Access) when the account has it; that role needs the same permissions there (below).
- **Permissions:** `rds:DescribeDBInstances`, `secretsmanager:ListSecrets`, `secretsmanager:GetSecretValue` (+ `kms:Decrypt` on the secrets' keys). Without `rds:DescribeDBInstances` the search falls back to Secrets Manager only (secrets whose value is a SQL Server login). Secret values are read only to match them and are never stored; only the secret NAME goes into the profile.

## MON Editor 2.0 - one exe for everything

The exe is the only tool you need: it installs OPS.mon, fixes it, deploys SQL, tests the emails and reads the secrets.

| Where | What |
|---|---|
| **Emails** tab → *Test emails* | One button per email: **Daily report (full)**, **Daily summary**, **tempdb check**, **Pending alerts** (the real OPS.mon mails rendered with `@PreviewOnly = 1`), **Sample: blocking / backup overdue / job failed / I/O pressure / disk space / resolved** (format tests) and **Delivery test**. *Preview first* shows the mail; *Send test* mails it with `[TEST]` in the subject to the address in *To* (empty = the list the real mail goes to). The status line follows the mail in `msdb` until it is **SENT** or **FAILED** (with the SMTP error). |
| Emails → **Recent / now** (2.3) | Window last 1–24 h: *What happened in the window* (issue changes, blocking, job failures, deadlocks, error log, CPU, failed logins, DDL of those hours only), *Current activity* (live blocking, requests, open transactions, tempdb, waits, CPU), or both in one mail. |
| Emails → **Recipients...** | Alerts / Daily report / Summary / tempdb lists, validated, saved at once (audited in the Change log). |
| Emails → **Mail setup...** | Database Mail profiles on the server; *Use selected profile*; or create the account + profile (copy the SMTP settings from another server, type only the SMTP password). Warns when `database mail xps` is off (RDS parameter group). |
| **Doctor** tab | Runs on every connect. Checks the two jobs, engine heartbeat, last install, DDL capture, Database Mail, failing collectors, version vs the installer in the exe. **Fix all** (and *Fix automatically on connect*) enables disabled MON jobs, starts a stopped engine, restarts DDL capture and Database Mail. **Install / upgrade OPS.mon** runs the installer built into the exe (asks only for the label of a new server). **Resume engine**, **Run self-test**. A server without OPS.mon (or without the OPS database) still connects and opens the Doctor. |
| **DDL changes** tab | Who created / altered / dropped what, in which database, when, from which host and application, with the statement. Filters: period, database, login (`*` wildcard). Sources (5.12.2, setting `ddl_sources`): MON XE session, other running XE sessions, SQL Server Audit, default trace (also logins / users / roles / permissions), error log, schema snapshot - the chip shows which are active. |
| **Deploy SQL** tab | Script editor (open / save .sql, or *Load OPS.mon installer*), tick one or many servers, **Deploy (F9)**: GO batches like SSMS, PRINT / error messages and the last result set per server, *Stop at first error*. A local log is kept in `%APPDATA%\MON\deploy-log.txt`. |
| **Settings** → Category **★ Important** | The ~25 settings people change most. |
| **Secret...** (top bar) | Re-reads the server's secret from AWS now (after a rotation / expiry), shows login, host, rotation, last changed / accessed dates, KMS key; *Copy password* (clipboard cleared after 30 s) for SSMS; *Reconnect with it*; *Use another secret*. |
| **Reports** tab (2.1) | Daily report, Daily summary, tempdb check, Pending alerts (the real mails, rendered now) and live pages: **Blocking now** (head blockers first, who waits, statements), **Activity now**, **Open issues**, **Backup retention**, **Config drift**, **DDL changes (24 h)**, **Server health**. *Auto-refresh* every 15 s – 5 min, *Save HTML*, *Open in browser*, *Email it*. |
| **Config drift** tab (2.1) | Watched database settings (recovery model, compatibility level, owner, page verify, auto close / shrink, read only, RCSI, snapshot isolation, user access): baseline vs now, since when, who last altered the database. Intended change: select and **Accept** as the new baseline. |
| **Runbooks** tab (2.4) | Runbook per check (first step, steps, fix template), **Run diagnosis** = `EXEC OPS.mon.usp_Diagnose` with a grid per result set, *Open fix in Deploy SQL*, save / email the result. Issues tab → **Diagnose / runbook** for the selected issue. |
| **Fleet** tab (2.4) | Every saved server: status, open critical / warning, engine, OPS.mon version, heartbeat; double-click to connect. |
| **Upgrade OPS.mon a → b** (action bar, 2.4) | Shown when this exe carries a newer OPS.mon than the server (or *Install* when missing): both versions, the generated script with the server label, Save script / Install now, output like SSMS (Results + Messages). Fleet → *Upgrade selected servers* for many at once. |
| **Help** tab (F1) | Every check: what it measures, why it matters, what to do, which setting tunes it; counters (log used %, log_reuse_wait, VLF, I/O latency, version store ...), email types, and the live settings of the connected server. |

On start the editor reconnects to the last server (AWS secret / Windows logins) and the Doctor repairs what it can.

## Tests (no SQL Server and no AWS account needed)

```
pip install -r requirements.txt pytest "moto[secretsmanager]"
python -m pytest tests            # 43 tests: reports, config drift, script runner / GO split, bundled installer, test emails, Doctor, Deploy, DDL page, secrets (moto), server discovery (moto RDS + Secrets Manager), automatic SSO sign-in, connection string, change set / SQL, apply + conflict, parallel loads on one connection, GUI pages (offscreen)
MON_SHOTS=docs_shots python -m pytest tests/test_gui.py   # also writes screenshots
```
