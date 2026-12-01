# memcheck.ps1 - where is the RAM going? (PoolMon-style pool tag report + memory breakdown)
# Read-only: it only reads system counters and searches driver files. Changes nothing.
# Run:  powershell -ExecutionPolicy Bypass -File .\memcheck.ps1   (from this folder)

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$reportPath = Join-Path $here "memcheck-report-$stamp.txt"
$lines = New-Object System.Collections.Generic.List[string]
function Out-Line([string]$text = '') { $lines.Add($text); Write-Host $text }
function MB([double]$bytes) { '{0,10:N0} MB' -f ($bytes / 1MB) }

Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class PoolTags {
    [DllImport("ntdll.dll")]
    static extern int NtQuerySystemInformation(int infoClass, IntPtr buffer, int length, out int returnLength);
    public class Tag {
        public string Name; public long PagedAllocs; public long PagedFrees; public long PagedUsed;
        public long NonPagedAllocs; public long NonPagedFrees; public long NonPagedUsed;
    }
    public static List<Tag> Read() {
        int length = 1 << 20;
        IntPtr buffer; int returned; int status;
        while (true) {
            buffer = Marshal.AllocHGlobal(length);
            status = NtQuerySystemInformation(22, buffer, length, out returned); // SystemPoolTagInformation
            if (status == unchecked((int)0xC0000004)) {                         // STATUS_INFO_LENGTH_MISMATCH
                Marshal.FreeHGlobal(buffer);
                length = Math.Max(length * 2, returned + 65536);
                continue;
            }
            break;
        }
        try {
            if (status != 0) throw new Exception("NtQuerySystemInformation failed, status 0x" + status.ToString("X8"));
            var result = new List<Tag>();
            int count = Marshal.ReadInt32(buffer);
            const int start = 8, size = 40; // x64 SYSTEM_POOLTAG layout
            for (int i = 0; i < count; i++) {
                IntPtr entry = IntPtr.Add(buffer, start + i * size);
                byte[] raw = new byte[4];
                Marshal.Copy(entry, raw, 0, 4);
                char[] name = new char[4];
                for (int k = 0; k < 4; k++) name[k] = (raw[k] >= 32 && raw[k] < 127) ? (char)raw[k] : '?';
                result.Add(new Tag {
                    Name = new string(name),
                    PagedAllocs = (uint)Marshal.ReadInt32(entry, 4),
                    PagedFrees = (uint)Marshal.ReadInt32(entry, 8),
                    PagedUsed = Marshal.ReadInt64(entry, 16),
                    NonPagedAllocs = (uint)Marshal.ReadInt32(entry, 24),
                    NonPagedFrees = (uint)Marshal.ReadInt32(entry, 28),
                    NonPagedUsed = Marshal.ReadInt64(entry, 32)
                });
            }
            return result;
        } finally { Marshal.FreeHGlobal(buffer); }
    }
    // For each tag, the driver files whose bytes contain it (what "findstr /m /l TAG *.sys" does).
    public static Dictionary<string, List<string>> FindInFiles(string[] files, string[] tags) {
        var result = new Dictionary<string, List<string>>();
        var needles = new List<byte[]>();
        foreach (var t in tags) { result[t] = new List<string>(); needles.Add(System.Text.Encoding.ASCII.GetBytes(t)); }
        foreach (var file in files) {
            byte[] data;
            try { data = System.IO.File.ReadAllBytes(file); } catch { continue; }
            for (int n = 0; n < needles.Count; n++) {
                byte[] s = needles[n];
                for (int i = 0; i + 4 <= data.Length; i++) {
                    if (data[i] == s[0] && data[i+1] == s[1] && data[i+2] == s[2] && data[i+3] == s[3]) {
                        result[tags[n]].Add(file); break;
                    }
                }
            }
        }
        return result;
    }
}
"@

