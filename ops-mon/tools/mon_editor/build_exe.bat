@echo off
rem Builds dist\MON-Editor.exe (single file, no console). Needs Python 3.10+ on the build PC only;
rem the PC that runs the exe needs only "Microsoft ODBC Driver 18 (or 17) for SQL Server".
setlocal
cd /d "%~dp0"
if not exist ".venv\Scripts\python.exe" (py -3 -m venv .venv || python -m venv .venv)
".venv\Scripts\python.exe" -m pip install --upgrade pip
".venv\Scripts\python.exe" -m pip install -r requirements.txt pyinstaller
".venv\Scripts\pyinstaller.exe" --noconfirm --clean --onefile --windowed --name MON-Editor ^
    --collect-submodules mon_editor --exclude-module tkinter run_app.py
echo.
echo Built: %~dp0dist\MON-Editor.exe
pause
