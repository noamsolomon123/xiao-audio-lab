@echo off
rem XIAO AUDIO LAB launcher: update from GitHub (git pull --ff-only), then start XIAO-AUDIO-LAB.bat.
rem Runs from a temp copy, so a pull that changes this very file cannot confuse cmd.
setlocal
if "%XAL_START_COPY%"=="1" goto main
set "XAL_REPO=%~dp0"
set "XAL_START_COPY=1"
copy /y "%~f0" "%TEMP%\xal-start.bat" >nul 2>&1
if errorlevel 1 goto main
call "%TEMP%\xal-start.bat" %*
exit /b

:main
if not defined XAL_REPO set "XAL_REPO=%~dp0"
cd /d "%XAL_REPO%"
set "GIT_TERMINAL_PROMPT=0"
where git >nul 2>&1
if errorlevel 1 (
  echo git not found - starting the local copy without updating.
  goto run
)
echo Checking GitHub for a newer version...
git pull --ff-only -q >nul 2>&1
if errorlevel 1 (
  echo Could not update ^(offline or local changes^) - starting the local copy.
) else (
  echo Up to date.
)
:run
call "%XAL_REPO%XIAO-AUDIO-LAB.bat" %*