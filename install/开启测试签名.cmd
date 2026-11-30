@echo off
chcp 936 >nul
setlocal
title 重启还原 - 开启测试签名

net session >nul 2>&1
if errorlevel 1 (
  echo   请右键本文件，选择“以管理员身份运行”。
  pause
  exit /b 1
)

echo.
echo   本工具用于“驱动没有正式数字签名”的情况。
echo   它会导入测试证书并开启 Windows 测试签名模式。
echo.
echo   前提条件：
echo     1. 主板 Secure Boot（安全启动）必须处于关闭状态；
echo     2. Win7 64 位需要先安装微软补丁 KB3033929（支持 SHA-2 签名）。
echo.
choice /c YN /m "继续吗"
if errorlevel 2 exit /b 0

if not exist "%~dp0RRCert.cer" (
  echo.
  echo   [错误] 同目录下找不到 RRCert.cer（测试证书）。
  echo   证书需在编译驱动的电脑上用 build\生成测试证书.ps1 生成，
  echo   再把生成的 RRCert.cer 复制到本目录。
  echo.
  pause
  exit /b 1
)

echo   [1/3] 导入测试证书 ...
certutil -addstore -f root "%~dp0RRCert.cer" >nul
certutil -addstore -f TrustedPublisher "%~dp0RRCert.cer" >nul
if errorlevel 1 (
  echo   [错误] 证书导入失败。
  pause
  exit /b 1
)

echo   [2/3] 开启测试签名模式 ...
bcdedit /set testsigning on >nul
if errorlevel 1 (
  echo   [错误] 设置失败。若提示受 Secure Boot 限制，请先进入 BIOS 关闭 Secure Boot。
  pause
  exit /b 1
)

echo   [3/3] 完成。
echo.
echo   重启后桌面右下角会出现“测试模式”水印，属正常现象。
echo   重启后再运行“安装驱动.cmd”。
echo.
choice /c YN /m "现在重启电脑吗"
if errorlevel 2 exit /b 0
shutdown /r /t 8 /c "重启还原：开启测试签名后重启"
endlocal
