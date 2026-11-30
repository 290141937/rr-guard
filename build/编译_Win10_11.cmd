@echo off
chcp 936 >nul
call "%~dp0_build.cmd" x64 Windows10 Win10_11_x64
pause
