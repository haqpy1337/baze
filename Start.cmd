@echo off
rem Starts Baze (it asks for administrator rights itself)
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0Baze.ps1" %*
