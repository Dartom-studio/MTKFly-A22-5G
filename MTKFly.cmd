@echo off
rem MTKFly - FlymeOS reboot guard wrapper for SM-A226B (MediaTek)
rem Double-click: logo + menu.  Usage: MTKFly [keys]   e.g.  MTKFly -Diagnose
title MTKFly
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\MTKFly.ps1" %*
exit /b %errorlevel%
