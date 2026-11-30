@echo off
chcp 936 >nul
setlocal
title 重启还原 - 一键安装编译环境

echo ============================================================
echo   编译本驱动需要：Visual Studio 2022 生成工具 + Windows SDK + WDK
echo   本脚本用 winget 自动安装，约需 5-10 GB 空间、20-40 分钟。
echo   只在“用来编译驱动的那台电脑”上运行一次，教室电脑不需要。
echo ============================================================
echo.

net session >nul 2>&1
if errorlevel 1 (
  echo   请右键“以管理员身份运行”。
  pause
  exit /b 1
)

where winget >nul 2>&1
if errorlevel 1 (
  echo   [错误] 未找到 winget。请从“Microsoft Store - 应用安装程序”安装，
  echo          或手动下载安装 VS2022 生成工具 + WDK（见 编译与部署说明.txt）。
  pause
  exit /b 1
)

echo   [1/3] 安装 Visual Studio 2022 生成工具（C++ 桌面开发）...
winget install --id Microsoft.VisualStudio.2022.BuildTools -e --accept-source-agreements --accept-package-agreements --override "--wait --quiet --add Microsoft.VisualStudio.Workload.VCTools --add Microsoft.VisualStudio.Component.VC.Tools.x86.x64 --add Microsoft.VisualStudio.Component.Windows11SDK.22621 --includeRecommended"
if errorlevel 1 echo   [警告] VS 生成工具安装返回错误，请检查日志。

echo.
echo   [2/3] 安装 Windows SDK ...
winget install --id Microsoft.WindowsSDK.10.0.22621 -e --accept-source-agreements --accept-package-agreements
if errorlevel 1 echo   [警告] SDK 安装失败，VS 安装时可能已自带 SDK。

echo.
echo   [3/3] 安装 Windows 驱动开发工具包 WDK ...
winget install --id Microsoft.WindowsWDK.10.0.22621 -e --accept-source-agreements --accept-package-agreements
if errorlevel 1 (
  echo   [警告] WDK 自动安装失败，请手动下载：
  echo          https://learn.microsoft.com/windows-hardware/drivers/download-the-wdk
)

echo.
echo ============================================================
echo   安装结束。请关闭所有窗口，重新打开命令行后再编译。
echo   下一步：
echo     1) 右键 build\生成测试证书.ps1 → 使用 PowerShell 运行
echo     2) 双击 build\编译_Win10_11.cmd   （生成 Win10/11 版）
echo     3) 双击 build\编译_Win7.cmd       （生成 Win7 64/32 位版）
echo ============================================================
pause
endlocal
