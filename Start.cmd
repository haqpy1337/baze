@echo off
rem Starts Baze from the source code (Baze.ps1 asks for administrator rights itself).
rem In the release ZIP you can simply use Baze.exe instead.
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0Baze.ps1" %*
