@echo off
rem Builds dist\MON-Editor.exe (single file, no console). Needs Python 3.10+ on the build PC only;
rem the PC that runs the exe needs only "Microsoft ODBC Driver 18 (or 17) for SQL Server".
rem Ready-made exe (built by GitHub Actions): https://github.com/alexhdsale/code-for-sql-server/releases/latest
setlocal
cd /d "%~dp0"
if exist ".venv\Scripts\python.exe" goto deps
call "%~dp0_find_python.cmd"
if not defined PY (pause & exit /b 1)
%PY% -m venv .venv || (echo venv creation failed. & pause & exit /b 1)
:deps
".venv\Scripts\python.exe" -m pip install --upgrade pip || goto fail
".venv\Scripts\python.exe" -m pip install -r requirements.txt pyinstaller || goto fail
if exist "dist\MON-Editor.exe" del /q "dist\MON-Editor.exe"
".venv\Scripts\python.exe" -m PyInstaller --noconfirm --clean --onefile --windowed --name MON-Editor ^
    --collect-submodules mon_editor --collect-data botocore --exclude-module tkinter run_app.py || goto fail
if not exist "dist\MON-Editor.exe" goto fail
echo.
echo Built: %~dp0dist\MON-Editor.exe
pause
exit /b 0
:fail
echo.
echo BUILD FAILED - see the messages above. Nothing was built.
pause
exit /b 1
