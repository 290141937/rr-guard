@echo off
chcp 936 >nul
cd /d "%~dp0"
if not exist "%~dp0RRManager.ps1" (
  echo 找不到 RRManager.ps1，请确认整个文件夹完整。
  pause
  exit /b 1
)
powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0RRManager.ps1"
