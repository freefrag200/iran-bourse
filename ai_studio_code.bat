@echo off
setlocal
title OpenTick Pro Launcher
set "OPENTICK_BAT=%~f0"
set "OPENTICK_DIR=%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$c=[System.IO.File]::ReadAllText($env:OPENTICK_BAT,[System.Text.Encoding]::UTF8); $m='##POWERSHELL_'+'START##'; $p=$c.IndexOf($m); if($p -ge 0){ & ([ScriptBlock]::Create($c.Substring($p+$m.Length))) } else { exit 1 }"
exit /b %errorlevel%

##POWERSHELL_START##
$ErrorActionPreference = 'Continue'

# ---- 1. Resolve Project Folder ----
$projDir = $env:OPENTICK_DIR.TrimEnd('\')
if (-not (Test-Path (Join-Path $projDir 'opentick.tsx'))) {
    if (Test-Path 'D:\opentick-main\opentick.tsx') {
        $projDir = 'D:\opentick-main'
    } else {
        Write-Host '[ERROR] opentick.tsx was not found.' -ForegroundColor Red
        Write-Host "Checked: $projDir and D:\opentick-main" -ForegroundColor DarkGray
        [void](Read-Host 'Press Enter to exit')
        exit 1
    }
}
Set-Location $projDir

# ---- 2. Load .env if present ----
$envFile = Join-Path $projDir '.env'
if (Test-Path $envFile) {
    Get-Content $envFile -Encoding UTF8 | ForEach-Object {
        $line = $_.Trim()
        if (-not $line -or $line.StartsWith('#')) { return }
        $eq = $line.IndexOf('=')
        if ($eq -gt 0) {
            $k = $line.Substring(0, $eq).Trim()
            $v = $line.Substring($eq + 1).Trim().Trim('"').Trim("'")
            if ($k -match '^[A-Za-z_][A-Za-z0-9_]*$') {
                [System.Environment]::SetEnvironmentVariable($k, $v, 'Process')
            }
        }
    }
}

$Port = 3000
if ($env:PORT -match '^\d+$') {
    $pNum = [int]$env:PORT
    if ($pNum -ge 1 -and $pNum -le 65535) { $Port = $pNum }
}
$AppUrl = "http://localhost:$Port"

# ---- 3. Win32 Job Object (Kills child Node tree automatically when console closes) ----
$jobHandle = [IntPtr]::Zero
try {
    $jobCode = @'
using System;
using System.Runtime.InteropServices;

public static class OpenTickJob {
    [StructLayout(LayoutKind.Sequential)]
    struct JOBOBJECT_BASIC_LIMIT_INFORMATION {
        public Int64 PerProcessUserTimeLimit;
        public Int64 PerJobUserTimeLimit;
        public UInt32 LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public UInt32 ActiveProcessLimit;
        public UIntPtr Affinity;
        public UInt32 PriorityClass;
        public UInt32 SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct IO_COUNTERS {
        public UInt64 ReadOperationCount;
        public UInt64 WriteOperationCount;
        public UInt64 OtherOperationCount;
        public UInt64 ReadTransferCount;
        public UInt64 WriteTransferCount;
        public UInt64 OtherTransferCount;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr CreateJobObject(IntPtr lpJobAttributes, string lpName);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool SetInformationJobObject(IntPtr hJob, int infoType, IntPtr lpJobObjectInfo, UInt32 cbJobObjectInfoLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr hObject);

    public static IntPtr CreateKillOnCloseJob() {
        IntPtr job = CreateJobObject(IntPtr.Zero, null);
        if (job == IntPtr.Zero) return IntPtr.Zero;
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
        info.BasicLimitInformation.LimitFlags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        int len = Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
        IntPtr ptr = Marshal.AllocHGlobal(len);
        try {
            Marshal.StructureToPtr(info, ptr, false);
            if (!SetInformationJobObject(job, 9, ptr, (UInt32)len)) {
                CloseHandle(job);
                return IntPtr.Zero;
            }
        } finally {
            Marshal.FreeHGlobal(ptr);
        }
        return job;
    }
}
'@
    Add-Type -TypeDefinition $jobCode -ErrorAction Stop
    $jobHandle = [OpenTickJob]::CreateKillOnCloseJob()
} catch {
    $jobHandle = [IntPtr]::Zero
}

# ---- 4. Helper Functions ----
function Test-PortOpen([int]$CheckPort) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $client.BeginConnect('127.0.0.1', $CheckPort, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne(160) -and $client.Connected) {
            return $true
        }
        return $false
    } catch {
        return $false
    } finally {
        try { $client.Close() } catch {}
    }
}

function Get-ListeningPid([int]$CheckPort) {
    try {
        $conns = Get-NetTCPConnection -LocalPort $CheckPort -State Listen -ErrorAction Stop
        foreach ($c in $conns) {
            if ($c.OwningProcess -gt 0) { return [int]$c.OwningProcess }
        }
    } catch {}
    try {
        $lines = netstat -ano -p TCP | Select-String (":$CheckPort\s+.*LISTENING\s+(\d+)")
        foreach ($m in $lines) {
            if ($m.Matches.Count -gt 0) { return [int]$m.Matches[0].Groups[1].Value }
        }
    } catch {}
    return 0
}

function Stop-ProcTree([int]$TargetPid) {
    if ($TargetPid -le 0) { return }
    try {
        & taskkill.exe /F /T /PID $TargetPid >$null 2>&1
    } catch {}
    try {
        Stop-Process -Id $TargetPid -Force -ErrorAction SilentlyContinue
    } catch {}
}

function Get-ServerStatusJson([int]$CheckPort) {
    try {
        $wc = New-Object System.Net.WebClient
        $wc.Proxy = $null
        $wc.Encoding = [System.Text.Encoding]::UTF8
        $raw = $wc.DownloadString("http://127.0.0.1:$CheckPort/api/market/status")
        return ($raw | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Write-Log([string]$Msg, [string]$Level = 'INFO') {
    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    try {
        Add-Content -Path $script:LogFile -Value "[$ts] [$Level] $Msg" -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch {}
}

function Show-Banner([string]$NodeVer) {
    Clear-Host
    Write-Host '======================================================================' -ForegroundColor DarkCyan
    Write-Host '   OpenTick (Boursnegar)  -  Pro Local Server Launcher' -ForegroundColor Cyan
    Write-Host '======================================================================' -ForegroundColor DarkCyan
    Write-Host "  Project : $projDir" -ForegroundColor Gray
    Write-Host "  URL     : $AppUrl" -ForegroundColor Green
    Write-Host "  Node.js : $NodeVer   |   .env: $(if (Test-Path $envFile) { 'Loaded' } else { 'None' })   |   Kernel Guard: $(if ($jobHandle -ne [IntPtr]::Zero) { 'Active' } else { 'Fallback' })" -ForegroundColor Gray
    Write-Host '----------------------------------------------------------------------' -ForegroundColor DarkGray
    Write-Host '  Hotkeys : [O] Open Browser   [R] Restart   [S] Status/RAM' -ForegroundColor Yellow
    Write-Host '            [D] Project Folder [L] Log File  [Q] Stop & Exit' -ForegroundColor Yellow
    Write-Host '======================================================================' -ForegroundColor DarkCyan
    Write-Host ''
}

function Show-LiveStatus([System.Diagnostics.Process]$Proc, [datetime]$StartTime) {
    $uptime = (Get-Date) - $StartTime
    $memMb = '—'
    $procId = '—'
    if ($Proc -and -not $Proc.HasExited) {
        try {
            $Proc.Refresh()
            $procId = $Proc.Id
            $memMb = [math]::Round($Proc.WorkingSet64 / 1MB, 1)
        } catch {}
    }
    $st = Get-ServerStatusJson $Port
    Write-Host ''
    Write-Host '--- Live Status Snapshot ---' -ForegroundColor Cyan
    Write-Host ("  PID: {0}  |  RAM: {1} MB  |  Uptime: {2:hh\:mm\:ss}" -f $procId, $memMb, $uptime) -ForegroundColor White
    if ($st) {
        Write-Host ("  Market Phase: {0}  |  SSE Clients: {1}  |  Cache Entries: {2}  |  Proxy: {3}" -f $st.marketPhase, $st.sseClients, $st.cacheSize, $(if ($st.proxyConfigured) { 'ON' } else { 'Direct' })) -ForegroundColor Green
    } else {
        Write-Host '  API Status: Server is still initializing or unreachable.' -ForegroundColor Yellow
    }
    Write-Host '----------------------------' -ForegroundColor Cyan
    Write-Host ''
}

function Start-OpenTickServer {
    $cliMjs = Join-Path $projDir 'node_modules\tsx\dist\cli.mjs'
    $tsxCmd = Join-Path $projDir 'node_modules\.bin\tsx.cmd'

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.WorkingDirectory = $projDir
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $false

    if (Test-Path $cliMjs) {
        $psi.FileName = 'node'
        $psi.Arguments = "`"$cliMjs`" opentick.tsx"
    } elseif (Test-Path $tsxCmd) {
        $psi.FileName = 'cmd.exe'
        $psi.Arguments = "/c `"`"$tsxCmd`" opentick.tsx`""
    } else {
        $psi.FileName = 'cmd.exe'
        $psi.Arguments = '/c npx.cmd tsx opentick.tsx'
    }

    $p = [System.Diagnostics.Process]::Start($psi)
    if ($p -and $jobHandle -ne [IntPtr]::Zero) {
        try { [void][OpenTickJob]::AssignProcessToJobObject($jobHandle, $p.Handle) } catch {}
    }
    return $p
}

# ---- 5. Log Setup (Keep last 5 logs) ----
$logsDir = Join-Path $projDir 'logs'
if (-not (Test-Path $logsDir)) { New-Item -ItemType Directory -Path $logsDir -Force | Out-Null }
Get-ChildItem -Path $logsDir -Filter 'launcher-*.log' -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending |
    Select-Object -Skip 4 |
    Remove-Item -Force -ErrorAction SilentlyContinue
$script:LogFile = Join-Path $logsDir ("launcher-" + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.log')

# ---- 6. Pre-flight Checks (Node.js & node_modules) ----
$nodeCmd = Get-Command node -ErrorAction SilentlyContinue
if (-not $nodeCmd) {
    Write-Host '[ERROR] Node.js was not found in PATH. Please install Node.js 20+.' -ForegroundColor Red
    [void](Read-Host 'Press Enter to exit')
    exit 1
}
$nodeVer = (& node -v 2>$null).Trim()
if ($nodeVer -match '^v(\d+)\.') {
    $major = [int]$Matches[1]
    if ($major -lt 20) {
        Write-Host "[WARN] Detected Node.js $nodeVer. Node.js 20+ is strongly recommended." -ForegroundColor Yellow
    }
}

if (-not (Test-Path (Join-Path $projDir 'node_modules'))) {
    Write-Host '[WARN] node_modules folder is missing.' -ForegroundColor Yellow
    $ans = Read-Host 'Run "npm install" automatically now? (Y/N)'
    if ($ans -match '^[Yy]') {
        & npm.cmd install
        if ($LASTEXITCODE -ne 0) {
            Write-Host '[ERROR] npm install failed.' -ForegroundColor Red
            [void](Read-Host 'Press Enter to exit')
            exit 1
        }
    } else {
        exit 1
    }
}

# ---- 7. Smart Existing-Instance Detection (with 4-second auto-open) ----
if (Test-PortOpen $Port) {
    $existingPid = Get-ListeningPid $Port
    $st = Get-ServerStatusJson $Port
    Clear-Host
    Write-Host '======================================================================' -ForegroundColor Yellow
    Write-Host "  Port $Port is ALREADY ACTIVE (PID: $existingPid)" -ForegroundColor Yellow
    if ($st) { Write-Host "  OpenTick API is healthy (Phase: $($st.marketPhase), Cache: $($st.cacheSize))" -ForegroundColor Green }
    Write-Host '======================================================================' -ForegroundColor Yellow
    Write-Host '  [O] Open Browser Now (auto-select in 4 seconds)' -ForegroundColor Cyan
    Write-Host '  [R] Restart Server (Kill old process & start fresh)' -ForegroundColor White
    Write-Host '  [S] Stop Running Server & Exit' -ForegroundColor Red
    Write-Host ''

    $choice = 'O'
    $deadline = (Get-Date).AddSeconds(4)
    while ((Get-Date) -lt $deadline) {
        try {
            if ([Console]::KeyAvailable) {
                $k = [Console]::ReadKey($true).KeyChar.ToString().ToUpper()
                if ($k -in @('O', 'R', 'S')) { $choice = $k; break }
            }
        } catch { break }
        Start-Sleep -Milliseconds 100
    }

    if ($choice -eq 'O') {
        Start-Process $AppUrl
        exit 0
    } elseif ($choice -eq 'S') {
        $owner = Get-Process -Id $existingPid -ErrorAction SilentlyContinue
        if ($owner -and $owner.ProcessName -match 'node|cmd|powershell') {
            Stop-ProcTree $existingPid
            Write-Host "[OK] Server (PID $existingPid) stopped cleanly." -ForegroundColor Green
        } else {
            Write-Host "[WARN] Process on port $Port is '$($owner.ProcessName)', skipped automatic kill." -ForegroundColor Yellow
            [void](Read-Host 'Press Enter to exit')
        }
        Start-Sleep -Milliseconds 600
        exit 0
    } elseif ($choice -eq 'R') {
        Stop-ProcTree $existingPid
        Start-Sleep -Milliseconds 600
    }
}

# ---- 8. Main Supervised Run Loop ----
$serverProc = $null
$firstBoot = $true
$crashCount = 0
$lastBootAt = Get-Date
$userQuit = $false

try {
    try { [Console]::TreatControlCAsInput = $true } catch {}

    while (-not $userQuit) {
        Show-Banner $nodeVer
        $host.UI.RawUI.WindowTitle = "OpenTick Server - Starting ($AppUrl)..."
        Write-Log "Starting OpenTick server on port $Port..."

        $lastBootAt = Get-Date
        $serverProc = Start-OpenTickServer
        $browserOpened = -not $firstBoot
        $readyAnnounced = $false

        while ($serverProc -and -not $serverProc.HasExited) {
            if (-not $readyAnnounced -and (Test-PortOpen $Port)) {
                $readyAnnounced = $true
                $host.UI.RawUI.WindowTitle = "OpenTick Server [RUNNING] - $AppUrl"
                Write-Log "Server listening on $AppUrl (PID $($serverProc.Id))"
                if (-not $browserOpened) {
                    $browserOpened = $true
                    $firstBoot = $false
                    Start-Sleep -Milliseconds 250
                    Start-Process $AppUrl
                }
            }

            try {
                if ([Console]::KeyAvailable) {
                    $keyInfo = [Console]::ReadKey($true)
                    $isCtrlC = ($keyInfo.Modifiers -band [ConsoleModifiers]::Control) -and ($keyInfo.Key -eq [ConsoleKey]::C)
                    $ch = $keyInfo.KeyChar.ToString().ToUpper()

                    if ($isCtrlC -or $ch -eq 'Q') {
                        $userQuit = $true
                        Write-Host "`n[Launcher] Shutting down OpenTick server..." -ForegroundColor Yellow
                        Write-Log 'User requested shutdown.'
                        break
                    } elseif ($ch -eq 'O') {
                        Write-Host "[Launcher] Opening $AppUrl ..." -ForegroundColor Cyan
                        Start-Process $AppUrl
                    } elseif ($ch -eq 'R') {
                        Write-Host "`n[Launcher] Restarting OpenTick server..." -ForegroundColor Yellow
                        Write-Log 'User requested restart.'
                        Stop-ProcTree $serverProc.Id
                        $crashCount = 0
                        Start-Sleep -Milliseconds 500
                        break
                    } elseif ($ch -eq 'S') {
                        Show-LiveStatus $serverProc $lastBootAt
                    } elseif ($ch -eq 'D') {
                        Start-Process explorer.exe $projDir
                    } elseif ($ch -eq 'L') {
                        Start-Process notepad.exe $script:LogFile
                    }
                }
            } catch {}

            Start-Sleep -Milliseconds 180
        }

        if ($userQuit) { break }

        # Handle unexpected exit vs manual restart
        if ($serverProc -and $serverProc.HasExited) {
            $exitCode = $serverProc.ExitCode
            $ranFor = ((Get-Date) - $lastBootAt).TotalSeconds
            if ($ranFor -gt 45) { $crashCount = 0 }

            # If exitCode != 0 and wasn't killed by manual restart
            if ($exitCode -ne 0) {
                $crashCount++
                Write-Log "Server exited with code $exitCode (crash #$crashCount)." 'ERROR'
                if ($crashCount -gt 3) {
                    Write-Host "`n[ERROR] Server crashed 3 times consecutively (ExitCode: $exitCode)." -ForegroundColor Red
                    Write-Host "Check log: $script:LogFile" -ForegroundColor DarkGray
                    [void](Read-Host 'Press Enter to exit')
                    break
                }
                Write-Host "`n[WARN] Server stopped unexpectedly (code $exitCode). Auto-restarting in 3s... (Press Q to cancel)" -ForegroundColor Yellow
                $cancel = $false
                for ($w = 0; $w -lt 30; $w++) {
                    try {
                        if ([Console]::KeyAvailable -and [Console]::ReadKey($true).KeyChar.ToString().ToUpper() -eq 'Q') {
                            $cancel = $true; break
                        }
                    } catch {}
                    Start-Sleep -Milliseconds 100
                }
                if ($cancel) { break }
            }
        }
    }
} finally {
    try { [Console]::TreatControlCAsInput = $false } catch {}
    if ($serverProc -and -not $serverProc.HasExited) {
        Stop-ProcTree $serverProc.Id
    }
    $leftover = Get-ListeningPid $Port
    if ($leftover -gt 0) {
        $lp = Get-Process -Id $leftover -ErrorAction SilentlyContinue
        if ($lp -and $lp.ProcessName -eq 'node') { Stop-ProcTree $leftover }
    }
    if ($jobHandle -ne [IntPtr]::Zero) {
        try { [void][OpenTickJob]::CloseHandle($jobHandle) } catch {}
    }
    Write-Log 'Launcher exited cleanly.'
}