# MON Editor (Python)

Desktop console for OPS.mon 5.9+, **laid out like the PowerShell MON Check Editor** (`tools/MON-CheckEditor.ps1`, still works):

- **Connection bar**: Server (saved profile or endpoint) · Login (AWS Secrets Manager secret / SQL login + password / Windows) · Trust server certificate · **Connect** · *Profiles...* (port, database, AWS profile / region, ODBC driver).
- **Action bar**: Filter · **Check selected** · **Uncheck selected** · Discard changes · Refresh (F5) · **APPLY (n)** (Ctrl+S).
- **Tabs** (same order): **Databases** (badge matrix, Last good CHECKDB, CHECKDB source) · **Server checks** · **Settings** · **Backup retention** (totals + per database/type, *Live* = msdb now) · **Ola CommandLog** (note + 4 grids) · **Emails** (4 grids) · **Change log** — plus two new ones: **Issues** (acknowledge / un-acknowledge / mute / resolve) and **Overview** (KPIs, global DIFF / Ola switches, collector health, last 7 days).
- **Badges** as in PowerShell: green **ON**, red **OFF**, grey **n/a** (not monitored, dropped, SIMPLE recovery for Log backup, or overridden by a global switch), orange frame **ON \*** = changed, not applied. Legend in the status bar.

Changes are staged and written only by APPLY: one transaction, optimistic concurrency (a row changed by someone else since it was loaded is not overwritten - nothing is saved), every change audited by the server triggers in `mon.CheckChangeLog`, and switching a check off closes its open issues immediately and silently (`mon.usp_CloseDisabledIssues`). Light theme by default (◐ = dark).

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

## Tests (no SQL Server and no AWS account needed)

```
pip install -r requirements.txt pytest "moto[secretsmanager]"
python -m pytest tests            # 25 tests: secrets (moto), connection string, change set / SQL, apply + conflict, parallel loads on one connection, GUI pages (offscreen)
MON_SHOTS=docs_shots python -m pytest tests/test_gui.py   # also writes screenshots
```
