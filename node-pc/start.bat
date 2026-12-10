@echo off
cd /d "%~dp0"
title CN Exit Node (Keep Open)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0node.ps1"
