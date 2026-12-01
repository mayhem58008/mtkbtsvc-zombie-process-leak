# spawnwatch.ps1 - who starts so many processes, and is mtkbtsvc still leaking handles?
# Read-only. Needs an ADMINISTRATOR PowerShell (process start events require it).
# Run:  powershell -ExecutionPolicy Bypass -File .\spawnwatch.ps1   (from this folder)

$ErrorActionPreference = 'Continue'
$seconds = 30
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$reportPath = Join-Path $here ("spawnwatch-report-{0}.txt" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
$lines = New-Object System.Collections.Generic.List[string]
function Out-Line([string]$text = '') { $lines.Add($text); Write-Host $text }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host 'Please run this in PowerShell opened with "Run as administrator".' -ForegroundColor Red
    exit 1
}

function Snapshot {
    $objects = Get-CimInstance Win32_PerfRawData_PerfOS_Objects
    $mem = Get-CimInstance Win32_PerfRawData_PerfOS_Memory
    $bt = Get-Process -Name mtkbtsvc -ErrorAction SilentlyContinue
    [pscustomobject]@{
        Time = Get-Date
        KernelProcesses = [long]$objects.Processes
        LiveProcesses = (Get-Process).Count
        MtkHandles = if ($bt) { ($bt | Measure-Object HandleCount -Sum).Sum } else { -1 }
        NonpagedMB = [math]::Round($mem.PoolNonpagedBytes / 1MB)
    }
}

$os = Get-CimInstance Win32_OperatingSystem
Out-Line ("=== spawnwatch {0}  uptime {1:N2} h ===" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), ((Get-Date) - $os.LastBootUpTime).TotalHours)
$before = Snapshot

# Names of processes alive now, to name parents that are still running.
$names = @{}
Get-CimInstance Win32_Process | ForEach-Object { $names[[int]$_.ProcessId] = $_.Name }

Register-CimIndicationEvent -Query 'SELECT * FROM Win32_ProcessStartTrace' -SourceIdentifier spawnwatch | Out-Null
Write-Host "Watching process starts for $seconds seconds..."
Start-Sleep -Seconds $seconds
$events = @(Get-Event -SourceIdentifier spawnwatch -ErrorAction SilentlyContinue)
Unregister-Event -SourceIdentifier spawnwatch -ErrorAction SilentlyContinue
Get-Event -SourceIdentifier spawnwatch -ErrorAction SilentlyContinue | Remove-Event
$after = Snapshot

# Refresh names (parents started during the watch).
Get-CimInstance Win32_Process | ForEach-Object { $names[[int]$_.ProcessId] = $_.Name }

$starts = foreach ($e in $events) {
    $n = $e.SourceEventArgs.NewEvent
    $parentId = [int]$n.ParentProcessID
    [pscustomobject]@{
        Name = $n.ProcessName
        Pid = [int]$n.ProcessID
        ParentPid = $parentId
        Parent = if ($names.ContainsKey($parentId)) { $names[$parentId] } else { "(exited, pid $parentId)" }
    }
}

$elapsed = ($after.Time - $before.Time).TotalSeconds
Out-Line ''
Out-Line ("Process starts in {0:N0} s: {1}  ({2:N1} per second)" -f $elapsed, $starts.Count, ($starts.Count / $elapsed))
Out-Line ''
Out-Line 'Most frequent: process <- started by parent'
$starts | Group-Object Name, Parent | Sort-Object Count -Descending | Select-Object -First 15 | ForEach-Object {
    $g = $_.Group[0]
    Out-Line ("  {0,6} x  {1,-30} <- {2} (pid {3})" -f $_.Count, $g.Name, $g.Parent, $g.ParentPid)
}

# Command lines of the parents behind the most frequent starts.
Out-Line ''
Out-Line 'Parents of the most frequent starts:'
$starts | Group-Object ParentPid | Sort-Object Count -Descending | Select-Object -First 5 | ForEach-Object {
    $p = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f $_.Name) -ErrorAction SilentlyContinue
    if ($p) {
        $svc = @(Get-CimInstance Win32_Service -Filter ("ProcessId={0}" -f $_.Name) -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }) -join ', '
        Out-Line ("  pid {0} {1}{2}" -f $p.ProcessId, $p.Name, $(if ($svc) { "  [service: $svc]" } else { '' }))
        Out-Line ("     path: {0}" -f $p.ExecutablePath)
        Out-Line ("     cmd:  {0}" -f $p.CommandLine)
    } else {
        Out-Line ("  pid {0} (already exited)" -f $_.Name)
    }
}

Out-Line ''
Out-Line 'Leak check over the same period:'
Out-Line ("  Process objects in kernel: {0} -> {1}   (live processes {2} -> {3})" -f $before.KernelProcesses, $after.KernelProcesses, $before.LiveProcesses, $after.LiveProcesses)
Out-Line ("  mtkbtsvc handles:          {0} -> {1}" -f $before.MtkHandles, $after.MtkHandles)
Out-Line ("  Nonpaged pool:             {0} MB -> {1} MB" -f $before.NonpagedMB, $after.NonpagedMB)

$lines | Set-Content -Path $reportPath -Encoding UTF8
Write-Host ''
Write-Host "Report saved: $reportPath" -ForegroundColor Green
