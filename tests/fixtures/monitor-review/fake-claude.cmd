@echo off
rem Fake claude launcher (.cmd, like the npm shim) for tests/monitor/family-review.Tests.ps1.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0fake-claude.ps1" %*
exit /b %ERRORLEVEL%
