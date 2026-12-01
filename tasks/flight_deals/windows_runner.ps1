# Standalone runner & installer for Windows 10/11 Pro (e.g. NAS Windows VM)
# Runs 100% locally with Python + Playwright (zero Gemini Web access).
#
# Full one-shot setup (run once in Administrator PowerShell for S4U background task + Firewall):
#   powershell -ExecutionPolicy Bypass -File .\tasks\flight_deals\windows_runner.ps1 -InstallAll -RunNow

param(
    [switch]$InstallAll,
    [switch]$RegisterSchedule,
    [switch]$RestartServerOnly,
    [switch]$RunNow,
    [string]$DailyTime = "13:00",
    [int]$DashboardPort = 8787,
    [int]$Concurrency = 2,
    [string]$WbHome = ""
)

$ErrorActionPreference = "Stop"
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {}
$env:PYTHONUTF8 = "1"

$RepoDir = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path.TrimEnd("\")

if ($WbHome) {
    $WbHome = $WbHome.TrimEnd("\")
} elseif ($env:WB_HOME) {
    $WbHome = $env:WB_HOME.TrimEnd("\")
} else {
    $LocalApp = $env:LOCALAPPDATA
    if (-not $LocalApp) {
        try { $LocalApp = [Environment]::GetFolderPath("LocalApplicationData") } catch {}
    }
    if (-not $LocalApp -and $env:USERPROFILE) {
        $LocalApp = Join-Path $env:USERPROFILE "AppData\Local"
    }
    if ($LocalApp) {
        $WbHome = (Join-Path $LocalApp "gemini-workbench-local").TrimEnd("\")
    } else {
        $WbHome = (Join-Path $RepoDir "local_data").TrimEnd("\")
    }
}

$VenvDir = Join-Path $WbHome "venv"
$PythonExe = Join-Path $VenvDir "Scripts\python.exe"
$PythonwExe = Join-Path $VenvDir "Scripts\pythonw.exe"
$DashDir = Join-Path $WbHome "dashboard"
$LogsDir = Join-Path $WbHome "logs"
$HistoryLog = Join-Path $LogsDir "scheduler_history.log"

New-Item -ItemType Directory -Force -Path `
    (Join-Path $WbHome "runs"), `
    (Join-Path $DashDir "snapshots"), `
    (Join-Path $DashDir "reports"), `
    $LogsDir | Out-Null

function Write-HistoryLog([string]$Message) {
    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $entry = "[$ts] $Message"
    try {
        Add-Content -Path $HistoryLog -Value $entry -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch {}
}

function Test-IsAdministrator {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $pr = New-Object Security.Principal.WindowsPrincipal($id)
        return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Find-GitExe {
    $cmd = Get-Command git -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        "C:\Program Files\Git\cmd\git.exe",
        "C:\Program Files\Git\bin\git.exe",
        "C:\Program Files (x86)\Git\cmd\git.exe"
    )
    if ($env:LOCALAPPDATA) {
        $candidates += (Join-Path $env:LOCALAPPDATA "Programs\Git\cmd\git.exe")
    }
    foreach ($cand in $candidates) {
        if ($cand -and (Test-Path $cand)) { return $cand }
    }
    return $null
}

function Invoke-NativeLogged {
    <#
      Safely runs a native executable (python.exe, git.exe, etc.) in Windows PowerShell 5.1 & 7+
      without letting stderr warnings raise terminating NativeCommandError exceptions.
      Streams every line immediately to the provided log files and returns the real $LASTEXITCODE.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [string[]]$LogFiles = @(),
        [switch]$EchoHost
    )
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        $global:LASTEXITCODE = 0
        & $FilePath @Arguments 2>&1 | ForEach-Object {
            $line = if ($_ -is [System.Management.Automation.ErrorRecord]) {
                $_.ToString()
            } else {
                "$_"
            }
            foreach ($lf in $LogFiles) {
                if ($lf) {
                    Add-Content -Path $lf -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
                }
            }
            if ($EchoHost) {
                Write-Host $line
            }
        }
        $code = $LASTEXITCODE
        if ($null -eq $code) { return 0 }
        return [int]$code
    } finally {
        $ErrorActionPreference = $prevEap
    }
}

function Ensure-Venv {
    if (-not (Test-Path $PythonExe)) {
        Write-Host "[windows_runner] Initializing isolated Python venv at $VenvDir..."
        $uvCmd = Get-Command uv -ErrorAction SilentlyContinue
        if ($uvCmd) {
            $rc1 = Invoke-NativeLogged -FilePath $uvCmd.Source -Arguments @("venv", $VenvDir) -EchoHost
            if ($rc1 -ne 0) { throw "uv venv failed with exit code $rc1" }
            $rc2 = Invoke-NativeLogged -FilePath $uvCmd.Source -Arguments @(
                "pip", "install", "--python", $PythonExe,
                "duckdb", "polars", "pyarrow", "pydantic", "httpx",
                "selectolax", "beautifulsoup4", "playwright", "tenacity"
            ) -EchoHost
            if ($rc2 -ne 0) { throw "uv pip install failed with exit code $rc2" }
        } else {
            $pyCmd = Get-Command python -ErrorAction Stop
            $rc1 = Invoke-NativeLogged -FilePath $pyCmd.Source -Arguments @("-m", "venv", $VenvDir) -EchoHost
            if ($rc1 -ne 0) { throw "python -m venv failed with exit code $rc1" }
            $rc2 = Invoke-NativeLogged -FilePath $PythonExe -Arguments @("-m", "pip", "install", "--upgrade", "pip") -EchoHost
            if ($rc2 -ne 0) { throw "pip upgrade failed with exit code $rc2" }
            $rc3 = Invoke-NativeLogged -FilePath $PythonExe -Arguments @(
                "-m", "pip", "install",
                "duckdb", "polars", "pyarrow", "pydantic", "httpx",
                "selectolax", "beautifulsoup4", "playwright", "tenacity"
            ) -EchoHost
            if ($rc3 -ne 0) { throw "pip install failed with exit code $rc3" }
        }
        $pwExe = Join-Path $VenvDir "Scripts\playwright.exe"
        $rcPw = Invoke-NativeLogged -FilePath $pwExe -Arguments @("install", "chromium") -EchoHost
        if ($rcPw -ne 0) { throw "playwright install chromium failed with exit code $rcPw" }
    }
}

function Ensure-FirewallRule {
    $RuleName = "FlightDealsDashboard_LAN_$DashboardPort"
    try {
        Get-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
        New-NetFirewallRule -DisplayName $RuleName `
            -Direction Inbound `
            -Profile Any `
            -RemoteAddress @("LocalSubnet", "100.64.0.0/10", "192.168.0.0/16", "10.0.0.0/8", "172.16.0.0/12") `
            -Protocol TCP `
            -LocalPort $DashboardPort `
            -Action Allow `
            -ErrorAction Stop | Out-Null
        Write-Host "[windows_runner] Configured Windows Firewall TCP port $DashboardPort (LAN + Tailscale 100.64.0.0/10)."
    } catch {
        Write-Host "[windows_runner] Note: Run once in Administrator PowerShell to open Firewall for LAN & Tailscale:"
        Write-Host "  New-NetFirewallRule -DisplayName '$RuleName' -Direction Inbound -Profile Any -RemoteAddress LocalSubnet,100.64.0.0/10,192.168.0.0/16,10.0.0.0/8,172.16.0.0/12 -Protocol TCP -LocalPort $DashboardPort -Action Allow"
    }
}

function Stop-DashboardServer {
    Stop-ScheduledTask -TaskName "FlightDealsDashboardServer" -ErrorAction SilentlyContinue
    $Pids = Get-NetTCPConnection -LocalPort $DashboardPort -State Listen -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty OwningProcess -Unique
    foreach ($p in $Pids) {
        if ($p -and $p -gt 4) {
            Write-Host "[windows_runner] Killing process tree PID $p on port $DashboardPort..."
            Invoke-NativeLogged -FilePath "taskkill.exe" -Arguments @("/F", "/T", "/PID", "$p") | Out-Null
            Stop-Process -Id $p -Force -ErrorAction SilentlyContinue
        }
    }
    Start-Sleep -Seconds 2
    $StillListening = Get-NetTCPConnection -LocalPort $DashboardPort -State Listen -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty OwningProcess -Unique
    if ($StillListening) {
        throw "Port $DashboardPort is STILL held by PID $($StillListening -join ','). Please run PowerShell as Administrator ('管理者として実行') to stop the elevated process."
    }
}

function New-SafeBackgroundPrincipal {
    if (-not (Test-IsAdministrator)) {
        return $null
    }
    try {
        $UserId = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        return (New-ScheduledTaskPrincipal -UserId $UserId -LogonType S4U -RunLevel Limited)
    } catch {
        return $null
    }
}

function Register-DashboardServerTask {
    $RunnerPy = if (Test-Path $PythonwExe) { $PythonwExe } else { $PythonExe }
    $ServeScript = Join-Path $RepoDir "tasks\flight_deals\serve_dashboard.py"
    # Omit --dir so serve_dashboard.py auto-discovers the active dashboard directory in pure Python
    # without any Windows command-line quote escaping issues!
    $SrvAction = New-ScheduledTaskAction -Execute $RunnerPy -Argument "`"$ServeScript`" --port $DashboardPort"
    $Principal = New-SafeBackgroundPrincipal
    $SrvTriggers = if ($null -ne $Principal) {
        @((New-ScheduledTaskTrigger -AtStartup), (New-ScheduledTaskTrigger -AtLogOn))
    } else {
        @((New-ScheduledTaskTrigger -AtLogOn))
    }
    $SrvSettings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -MultipleInstances IgnoreNew `
        -RestartCount 3 `
        -RestartInterval (New-TimeSpan -Minutes 1) `
        -ExecutionTimeLimit ([TimeSpan]::Zero)

    if ($null -ne $Principal) {
        try {
            Register-ScheduledTask -TaskName "FlightDealsDashboardServer" `
                -Action $SrvAction -Trigger $SrvTriggers -Settings $SrvSettings -Principal $Principal -Force | Out-Null
            Write-Host "[windows_runner] Registered 'FlightDealsDashboardServer' with S4U background logon (AtStartup + AtLogOn)."
            return
        } catch {
            Write-Warning "[windows_runner] S4U registration for FlightDealsDashboardServer failed ($_), falling back to interactive logon."
        }
    }
    Register-ScheduledTask -TaskName "FlightDealsDashboardServer" `
        -Action $SrvAction -Trigger (New-ScheduledTaskTrigger -AtLogOn) -Settings $SrvSettings -Force | Out-Null
}

function Ensure-DashboardServer([switch]$ForceRestart) {
    if ($ForceRestart) {
        Stop-DashboardServer
    }
    $Listening = Get-NetTCPConnection -LocalPort $DashboardPort -State Listen -ErrorAction SilentlyContinue
    if (-not $Listening) {
        if (Get-ScheduledTask -TaskName "FlightDealsDashboardServer" -ErrorAction SilentlyContinue) {
            Start-ScheduledTask -TaskName "FlightDealsDashboardServer" -ErrorAction SilentlyContinue
            for ($w = 0; $w -lt 5; $w++) {
                Start-Sleep -Seconds 1
                $Listening = Get-NetTCPConnection -LocalPort $DashboardPort -State Listen -ErrorAction SilentlyContinue
                if ($Listening) { break }
            }
        }
        if (-not $Listening) {
            $RunnerPy = if (Test-Path $PythonwExe) { $PythonwExe } else { $PythonExe }
            $ServeScript = Join-Path $RepoDir "tasks\flight_deals\serve_dashboard.py"
            Start-Process -FilePath $RunnerPy -ArgumentList @($ServeScript, "--port", "$DashboardPort") -WindowStyle Hidden
            Start-Sleep -Seconds 2
        }
    }

    try {
        $Health = Invoke-RestMethod -Uri "http://127.0.0.1:${DashboardPort}/healthz" -TimeoutSec 5
        Write-Host "[windows_runner] Server health OK (HTTP 200): dir=$($Health.dashboard_dir), snapshots=$($Health.snapshot_count)"
    } catch {
        if (-not $ForceRestart) {
            Write-Warning "[windows_runner] /healthz check failed on port ${DashboardPort} (legacy SimpleHTTP process may be lingering); attempting server restart..."
            try {
                Stop-DashboardServer
                $RunnerPy = if (Test-Path $PythonwExe) { $PythonwExe } else { $PythonExe }
                $ServeScript = Join-Path $RepoDir "tasks\flight_deals\serve_dashboard.py"
                Start-Process -FilePath $RunnerPy -ArgumentList @($ServeScript, "--port", "$DashboardPort") -WindowStyle Hidden
                Start-Sleep -Seconds 2
                $Health2 = Invoke-RestMethod -Uri "http://127.0.0.1:${DashboardPort}/healthz" -TimeoutSec 5
                Write-Host "[windows_runner] Server restarted & health OK: dir=$($Health2.dashboard_dir), snapshots=$($Health2.snapshot_count)"
                return
            } catch {
                Write-Warning "[windows_runner] Automatic server restart failed: $_"
            }
        } else {
            Write-Warning "[windows_runner] Server health check failed on port ${DashboardPort}: $_"
        }
    }
}

function Print-AccessUrls {
    $AllIps = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" } |
        Select-Object -ExpandProperty IPAddress
    foreach ($ip in $AllIps) {
        if ($ip -like "100.*") {
            Write-Host "  -> Tailscale URL (recommended): http://${ip}:${DashboardPort}/"
        } else {
            Write-Host "  -> Adapter IP URL             : http://${ip}:${DashboardPort}/"
        }
    }
}

if ($RestartServerOnly) {
    Ensure-Venv
    Register-DashboardServerTask
    Ensure-FirewallRule
    Ensure-DashboardServer -ForceRestart
    Print-AccessUrls
    exit 0
}

if ($InstallAll -or $RegisterSchedule) {
    Ensure-Venv
    $ScriptPath = ($MyInvocation.MyCommand.Path).TrimEnd("\")

    $DailyAction = New-ScheduledTaskAction -Execute "powershell.exe" `
        -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ScriptPath`" -WbHome `"$WbHome`" -DashboardPort $DashboardPort -Concurrency $Concurrency"
    $DailyTrigger = New-ScheduledTaskTrigger -Daily -At $DailyTime
    $TaskSettings = New-ScheduledTaskSettingsSet `
        -StartWhenAvailable `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -MultipleInstances IgnoreNew `
        -RestartCount 2 `
        -RestartInterval (New-TimeSpan -Minutes 5) `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 45)

    $Principal = New-SafeBackgroundPrincipal
    $RegisteredS4U = $false
    if ($null -ne $Principal) {
        try {
            Register-ScheduledTask -TaskName "DailyFlightDeals15Routes" `
                -Action $DailyAction -Trigger $DailyTrigger -Settings $TaskSettings -Principal $Principal -Force | Out-Null
            $RegisteredS4U = $true
        } catch {
            Write-Warning "[windows_runner] S4U registration for DailyFlightDeals15Routes failed ($_), falling back to interactive logon."
        }
    }
    if (-not $RegisteredS4U) {
        Register-ScheduledTask -TaskName "DailyFlightDeals15Routes" `
            -Action $DailyAction -Trigger $DailyTrigger -Settings $TaskSettings -Force | Out-Null
        if (-not (Test-IsAdministrator)) {
            Write-Warning "[windows_runner] Tip: Re-run -InstallAll once in Administrator PowerShell ('管理者として実行') so tasks run even when logged off (S4U)."
        }
    }

    Register-DashboardServerTask
    Ensure-FirewallRule
    Ensure-DashboardServer -ForceRestart
    $ModeText = if ($RegisteredS4U) { "S4U unattended background" } else { "Interactive (logged-on user)" }
    Write-Host "[windows_runner] Registered 'DailyFlightDeals15Routes' (Daily at $DailyTime, $ModeText) & 'FlightDealsDashboardServer'."
    Write-HistoryLog "REGISTER DailyFlightDeals15Routes time=$DailyTime mode=$ModeText wb_home=$WbHome"
    Print-AccessUrls

    if (-not $RunNow) {
        exit 0
    }
}

$RunDate = (Get-Date).ToString("yyyy-MM-dd")
$RunStamp = (Get-Date).ToString("yyyyMMdd-HHmmss")
$RunDir = Join-Path (Join-Path $WbHome "runs") "$RunStamp-flight-deals"
$ReportPath = Join-Path (Join-Path $DashDir "reports") "$RunDate.md"
$LatestReport = Join-Path (Join-Path $DashDir "reports") "latest.md"
$SnapPath = Join-Path (Join-Path $DashDir "snapshots") "$RunDate.json"
$IndexHtml = Join-Path $DashDir "index.html"
$LastLogFile = Join-Path $LogsDir "last_run.log"
$DayLogFile = Join-Path $LogsDir "$RunDate.log"

$RunHeader = "===== Flight Deals Run Started: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz') (WbHome=$WbHome) ====="
Set-Content -Path $LastLogFile -Value $RunHeader -Encoding UTF8 -ErrorAction SilentlyContinue
Add-Content -Path $DayLogFile -Value $RunHeader -Encoding UTF8 -ErrorAction SilentlyContinue
Write-HistoryLog "START run_date=$RunDate wb_home=$WbHome"

try {
    Ensure-Venv

    Get-ChildItem -Path (Join-Path $WbHome "runs") -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-7) } |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue

    Get-ChildItem -Path $LogsDir -Filter "20*.log" -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-30) } |
        Remove-Item -Force -ErrorAction SilentlyContinue

    $GitExe = Find-GitExe
    if ($GitExe) {
        $gitRc = Invoke-NativeLogged -FilePath $GitExe -Arguments @("-C", $RepoDir, "pull", "--ff-only", "origin", "main") `
            -LogFiles @($DayLogFile, $LastLogFile)
        Write-HistoryLog "GIT_PULL exit=$gitRc"
    } else {
        Write-HistoryLog "GIT_PULL skipped (git.exe not found)"
    }

    $RunScript = Join-Path $RepoDir "tasks\flight_deals\run.py"
    $RunArgs = @(
        $RunScript,
        "--run-dir", $RunDir,
        "--out", $ReportPath,
        "--json-out", $SnapPath,
        "--concurrency", "$Concurrency",
        "--save-parquet"
    )

    $RunExitCode = 1
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        if ($attempt -gt 1) {
            $retryMsg = "[windows_runner] Attempt 1 exited with code $RunExitCode; retrying in 15s (resuming same-day checkpoint in $RunDir)..."
            Add-Content -Path $DayLogFile -Value $retryMsg -Encoding UTF8 -ErrorAction SilentlyContinue
            Add-Content -Path $LastLogFile -Value $retryMsg -Encoding UTF8 -ErrorAction SilentlyContinue
            Write-Host $retryMsg
            Write-HistoryLog "RETRY attempt=$attempt prev_exit=$RunExitCode"
            Start-Sleep -Seconds 15
        }
        $RunExitCode = Invoke-NativeLogged -FilePath $PythonExe -Arguments $RunArgs `
            -LogFiles @($DayLogFile, $LastLogFile) -EchoHost
        Write-HistoryLog "RUN_PY attempt=$attempt exit=$RunExitCode"
        if ($RunExitCode -eq 0) {
            break
        }
    }

    if (Test-Path $ReportPath) {
        Copy-Item -Force $ReportPath $LatestReport
    }

    $DashExitCode = 0
    if (Test-Path $SnapPath) {
        $DashScript = Join-Path $RepoDir "tasks\flight_deals\dashboard.py"
        $DashExitCode = Invoke-NativeLogged -FilePath $PythonExe -Arguments @(
            $DashScript,
            "--snapshots-dir", (Join-Path $DashDir "snapshots"),
            "--out", $IndexHtml,
            "--mode", "standalone"
        ) -LogFiles @($DayLogFile, $LastLogFile) -EchoHost
        Write-HistoryLog "DASHBOARD_PY exit=$DashExitCode"
    } else {
        Write-HistoryLog "DASHBOARD_PY skipped (snapshot missing: $SnapPath)"
    }

    Ensure-DashboardServer

    if ($RunExitCode -ne 0) {
        Write-HistoryLog "FAILED run_exit=$RunExitCode dash_exit=$DashExitCode"
        throw "run.py exited with non-zero code $RunExitCode (see $DayLogFile)"
    }
    if ($DashExitCode -ne 0) {
        Write-HistoryLog "FAILED dash_exit=$DashExitCode"
        throw "dashboard.py exited with non-zero code $DashExitCode (see $DayLogFile)"
    }

    Write-HistoryLog "SUCCESS report=$LatestReport snapshot=$SnapPath"
    Write-Host "[windows_runner] Completed! Report: $LatestReport"
    Print-AccessUrls
} catch {
    $errMsg = "[windows_runner] FATAL ERROR: $($_.Exception.Message)"
    Add-Content -Path $DayLogFile -Value $errMsg -Encoding UTF8 -ErrorAction SilentlyContinue
    Add-Content -Path $LastLogFile -Value $errMsg -Encoding UTF8 -ErrorAction SilentlyContinue
    Write-HistoryLog "EXCEPTION $($_.Exception.Message)"
    throw
}
