@echo off
setlocal
cd /d "%~dp0"
set "NODE=%~dp0..\.tools\node-v24.22.1-win-x64\node.exe"
if not exist "%NODE%" set "NODE=node"
rem Usage: publish-apk.cmd [apk-path] ["release notes"]
"%NODE%" "%~dp0publish-apk.mjs" %*
