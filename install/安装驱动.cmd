@echo off
chcp 936 >nul
setlocal enabledelayedexpansion
title 重启还原 - 安装驱动

set SVC=SysRestoreDriver
set SRC=%~dp0SysRestoreDriver.sys
set DST=%SystemRoot%\System32\drivers\SysRestoreDriver.sys
set CLS=HKLM\SYSTEM\CurrentControlSet\Control\Class\{71a27cdd-812a-11d0-bec7-08002be2092f}

net session >nul 2>&1
if errorlevel 1 (
  echo.
  echo   请右键本文件，选择“以管理员身份运行”。
  echo.
  pause
  exit /b 1
)

if not exist "%SRC%" (
  echo.
  echo   [错误] 同目录下找不到 SysRestoreDriver.sys
  echo   请先运行 build\编译_Win10_11.cmd 或 build\编译_Win7.cmd 编译驱动。
  echo.
  pause
  exit /b 1
)

echo.
echo   [1/4] 复制驱动文件到系统目录 ...
copy /y "%SRC%" "%DST%" >nul
if errorlevel 1 (
  echo   [错误] 复制失败，请确认杀毒软件没有拦截。
  pause
  exit /b 1
)

echo   [2/4] 注册驱动服务 ...
sc stop %SVC% >nul 2>&1
sc delete %SVC% >nul 2>&1
sc create %SVC% type= kernel start= boot error= normal group= "Storage Volume Filters" binPath= System32\drivers\SysRestoreDriver.sys DisplayName= "RRGuard 重启还原驱动" >nul
if errorlevel 1 (
  echo   [错误] 注册服务失败。
  pause
  exit /b 1
)

echo   [3/4] 注册为卷过滤驱动（挂到所有磁盘卷）...
powershell -NoProfile -ExecutionPolicy Bypass -Command "$k='HKLM:\SYSTEM\CurrentControlSet\Control\Class\{71a27cdd-812a-11d0-bec7-08002be2092f}'; $v=@(); $p=Get-ItemProperty -Path $k -Name UpperFilters -ErrorAction SilentlyContinue; if($p){ $v=@($p.UpperFilters) }; if($v -notcontains 'SysRestoreDriver'){ $v=@($v)+'SysRestoreDriver'; Set-ItemProperty -Path $k -Name UpperFilters -Value $v -Type MultiString }"
if errorlevel 1 (
  echo   [错误] 写入卷过滤注册表失败。
  pause
  exit /b 1
)

echo   [4/4] 检查驱动签名 / 测试模式 ...
bcdedit /enum {current} | findstr /i "testsigning" | findstr /i "Yes" >nul
if errorlevel 1 (
  if exist "%~dp0RRCert.cer" (
    certutil -addstore -f root "%~dp0RRCert.cer" >nul
    certutil -addstore -f TrustedPublisher "%~dp0RRCert.cer" >nul
    bcdedit /set testsigning on >nul
    echo   已导入测试证书，并开启“测试签名模式”。
    echo   注意：测试模式下桌面右下角会显示水印，属正常现象。
  ) else (
    echo   [提示] 未找到 RRCert.cer。
    echo   如果驱动没有正式数字签名，Windows 会拒绝加载，请先运行“开启测试签名.cmd”。
  )
)

echo.
echo   安装完成。驱动会在下次重启时加载。
echo   重启后打开“点我运行.bat”，勾选要保护的磁盘并点“开启保护”。
echo.
choice /c YN /m "现在重启电脑吗"
if errorlevel 2 goto :done
shutdown /r /t 8 /c "重启还原：安装驱动后重启"
:done
echo.
echo   稍后请手动重启使驱动生效。
pause
endlocal
