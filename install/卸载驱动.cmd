@echo off
chcp 936 >nul
setlocal enabledelayedexpansion
title 重启还原 - 卸载驱动

set SVC=SysRestoreDriver
set DST=%SystemRoot%\System32\drivers\SysRestoreDriver.sys

net session >nul 2>&1
if errorlevel 1 (
  echo   请右键本文件，选择“以管理员身份运行”。
  pause
  exit /b 1
)

echo.
echo   警告：卸载后所有磁盘将不再还原，改动会永久保留。
echo.
choice /c YN /m "确定要卸载重启还原驱动吗"
if errorlevel 2 exit /b 0

echo   [1/3] 停止并删除服务 ...
sc stop %SVC% >nul 2>&1
sc delete %SVC% >nul 2>&1

echo   [2/3] 从卷过滤链中移除 ...
powershell -NoProfile -ExecutionPolicy Bypass -Command "$k='HKLM:\SYSTEM\CurrentControlSet\Control\Class\{71a27cdd-812a-11d0-bec7-08002be2092f}'; $p=Get-ItemProperty -Path $k -Name UpperFilters -ErrorAction SilentlyContinue; if($p){ $v=@(@($p.UpperFilters) | Where-Object { $_ -ne 'SysRestoreDriver' }); if(@($v).Count -eq 0){ Remove-ItemProperty -Path $k -Name UpperFilters -ErrorAction SilentlyContinue } else { Set-ItemProperty -Path $k -Name UpperFilters -Value $v -Type MultiString } }"

echo   [3/3] 删除驱动文件 ...
if exist "%DST%" del /f /q "%DST%" >nul 2>&1

echo.
echo   已卸载。建议重启一次让系统彻底脱离过滤驱动。
echo.
choice /c YN /m "现在重启电脑吗"
if errorlevel 2 goto :eof
shutdown /r /t 8 /c "重启还原：卸载驱动后重启"
endlocal
