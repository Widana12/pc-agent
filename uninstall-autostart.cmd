@echo off
setlocal
powershell -NoProfile -Command "$p=Join-Path ([Environment]::GetFolderPath('Startup')) 'PC Agent.lnk'; if (Test-Path $p) { Remove-Item $p; Write-Output 'Autostart shortcut removed' } else { Write-Output 'No autostart shortcut found' }"
