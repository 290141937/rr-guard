@echo off
chcp 936 >nul
echo 将依次编译 Win7 64 位和 32 位两个版本...
call "%~dp0_build.cmd" x64 Windows7 Win7_x64
call "%~dp0_build.cmd" Win32 Windows7 Win7_x86
pause
