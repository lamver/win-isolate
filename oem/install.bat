@echo off
rem dockurr/windows runs this file once at the end of Windows installation
rem (./oem is mounted to /oem and copied to C:\OEM).
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0ssh.ps1" > "%~dp0ssh.log" 2>&1
