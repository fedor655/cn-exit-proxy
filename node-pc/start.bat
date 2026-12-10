@echo off
cd /d "%~dp0"
title CN Exit Node (Keep Open)
:run
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0node.ps1"
if errorlevel 42 if not errorlevel 43 goto run
