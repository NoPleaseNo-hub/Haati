@echo off
setlocal
set "HAATI_CALLER_CWD=%CD%"
set "REPO_ROOT=%~dp0"
pushd "%REPO_ROOT%"

set "ODIN_BIN="
if exist "%REPO_ROOT%tools\odin\odin.exe" (
	set "ODIN_ROOT=%REPO_ROOT%tools\odin"
	set "ODIN_BIN=%REPO_ROOT%tools\odin\odin.exe"
) else if defined ODIN_ROOT (
	if exist "%ODIN_ROOT%\odin.exe" set "ODIN_BIN=%ODIN_ROOT%\odin.exe"
)
if "%ODIN_BIN%"=="" set "ODIN_BIN=odin.exe"

if "%~1"=="" (
	"%ODIN_BIN%" run tools/haati -- help
) else (
	"%ODIN_BIN%" run tools/haati -- %*
)
set "EXIT_CODE=%ERRORLEVEL%"
popd
exit /b %EXIT_CODE%
