# apply-fix.ps1 - apply the fix for the zombie-process memory leak.
#   1. Disables the looping Windows task \Microsoft\Windows\Flighting\FeatureConfig\GovernedFeatureUsageProcessing
#   2. With -DisableBluetoothService: sets the MediaTek Bluetooth service (mtkbtsvc) to Disabled.
#      Bluetooth will not work after the next reboot. The service is NOT stopped now on purpose:
#      stopping it with many zombie processes can freeze Windows for several minutes. Reboot instead.
# Undo everything with undo-fix.ps1. Needs an ADMINISTRATOR PowerShell.
# Run:  powershell -ExecutionPolicy Bypass -File .\apply-fix.ps1 [-DisableBluetoothService]   (from this folder)

param([switch]$DisableBluetoothService)

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host 'Please run in PowerShell opened with "Run as administrator".' -ForegroundColor Red; exit 1 }

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$statePath = Join-Path $here 'fix-state.json'
$state = @{ Date = (Get-Date -Format 's') }

$taskPath = '\Microsoft\Windows\Flighting\FeatureConfig\'
$taskName = 'GovernedFeatureUsageProcessing'
$task = Get-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue
if (-not $task) {
    Write-Host "Task $taskPath$taskName not found on this PC - nothing to disable." -ForegroundColor Yellow
} elseif ($task.State -eq 'Disabled') {
    Write-Host "Task $taskName is already disabled."
} else {
    try {
        Disable-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction Stop | Out-Null
        Stop-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue
        $state.TaskDisabledByFix = $true
        Write-Host "Disabled task $taskPath$taskName" -ForegroundColor Green
    } catch {
        Write-Host "Could not disable the task: $($_.Exception.Message)" -ForegroundColor Red
    }
}

if ($DisableBluetoothService) {
    $svc = Get-Service -Name mtkbtsvc -ErrorAction SilentlyContinue
    if (-not $svc) {
        Write-Host 'Service mtkbtsvc not found - this PC has no MediaTek Bluetooth service.' -ForegroundColor Yellow
    } else {
        $state.MtkbtsvcOriginalStartType = [string]$svc.StartType
        Set-Service -Name mtkbtsvc -StartupType Disabled
        Write-Host ("Service mtkbtsvc set to Disabled (was {0}). Reboot to stop it." -f $svc.StartType) -ForegroundColor Green
    }
}

$state | ConvertTo-Json | Set-Content -Path $statePath -Encoding UTF8
Write-Host ''
Write-Host 'Done. Reboot the PC to clear the zombie processes that already piled up.'
Write-Host 'To undo: powershell -ExecutionPolicy Bypass -File .\undo-fix.ps1'