Out-Line "=== memcheck $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') on $env:COMPUTERNAME ==="
$os = Get-CimInstance Win32_OperatingSystem
Out-Line ("Windows build: {0}   Uptime: {1:N1} h" -f $os.BuildNumber, ((Get-Date) - $os.LastBootUpTime).TotalHours)

# ---------- Overall memory ----------
$m = Get-CimInstance Win32_PerfRawData_PerfOS_Memory
$total = [double]$os.TotalVisibleMemorySize * 1KB
$avail = [double]$m.AvailableBytes
$inUse = $total - $avail
Out-Line ''
Out-Line '--- Memory overview ---'
Out-Line ("Total RAM visible        {0}" -f (MB $total))
Out-Line ("In use (total - avail)   {0}" -f (MB $inUse))
Out-Line ("Available                {0}" -f (MB $avail))
Out-Line ("Committed / limit        {0} / {1}" -f (MB $m.CommittedBytes), (MB $m.CommitLimit))
Out-Line ("Nonpaged pool            {0}" -f (MB $m.PoolNonpagedBytes))
Out-Line ("Paged pool (resident)    {0}" -f (MB $m.PoolPagedResidentBytes))
Out-Line ("Modified page list       {0}" -f (MB $m.ModifiedPageListBytes))
Out-Line ("System cache resident    {0}" -f (MB $m.SystemCacheResidentBytes))
Out-Line ("Driver code resident     {0}" -f (MB $m.SystemDriverResidentBytes))
Out-Line ("Standby (cached)         {0}" -f (MB ($m.StandbyCacheCoreBytes + $m.StandbyCacheNormalPriorityBytes + $m.StandbyCacheReserveBytes)))

# ---------- Processes ----------
$procs = Get-Process
$wsSum = ($procs | Measure-Object WorkingSet64 -Sum).Sum
$privSum = ($procs | Measure-Object PrivateMemorySize64 -Sum).Sum
$handles = ($procs | Measure-Object HandleCount -Sum).Sum
$objects = Get-CimInstance Win32_PerfRawData_PerfOS_Objects
Out-Line ''
Out-Line '--- Processes ---'
Out-Line ("Processes (Get-Process)  {0}   Process objects in kernel: {1}   Threads: {2}" -f $procs.Count, $objects.Processes, $objects.Threads)
Out-Line ("Total handles            {0:N0}" -f $handles)
Out-Line ("Sum of working sets      {0}   (shared pages counted more than once)" -f (MB $wsSum))
Out-Line ("Sum of private bytes     {0}" -f (MB $privSum))
$python = @($procs | Where-Object { $_.ProcessName -like 'python*' })
Out-Line ("Python processes         {0}   working set {1}   private {2}" -f $python.Count,
    (MB (($python | Measure-Object WorkingSet64 -Sum).Sum)), (MB (($python | Measure-Object PrivateMemorySize64 -Sum).Sum)))
$explained = $wsSum + $m.PoolNonpagedBytes + $m.PoolPagedResidentBytes + $m.ModifiedPageListBytes + $m.SystemCacheResidentBytes + $m.SystemDriverResidentBytes
Out-Line ("NOT explained by the above (rough): {0}" -f (MB ([math]::Max([double]0, [double]($inUse - $explained)))))
Out-Line ''
Out-Line 'Top 15 processes by working set:'
$procs | Sort-Object WorkingSet64 -Descending | Select-Object -First 15 | ForEach-Object {
    Out-Line ("  {0,-32} pid {1,6}  WS {2}  private {3}  handles {4,7:N0}" -f $_.ProcessName, $_.Id, (MB $_.WorkingSet64), (MB $_.PrivateMemorySize64), $_.HandleCount)
}
Out-Line 'Top 10 processes by private bytes (commit):'
$procs | Sort-Object PrivateMemorySize64 -Descending | Select-Object -First 10 | ForEach-Object {
    Out-Line ("  {0,-32} pid {1,6}  private {2}  WS {3}" -f $_.ProcessName, $_.Id, (MB $_.PrivateMemorySize64), (MB $_.WorkingSet64))
}
Out-Line 'Top 10 processes by handles:'
$procs | Sort-Object HandleCount -Descending | Select-Object -First 10 | ForEach-Object {
    Out-Line ("  {0,-32} pid {1,6}  handles {2,8:N0}" -f $_.ProcessName, $_.Id, $_.HandleCount)
}

