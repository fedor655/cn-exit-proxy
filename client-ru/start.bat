@echo off
cd /d "%~dp0"
title SMBU Proxy (127.0.0.1:11080)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0run.ps1"
