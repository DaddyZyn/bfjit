@echo off
setlocal enabledelayedexpansion

set "NASM=nasm"
where nasm >nul 2>nul
if errorlevel 1 (
    if exist "%LOCALAPPDATA%\bin\NASM\nasm.exe" (
        set "NASM=%LOCALAPPDATA%\bin\NASM\nasm.exe"
    ) else if exist "%ProgramFiles%\NASM\nasm.exe" (
        set "NASM=%ProgramFiles%\NASM\nasm.exe"
    ) else (
        echo nasm not found in PATH
        exit /b 1
    )
)

set "PF86=%ProgramFiles(x86)%"
set "VSWHERE=%PF86%\Microsoft Visual Studio\Installer\vswhere.exe"
if not exist "%VSWHERE%" (
    echo vswhere.exe not found; run from a VS x64 Developer Command Prompt
    exit /b 1
)

for /f "usebackq delims=" %%i in (`"%VSWHERE%" -latest -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do set "VSDIR=%%i"
if not defined VSDIR (
    echo Visual Studio C++ build tools not found
    exit /b 1
)

for /f "delims=" %%v in ('dir /b /ad /o-n "!VSDIR!\VC\Tools\MSVC"') do (
    set "LINKER=!VSDIR!\VC\Tools\MSVC\%%v\bin\Hostx64\x64\link.exe"
    goto :got_link
)
:got_link

for /f "delims=" %%s in ('dir /b /ad /o-n "!PF86!\Windows Kits\10\Lib\10.*"') do (
    set "K32=!PF86!\Windows Kits\10\Lib\%%s\um\x64\kernel32.lib"
    goto :got_sdk
)
:got_sdk

if not exist build mkdir build

"%NASM%" -f win64 -O2 src\main.asm     -o build\main.obj     || exit /b 1
"%NASM%" -f win64 -O2 src\jit.asm      -o build\jit.obj      || exit /b 1
"%NASM%" -f win64 -O2 src\io.asm       -o build\io.obj       || exit /b 1
"%NASM%" -f win64 -O2 src\os_win64.asm -o build\os_win64.obj || exit /b 1

"%LINKER%" /NOLOGO /SUBSYSTEM:CONSOLE /ENTRY:_start /NODEFAULTLIB ^
    /OUT:build\bfjit.exe ^
    build\main.obj build\jit.obj build\io.obj build\os_win64.obj "%K32%" || exit /b 1

echo built build\bfjit.exe
