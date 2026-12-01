@echo off
setlocal EnableExtensions DisableDelayedExpansion
rem ===========================================================================
rem  Launch Java 8 JAR (workaround)
rem  Starts a Jetty-based app (start.jar) from a network share with the newest
rem  Java 8 installed locally, for machines where double-clicking the .jar
rem  fails (broken .jar association, wrong Java version on PATH, etc.).
rem
rem  Exit codes: 1 = Java 8 not found, 2 = APP_HOME not set or unreachable,
rem              3 = JAR not found, otherwise the exit code from java.exe.
rem ===========================================================================

rem ---------------------------- SETTINGS -------------------------------------
set "APP_HOME=\\FOLDER-LOCATION"
set "APP_JAR=start.jar"
rem ---------------------------------------------------------------------------

rem --- Validate settings ---
if not defined APP_HOME goto :BadAppHome
set "APP_HOME=%APP_HOME:"=%"
if not defined APP_HOME goto :BadAppHome
if "%APP_HOME:~-1%"=="\" set "APP_HOME=%APP_HOME:~0,-1%"
if /i "%APP_HOME%"=="\\FOLDER-LOCATION" goto :BadAppHome
set "APP_JAR=%APP_JAR:"=%"
if not "%APP_JAR:\=%"=="%APP_JAR%" (
    echo APP_JAR must be a file name only, not a path.
    pause
    exit /b 3
)

rem --- Find the newest Java 8 (64-bit preferred on a tie) ---
set "JAVA_EXE="
set "JAVA_UPDATE=-1"
if defined ProgramW6432 (set "PF64=%ProgramW6432%") else set "PF64=%ProgramFiles%"
set "PF32=%ProgramFiles(x86)%"

for /d %%J in ("%PF64%\Java\jdk1.8*" "%PF64%\Java\jdk-1.8*" "%PF64%\Java\jre1.8*" "%PF64%\Java\jre-1.8*") do call :Consider "%%~fJ"
if defined PF32 for /d %%J in ("%PF32%\Java\jdk1.8*" "%PF32%\Java\jdk-1.8*" "%PF32%\Java\jre1.8*" "%PF32%\Java\jre-1.8*") do call :Consider "%%~fJ"

if not defined JAVA_EXE (
    echo Java 8 was not found on this computer.
    echo Please install Java 8 or contact IT.
    pause
    exit /b 1
)
if "%JAVA_UPDATE%"=="0" (echo Using Java 8: "%JAVA_EXE%") else echo Using Java 8 Update %JAVA_UPDATE%: "%JAVA_EXE%"

rem --- Change to the app folder. pushd maps a temporary drive letter for UNC
rem     paths; cd /d cannot change to a \\server\share path. ---
pushd "%APP_HOME%" 2>nul || (
    echo Cannot open "%APP_HOME%".
    echo Check the network or VPN connection and your access to the share.
    pause
    exit /b 2
)

if not exist "%APP_JAR%" (
    echo "%APP_JAR%" was not found in "%APP_HOME%".
    popd
    pause
    exit /b 3
)

"%JAVA_EXE%" "-Djetty.home=%APP_HOME%" -jar "%APP_HOME%\%APP_JAR%"
set "RC=%ERRORLEVEL%"
popd

if not "%RC%"=="0" echo The application exited with code %RC%.
pause
endlocal & exit /b %RC%


:BadAppHome
echo APP_HOME is not set. Edit the SETTINGS section of this file.
pause
exit /b 2


rem ---------------------------------------------------------------------------
rem :Consider "<Java home folder>"
rem  Keeps the candidate if it has bin\java.exe and a higher update number
rem  than the current pick. The update comes from the folder name
rem  (jre1.8.0_481) or, for folders like jre-1.8, from the "release" file.
rem ---------------------------------------------------------------------------
:Consider
set "CAND_HOME=%~1"
if not exist "%CAND_HOME%\bin\java.exe" exit /b 0
set "CAND_VER="
for /f "tokens=2 delims=_" %%U in ("%~nx1") do set "CAND_VER=%%U"
if not defined CAND_VER if exist "%CAND_HOME%\release" (
    for /f "usebackq tokens=2 delims=_" %%U in (`findstr /b /c:"JAVA_VERSION=" "%CAND_HOME%\release"`) do set "CAND_VER=%%U"
)
if defined CAND_VER set "CAND_VER=%CAND_VER:"=%"
if not defined CAND_VER set "CAND_VER=0"

rem Digits only, at most 6 of them; anything else counts as unknown (0).
for /f "delims=0123456789" %%X in ("%CAND_VER%") do set "CAND_VER=0"
if not "%CAND_VER:~6%"=="" set "CAND_VER=0"

rem Drop leading zeros so set /a and if GTR do not read the value as octal.
:StripZero
if "%CAND_VER:~0,1%"=="0" if not "%CAND_VER%"=="0" (
    set "CAND_VER=%CAND_VER:~1%"
    goto :StripZero
)

if %CAND_VER% GTR %JAVA_UPDATE% (
    set "JAVA_EXE=%CAND_HOME%\bin\java.exe"
    set "JAVA_UPDATE=%CAND_VER%"
)
exit /b 0
