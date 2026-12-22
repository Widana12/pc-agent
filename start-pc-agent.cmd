@echo off
setlocal
cd /d "%~dp0"
set "NODE=%~dp0..\.tools\node-v24.22.1-win-x64\node.exe"
if not exist "%NODE%" set "NODE=node"
title PC Agent
"%NODE%" "%~dp0server.mjs"
if errorlevel 1 pause
