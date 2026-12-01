# undo-fix.ps1 - revert what apply-fix.ps1 changed.
# Needs an ADMINISTRATOR PowerShell.
# Run:  powershell -ExecutionPolicy Bypass -File .\undo-fix.ps1   (from this folder)

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host 'Please run in PowerShell opened with "Run as administrator".' -ForegroundColor Red; exit 1 }

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$statePath = Join-Path $here 'fix-state.json'
$state = if (Test-Path $statePath) { Get-Content $statePath -Raw | ConvertFrom-Json } else { $null }

Enable-ScheduledTask -TaskPath '\Microsoft\Windows\Flighting\FeatureConfig\' -TaskName 'GovernedFeatureUsageProcessing' -ErrorAction SilentlyContinue | Out-Null
Write-Host 'Task GovernedFeatureUsageProcessing enabled again.' -ForegroundColor Green

$svc = Get-Service -Name mtkbtsvc -ErrorAction SilentlyContinue
if ($svc -and $svc.StartType -eq 'Disabled') {
    $original = if ($state -and $state.MtkbtsvcOriginalStartType) { $state.MtkbtsvcOriginalStartType } else { 'Automatic' }
    if ($original -eq 'AutomaticDelayedStart') { sc.exe config mtkbtsvc start= delayed-auto | Out-Null }  # not supported by Set-Service in PowerShell 5.1
    else { Set-Service -Name mtkbtsvc -StartupType $original }
    Start-Service -Name mtkbtsvc -ErrorAction SilentlyContinue
    Write-Host "Service mtkbtsvc set back to $original and started." -ForegroundColor Green
}
Write-Host 'Done.'
