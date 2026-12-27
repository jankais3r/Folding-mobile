@echo off
rem Calculates a work unit of Folding@mobile again on this PC and compares the results. See readme.txt and verify.py.
rem Everything goes into the folder of this file. Nothing is installed in Windows.
setlocal
set "HERE=%~dp0"
set "PYTHON=%HERE%python\python.exe"
if not exist "%HERE%unit\about.json" goto packed
if exist "%PYTHON%" goto run

echo Getting Python 3.12.10 from nuget.org...
curl.exe --fail --location --silent --show-error --output "%HERE%python.zip" https://api.nuget.org/v3-flatcontainer/python/3.12.10/python.3.12.10.nupkg || goto failed
certutil.exe -hashfile "%HERE%python.zip" SHA256 | findstr.exe /i 0eb85c2dfccccf1b17352de4c397f69194035b7d37149eacc16f1147d93de3b8 >nul || goto failed
if exist "%HERE%python.new" rmdir /s /q "%HERE%python.new"
mkdir "%HERE%python.new"
"%SystemRoot%\System32\tar.exe" -xf "%HERE%python.zip" -C "%HERE%python.new" || goto failed
move "%HERE%python.new\tools" "%HERE%python" >nul || goto failed
rmdir /s /q "%HERE%python.new"
del "%HERE%python.zip"

:run
"%PYTHON%" "%HERE%verify.py" %*
if errorlevel 76 goto end
if not errorlevel 75 goto end
set "FOLDING_CHECK_PACKAGES=1"
goto run

:packed
echo Unpack the whole ZIP first: right-click it and choose "Extract All".
goto end

:failed
echo Python couldn't be downloaded. Is this PC online?

:end
echo.
pause
