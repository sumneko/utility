@echo off
rem Build Lua 5.4.7 (lua54.dll / lua54.lib / lua54.exe) and the serialization_c module.
rem Requires Visual Studio (adjust VCVARS if your path differs).
setlocal
set VCVARS=C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat
call "%VCVARS%" >nul 2>&1
if errorlevel 1 goto novc

set ROOT=%~dp0
set SRC=%ROOT%lua-5.4.7
set OUT=%ROOT%build
if not exist "%OUT%" mkdir "%OUT%"
pushd "%OUT%"

if exist lua54.dll goto buildmodule
set CORE=lapi.c lauxlib.c lbaselib.c lcode.c lcorolib.c lctype.c ldblib.c ldebug.c ldo.c ldump.c lfunc.c lgc.c linit.c liolib.c llex.c lmathlib.c lmem.c loadlib.c lobject.c lopcodes.c loslib.c lparser.c lstate.c lstring.c lstrlib.c ltable.c ltablib.c ltm.c lundump.c lutf8lib.c lvm.c lzio.c
cl /nologo /O2 /MD /DLUA_BUILD_AS_DLL /I"%SRC%" /c %CORE% >nul
if errorlevel 1 goto failed
link /nologo /DLL /OUT:lua54.dll /IMPLIB:lua54.lib *.obj >nul
if errorlevel 1 goto failed
cl /nologo /O2 /MD /I"%SRC%" "%SRC%\lua.c" /link lua54.lib /OUT:lua54.exe >nul
if errorlevel 1 goto failed
echo [ok] lua54.dll / lua54.lib / lua54.exe

:buildmodule
cl /nologo /O2 /MD /utf-8 /std:c++17 /EHsc /LD "%ROOT%serialization_c.cpp" /I"%SRC%" /link lua54.lib /OUT:serialization_c.dll /IMPLIB:serialization_c.lib
if errorlevel 1 goto failed
echo [ok] serialization_c.dll
popd
echo DONE
exit /b 0

:novc
echo [x] vcvars64.bat not found, edit VCVARS in this script
exit /b 1
:failed
echo [x] build failed
popd
exit /b 1