# ---------- Pool tags (what PoolMon shows) ----------
Out-Line ''
Out-Line '--- Kernel pool tags (PoolMon) ---'
try {
    $tags = [PoolTags]::Read()
    Out-Line 'Top 20 NONPAGED pool tags:'
    Out-Line ('  {0,-6} {1,13} {2,14} {3,14} {4,14}' -f 'Tag', 'Used', 'Allocs', 'Frees', 'Outstanding')
    $topNon = $tags | Sort-Object NonPagedUsed -Descending | Select-Object -First 20
    foreach ($t in $topNon) {
        Out-Line ('  {0,-6} {1} {2,14:N0} {3,14:N0} {4,14:N0}' -f "[$($t.Name)]", (MB $t.NonPagedUsed), $t.NonPagedAllocs, $t.NonPagedFrees, ($t.NonPagedAllocs - $t.NonPagedFrees))
    }
    Out-Line 'Top 15 PAGED pool tags:'
    $topPaged = $tags | Sort-Object PagedUsed -Descending | Select-Object -First 15
    foreach ($t in $topPaged) {
        Out-Line ('  {0,-6} {1} {2,14:N0} {3,14:N0} {4,14:N0}' -f "[$($t.Name)]", (MB $t.PagedUsed), $t.PagedAllocs, $t.PagedFrees, ($t.PagedAllocs - $t.PagedFrees))
    }

    # Which driver files contain the biggest tags (same trick as: findstr /m /l /s TAG *.sys)
    Out-Line ''
    Out-Line 'Driver files containing the biggest tags (tags over 50 MB):'
    $suspects = @($topNon | Where-Object { $_.NonPagedUsed -gt 50MB }) + @($topPaged | Where-Object { $_.PagedUsed -gt 50MB })
    $sysFiles = @(Get-ChildItem "$env:SystemRoot\System32\drivers\*.sys" -ErrorAction SilentlyContinue) +
                @(Get-ChildItem "$env:SystemRoot\System32\DriverStore\FileRepository" -Recurse -Filter *.sys -ErrorAction SilentlyContinue)
    Out-Line ("  (searching {0} driver files, this can take a minute...)" -f $sysFiles.Count)
    $names = @($suspects | ForEach-Object { $_.Name } | Where-Object { -not $_.Contains('?') } | Select-Object -Unique)
    if ($names.Count) {
        $found = [PoolTags]::FindInFiles([string[]]($sysFiles | ForEach-Object { $_.FullName }), [string[]]$names)
        foreach ($name in $names) {
            $hits = @($found[$name] | ForEach-Object { Split-Path $_ -Leaf } | Select-Object -Unique)
            $joined = if ($hits.Count -gt 15) { ($hits[0..14] -join ', ') + " ... (+$($hits.Count - 15) more, generic tag)" }
                      elseif ($hits.Count) { $hits -join ', ' }
                      else { '(not found in driver files - probably the Windows kernel itself)' }
            Out-Line ("  [{0}] -> {1}" -f $name, $joined)
        }
    } else {
        Out-Line '  (no single tag is over 50 MB)'
    }
} catch {
    Out-Line ("Pool tag query failed: {0}. Run PowerShell as administrator and try again." -f $_.Exception.Message)
}

$lines | Set-Content -Path $reportPath -Encoding UTF8
Write-Host ''
Write-Host "Report saved: $reportPath" -ForegroundColor Green
Write-Host 'Done. You can close this window.'
