@echo off
chcp 936 >nul
setlocal enabledelayedexpansion
rem 用法: _build.cmd 平台(x64/Win32) 目标系统(Windows10/Windows7) 输出目录名
set PLAT=%~1
set TVER=%~2
set DNAME=%~3
set ROOT=%~dp0..
set SRC=%ROOT%\src\driver
set DIST=%ROOT%\dist\%DNAME%

echo ============================================================
echo   编译驱动   平台=%PLAT%   目标=%TVER%   输出=%DNAME%
echo ============================================================
if not exist "%DIST%" mkdir "%DIST%"

set VS=
for %%P in (
 "C:\Program Files\Microsoft Visual Studio\2022\Enterprise"
 "C:\Program Files\Microsoft Visual Studio\2022\Professional"
 "C:\Program Files\Microsoft Visual Studio\2022\Community"
 "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools"
 "C:\Program Files (x86)\Microsoft Visual Studio\2019\Enterprise"
 "C:\Program Files (x86)\Microsoft Visual Studio\2019\Community"
 "C:\Program Files (x86)\Microsoft Visual Studio\2019\BuildTools"
) do (
  if exist "%%~P\VC\Auxiliary\Build\vcvarsall.bat" set VS=%%~P
)
if "%VS%"=="" (
  echo [错误] 未找到 Visual Studio 2022/2019。
  echo        请安装 VS2022 + “使用 C++ 的桌面开发” + Windows SDK + WDK。
  pause
  exit /b 1
)
echo 使用编译器: %VS%

if /i "%PLAT%"=="x64" ( set VCARCH=amd64 ) else ( set VCARCH=x86 )
call "%VS%\VC\Auxiliary\Build\vcvarsall.bat" %VCARCH% >nul
if errorlevel 1 (
  echo [错误] 初始化编译环境失败。
  pause
  exit /b 1
)

msbuild "%SRC%\SysRestoreDriver.vcxproj" /t:Rebuild /p:Configuration=Release /p:Platform=%PLAT% /p:TargetVersion=%TVER% /v:minimal
if errorlevel 1 (
  echo.
  echo [错误] 编译失败。常见原因：
  echo        1) 未安装 WDK 或版本不匹配
  echo        2) Win7 目标需要 WDK 8.1 的库（见 编译与部署说明.txt）
  pause
  exit /b 1
)

set FOUND=
for /r "%SRC%" %%F in (SysRestoreDriver.sys) do (
  copy /y "%%F" "%DIST%\" >nul
  set FOUND=1
)
if not defined FOUND (
  echo [错误] 未找到编译生成的 SysRestoreDriver.sys
  pause
  exit /b 1
)
copy /y "%SRC%\SysRestoreDriver.inf" "%DIST%\" >nul
echo 已生成: %DIST%\SysRestoreDriver.sys

set KITBIN=
for /d %%K in ("C:\Program Files (x86)\Windows Kits\10\bin\10.*") do set KITBIN=%%~K
if defined KITBIN (
  if /i "%TVER%"=="Windows10" (
    set OSL=10_X64
  ) else (
    if /i "%PLAT%"=="x64" ( set OSL=7_X64 ) else ( set OSL=7_X86 )
  )
  "%KITBIN%\x86\Inf2Cat.exe" /driver:"%DIST%" /os:!OSL!
) else (
  echo [警告] 未找到 Inf2Cat，跳过 .cat 生成
)

if exist "%ROOT%\cert\sign.pfx" if exist "%ROOT%\cert\pwd.txt" if defined KITBIN (
  set /p PFXPWD=<"%ROOT%\cert\pwd.txt"
  "%KITBIN%\x64\signtool.exe" sign /f "%ROOT%\cert\sign.pfx" /p "!PFXPWD!" /fd sha256 "%DIST%\SysRestoreDriver.sys"
  if exist "%DIST%\SysRestoreDriver.cat" "%KITBIN%\x64\signtool.exe" sign /f "%ROOT%\cert\sign.pfx" /p "!PFXPWD!" /fd sha256 "%DIST%\SysRestoreDriver.cat"
  echo 已使用 cert\sign.pfx 签名
)
if exist "%ROOT%\cert\sign.cer" copy /y "%ROOT%\cert\sign.cer" "%DIST%\RRCert.cer" >nul

copy /y "%ROOT%\src\manager\RRManager.ps1" "%DIST%\" >nul
copy /y "%ROOT%\install\安装驱动.cmd" "%DIST%\" >nul
copy /y "%ROOT%\install\卸载驱动.cmd" "%DIST%\" >nul
copy /y "%ROOT%\install\开启测试签名.cmd" "%DIST%\" >nul
copy /y "%ROOT%\install\点我运行.bat" "%DIST%\" >nul
if exist "%ROOT%\docs\使用说明.txt" copy /y "%ROOT%\docs\使用说明.txt" "%DIST%\" >nul

if /i "%TVER%"=="Windows10" (
  > "%DIST%\版本.txt" echo 适用系统：Windows 10 / Windows 11 64 位
) else (
  if /i "%PLAT%"=="x64" (
    > "%DIST%\版本.txt" echo 适用系统：Windows 7 64 位
  ) else (
    > "%DIST%\版本.txt" echo 适用系统：Windows 7 32 位
  )
)
>> "%DIST%\版本.txt" echo 编译时间：%DATE% %TIME%
>> "%DIST%\版本.txt" echo 默认管理密码：67335945

echo.
echo 完成: %DIST%
echo   双击该目录下的“点我运行.bat”即可使用。
echo.
endlocal
exit /b 0
