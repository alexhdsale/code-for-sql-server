@echo off
rem MON Editor - first run creates a private Python environment (.venv) next to this file.
rem No Python? Download MON-Editor.exe instead: https://github.com/alexhdsale/code-for-sql-server/releases/latest
setlocal
cd /d "%~dp0"
if exist ".venv\Scripts\pythonw.exe" goto run
call "%~dp0_find_python.cmd"
if not defined PY (pause & exit /b 1)
echo Creating Python environment with %PY% ...
%PY% -m venv .venv || (echo venv creation failed. & pause & exit /b 1)
".venv\Scripts\python.exe" -m pip install --upgrade pip >nul
".venv\Scripts\python.exe" -m pip install -r requirements.txt || (echo pip install failed. & rmdir /s /q .venv & pause & exit /b 1)
:run
start "" ".venv\Scripts\pythonw.exe" -m mon_editor
