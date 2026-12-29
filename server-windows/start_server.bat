@echo off
setlocal EnableDelayedExpansion
title DuoScreen Server (Windows)
cd /d "%~dp0"

echo ========================================================
echo   DuoScreen - Windows PC Server Launcher
echo ========================================================
echo.

REM Locate Python 3
set "PY_CMD="
where python >nul 2>nul
if %errorlevel%==0 (
    set "PY_CMD=python"
) else (
    where py >nul 2>nul
    if %errorlevel%==0 (
        set "PY_CMD=py -3"
    )
)

if "%PY_CMD%"=="" (
    echo [ERROR] Python 3 was not found in PATH.
    echo Please install Python 3.10+ from https://www.python.org/downloads/
    echo and check "Add Python to PATH" during installation.
    pause
    exit /b 1
)

for /f "tokens=*" %%i in ('%PY_CMD% -c "import sys; print(sys.version.split()[0])"') do set "PY_VER=%%i"
echo [INFO] Detected Python %PY_VER%

REM Create virtual environment if missing
if not exist ".venv\Scripts\python.exe" (
    echo [INFO] Creating virtual environment in .venv ...
    %PY_CMD% -m venv .venv
    if errorlevel 1 (
        echo [ERROR] Failed to create virtual environment.
        pause
        exit /b 1
    )
)

call ".venv\Scripts\activate.bat"
if errorlevel 1 (
    echo [ERROR] Failed to activate virtual environment.
    pause
    exit /b 1
)

REM Check whether dependencies are already installed for current requirements.txt
set "REQ_HASH_FILE=.venv\.req_stamp"
set "NEED_INSTALL=1"
if exist "%REQ_HASH_FILE%" (
    for /f "tokens=*" %%h in ('certutil -hashfile requirements.txt SHA256 ^| findstr /R "^[0-9a-fA-F][0-9a-fA-F]*$"') do (
        set "CUR_HASH=%%h"
    )
    set /p OLD_HASH=<"%REQ_HASH_FILE%"
    if "!CUR_HASH!"=="!OLD_HASH!" (
        set "NEED_INSTALL=0"
    )
)

if "!NEED_INSTALL!"=="1" (
    echo [INFO] Installing/updating required packages...
    python -m pip install --upgrade pip --quiet
    python -m pip install -r requirements.txt
    if errorlevel 1 (
        echo [ERROR] Package installation failed. Check your internet connection.
        pause
        exit /b 1
    )
    for /f "tokens=*" %%h in ('certutil -hashfile requirements.txt SHA256 ^| findstr /R "^[0-9a-fA-F][0-9a-fA-F]*$"') do (
        echo %%h>"%REQ_HASH_FILE%"
    )
    echo [INFO] Dependencies installed successfully.
) else (
    echo [INFO] Dependencies up to date.
)

echo [INFO] Starting DuoScreen Server GUI...
echo.
python server_gui.py
set "EXIT_CODE=%errorlevel%"

if not "%EXIT_CODE%"=="0" (
    echo.
    echo [ERROR] Server exited with code %EXIT_CODE%.
    pause
)

endlocal
exit /b %EXIT_CODE%
