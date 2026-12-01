# fixtask.ps1 - find the scheduled task that floods taskhostw.exe, and switch off only that one.
# Needs an ADMINISTRATOR PowerShell.
# Each candidate task is disabled for a 10-second test; if the flood does not stop, it is enabled again.
# Only the task that is proven to cause the flood stays disabled. Undo command is printed at the end.
# Run:  powershell -ExecutionPolicy Bypass -File .\fixtask.ps1   (from this folder)

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$reportPath = Join-Path $here ("fixtask-report-{0}.txt" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
$lines = New-Object System.Collections.Generic.List[string]
function Out-Line([string]$text = '') { $lines.Add($text); Write-Host $text }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host 'Please run in PowerShell opened with "Run as administrator".' -ForegroundColor Red; exit 1 }

Out-Line ("=== fixtask {0} ===" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))

function Measure-Starts([int]$seconds = 10) {
    $id = 'fixtask' + [guid]::NewGuid().ToString('N')
    Register-CimIndicationEvent -Query "SELECT * FROM Win32_ProcessStartTrace WHERE ProcessName='taskhostw.exe'" -SourceIdentifier $id | Out-Null
    Start-Sleep -Seconds $seconds
    $count = @(Get-Event -SourceIdentifier $id -ErrorAction SilentlyContinue).Count
    Unregister-Event -SourceIdentifier $id -ErrorAction SilentlyContinue
    Get-Event -SourceIdentifier $id -ErrorAction SilentlyContinue | Remove-Event
    [math]::Round($count / $seconds, 1)
}

# Candidates: the Windows Feature Config tasks found to loop on Windows 11 26H2 (build 26300), then CDSSync.
$candidates = New-Object System.Collections.Generic.List[string]
foreach ($c in '\Microsoft\Windows\Flighting\FeatureConfig\GovernedFeatureUsageProcessing',
               '\Microsoft\Windows\Flighting\FeatureConfig\UsageDataFlushing',
               '\Microsoft\Windows\Flighting\FeatureConfig\UsageDataReceiver',
               '\Microsoft\Windows\WlanSvc\CDSSync') { $candidates.Add($c) }
$candidates = @($candidates | Select-Object -Unique)

Out-Line ''
$baseline = Measure-Starts 10
Out-Line ("Baseline: taskhostw.exe starts per second = {0}" -f $baseline)
if ($baseline -lt 2) {
    Out-Line 'The flood is not happening right now - nothing was changed.'
} else {
    $culprit = $null
    foreach ($key in $candidates) {
        $path = $key.Substring(0, $key.LastIndexOf('\') + 1)
        $name = $key.Substring($key.LastIndexOf('\') + 1)
        $task = Get-ScheduledTask -TaskPath $path -TaskName $name -ErrorAction SilentlyContinue
        if (-not $task) { Out-Line "  skip (not found): $key"; continue }
        if ($task.State -eq 'Disabled') { Out-Line "  skip (already disabled): $key"; continue }
        try {
            Disable-ScheduledTask -TaskPath $path -TaskName $name -ErrorAction Stop | Out-Null
            Stop-ScheduledTask -TaskPath $path -TaskName $name -ErrorAction SilentlyContinue
        } catch {
            Out-Line ("  cannot disable {0}: {1}" -f $key, $_.Exception.Message); continue
        }
        $rate = Measure-Starts 10
        Out-Line ("  test: {0} disabled -> {1} starts/s" -f $key, $rate)
        if ($rate -le [math]::Max(1, $baseline * 0.25)) {
            $culprit = $key
            Out-Line ("FOUND: {0} causes the flood. It stays DISABLED." -f $key)
            break
        }
        Enable-ScheduledTask -TaskPath $path -TaskName $name -ErrorAction SilentlyContinue | Out-Null
        Out-Line "  not this one - enabled again."
    }
    if ($culprit) {
        $p = $culprit.Substring(0, $culprit.LastIndexOf('\') + 1); $n = $culprit.Substring($culprit.LastIndexOf('\') + 1)
        Out-Line ''
        Out-Line 'To undo later (as administrator):'
        Out-Line ("  Enable-ScheduledTask -TaskPath '{0}' -TaskName '{1}'" -f $p, $n)
    } else {
        Out-Line 'None of the candidates is the cause. All of them were enabled again; nothing is changed.'
    }
}

$objects = Get-CimInstance Win32_PerfRawData_PerfOS_Objects
$bt = Get-Process -Name mtkbtsvc -ErrorAction SilentlyContinue
Out-Line ''
Out-Line ("Now: process objects in kernel {0}, live processes {1}, mtkbtsvc handles {2}" -f $objects.Processes, (Get-Process).Count, $(if ($bt) { $bt.HandleCount } else { 'n/a' }))

$lines | Set-Content -Path $reportPath -Encoding UTF8
Write-Host ''
Write-Host "Report saved: $reportPath" -ForegroundColor Green
