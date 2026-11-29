﻿# Makes Lane Lab Bridge start hidden every time you sign in to Windows (or undoes that with -Remove).
# It waits in the background and connects by itself when you open League.
param([switch]$Remove)
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$bridge = Join-Path $here 'bridge.ps1'
$startup = [Environment]::GetFolderPath('Startup')
$lnk = Join-Path $startup 'Lane Lab Bridge.lnk'
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$argLine = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $bridge + '" -Hidden'

# Stop any bridge that is already running, visible or hidden.
Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" |
  Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -like '*bridge.ps1*' } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

if ($Remove) {
  Remove-Item $lnk -ErrorAction SilentlyContinue
  Write-Host ''
  Write-Host '  Lane Lab Bridge stopped and will no longer start with Windows.' -ForegroundColor Yellow
  Write-Host '  You can still start it by hand with "Start Lane Lab Bridge.bat".'
  Write-Host ''
  return
}

if (-not (Test-Path $bridge)) { Write-Host "bridge.ps1 not found next to this file." -ForegroundColor Red; return }
$sh = New-Object -ComObject WScript.Shell
$s = $sh.CreateShortcut($lnk)
$s.TargetPath = $ps
$s.Arguments = $argLine
$s.WorkingDirectory = $here
$s.WindowStyle = 7
$s.Description = 'Lane Lab Bridge (hidden)'
$s.Save()
Start-Process -FilePath $ps -ArgumentList $argLine -WindowStyle Hidden

Write-Host ''
Write-Host '  Done. Lane Lab Bridge is now running hidden in the background,' -ForegroundColor Green
Write-Host '  and it will start by itself every time you sign in to Windows.'
Write-Host '  It connects to League as soon as you open the client.'
Write-Host ''
Write-Host '  Your phone link stays the same. Do not move this folder: the startup'
Write-Host '  shortcut points here. To undo, run "Stop starting with Windows.bat".'
Write-Host ''
