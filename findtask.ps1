# findtask.ps1 - which scheduled task keeps starting taskhostw.exe? Read-only, changes nothing.
# Needs an ADMINISTRATOR PowerShell.
# Run:  powershell -ExecutionPolicy Bypass -File .\findtask.ps1   (from this folder)

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$reportPath = Join-Path $here ("findtask-report-{0}.txt" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
$lines = New-Object System.Collections.Generic.List[string]
function Out-Line([string]$text = '') { $lines.Add($text); Write-Host $text }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host 'Please run in PowerShell opened with "Run as administrator".' -ForegroundColor Red; exit 1 }

Out-Line ("=== findtask {0} ===" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))

# 1. Catch live taskhostw.exe processes and their command lines (the line names the task host / COM class).
Out-Line ''
Out-Line 'taskhostw.exe command lines seen (sampling 5 s):'
$cmdSeen = @{}
$until = (Get-Date).AddSeconds(5)
while ((Get-Date) -lt $until) {
    Get-CimInstance Win32_Process -Filter "Name='taskhostw.exe'" -ErrorAction SilentlyContinue | ForEach-Object {
        $key = [string]$_.CommandLine
        if ($cmdSeen.ContainsKey($key)) { $cmdSeen[$key]++ } else { $cmdSeen[$key] = 1 }
    }
}
$cmdSeen.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { Out-Line ("  {0,5} x  {1}" -f $_.Value, $_.Key) }

# 2. Tasks whose LastRunTime moves between two snapshots = tasks that run all the time.
Write-Host 'Reading all scheduled tasks (twice, ~20-40 s)...'
function Take-Snapshot {
    $map = @{}
    foreach ($t in Get-ScheduledTask) {
        $info = $t | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
        if ($info) { $map[$t.TaskPath + $t.TaskName] = $info.LastRunTime }
    }
    $map
}
$first = Take-Snapshot
Start-Sleep -Seconds 5
$second = Take-Snapshot
$now = Get-Date
$hot = foreach ($key in $second.Keys) {
    $a = $first[$key]; $b = $second[$key]
    if ($b -and (($a -ne $b) -or (($now - $b).TotalSeconds -lt 60))) { $key }
}
$running = @(Get-ScheduledTask | Where-Object State -eq 'Running' | ForEach-Object { $_.TaskPath + $_.TaskName })

Out-Line ''
Out-Line 'Tasks that ran in the last minute or between the two snapshots:'
if (-not $hot) { Out-Line '  (none found)' }
foreach ($key in $hot) { Out-Line ("  {0}   last run {1}" -f $key, $second[$key]) }
Out-Line ''
Out-Line 'Tasks in state Running right now:'
if (-not $running.Count) { Out-Line '  (none)' }
foreach ($key in $running) { Out-Line "  $key" }

# 3. Details of the suspects: actions (COM handler -> DLL), triggers, author, settings.
Out-Line ''
Out-Line 'Details of suspect tasks:'
$suspects = @($hot) + @($running) | Select-Object -Unique
foreach ($key in $suspects) {
    $path = $key.Substring(0, $key.LastIndexOf('\') + 1)
    $name = $key.Substring($key.LastIndexOf('\') + 1)
    $t = Get-ScheduledTask -TaskPath $path -TaskName $name -ErrorAction SilentlyContinue
    if (-not $t) { continue }
    $info = $t | Get-ScheduledTaskInfo
    Out-Line ''
    Out-Line ("* {0}" -f $key)
    Out-Line ("    Author: {0}   State: {1}   Enabled: {2}" -f $t.Author, $t.State, $t.Settings.Enabled)
    Out-Line ("    Last result: 0x{0:X8}   Last run: {1}   Missed runs: {2}" -f [uint32]$info.LastTaskResult, $info.LastRunTime, $info.NumberOfMissedRuns)
    Out-Line ("    Restart on failure: count {0}, interval {1}   Multiple instances: {2}" -f $t.Settings.RestartCount, $t.Settings.RestartInterval, $t.Settings.MultipleInstances)
    foreach ($a in $t.Actions) {
        if ($a.ClassId) {
            $dll = (Get-ItemProperty ("Registry::HKEY_CLASSES_ROOT\CLSID\{0}\InprocServer32" -f $a.ClassId) -ErrorAction SilentlyContinue).'(default)'
            Out-Line ("    Action: COM handler {0}  data '{1}'  -> {2}" -f $a.ClassId, $a.Data, $dll)
        } else {
            Out-Line ("    Action: {0} {1}" -f $a.Execute, $a.Arguments)
        }
    }
    foreach ($tr in $t.Triggers) {
        $kind = $tr.CimClass.CimClassName
        $rep = if ($tr.Repetition -and $tr.Repetition.Interval) { " repeat every $($tr.Repetition.Interval) for $($tr.Repetition.Duration)" } else { '' }
        $extra = if ($tr.Subscription) { " subscription: $($tr.Subscription)" } elseif ($tr.StateChange) { " state change: $($tr.StateChange)" } else { '' }
        Out-Line ("    Trigger: {0} enabled={1}{2}{3}" -f $kind, $tr.Enabled, $rep, $extra)
    }
}

$lines | Set-Content -Path $reportPath -Encoding UTF8
Write-Host ''
Write-Host "Report saved: $reportPath" -ForegroundColor Green
