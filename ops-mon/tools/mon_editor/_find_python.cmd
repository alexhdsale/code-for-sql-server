@echo off
rem Sets PY to a working Python 3.10+ (py launcher, python on PATH, or a per-user install).
rem If none is found, offers to install Python 3.12 for the current user with winget.
set "PY="
for %%C in ("py -3" "python" "%LocalAppData%\Programs\Python\Python313\python.exe" "%LocalAppData%\Programs\Python\Python312\python.exe" "%LocalAppData%\Programs\Python\Python311\python.exe" "%LocalAppData%\Programs\Python\Python310\python.exe") do (
    if not defined PY (
        %%~C -c "import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)" >nul 2>&1 && set "PY=%%~C"
    )
)
if defined PY goto :eof
echo.
echo Python 3.10+ was not found on this PC.
echo   Option 1: download MON-Editor.exe (no Python needed):
echo             https://github.com/alexhdsale/code-for-sql-server/releases/latest
echo   Option 2: install Python 3.12 now for your user only (winget, no admin).
echo.
where winget >nul 2>&1 || (echo winget not available - install Python from https://www.python.org/downloads/ ^(tick "Add python.exe to PATH"^) & goto :eof)
choice /c YN /m "Install Python 3.12 with winget now"
if errorlevel 2 goto :eof
winget install -e --id Python.Python.3.12 --scope user --accept-package-agreements --accept-source-agreements
if exist "%LocalAppData%\Programs\Python\Python312\python.exe" set "PY=%LocalAppData%\Programs\Python\Python312\python.exe"
goto :eof
