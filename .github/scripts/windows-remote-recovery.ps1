[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$StatePath
)

$ErrorActionPreference = 'Stop'
$script:State = $null
$script:LogPath = $null
$script:SummaryPath = $null
$script:SessionExpired = $false
$script:VncReadyLogged = $false
$script:BridgeReadyLogged = $false
$script:TunnelReadyLogged = $false

function Write-RecoveryLog {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [switch]$PublishSummary
    )

    $line = '{0} {1}' -f (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ'), $Message
    Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
    Write-Output $line

    if ($PublishSummary -and -not [string]::IsNullOrWhiteSpace($script:SummaryPath)) {
        try {
            @"
 
### Windows remote desktop recovery
$Message

Time: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss K')
"@ | Out-File -LiteralPath $script:SummaryPath -Append -Encoding utf8
        }
        catch {
            Add-Content -LiteralPath $script:LogPath -Value ("SUMMARY_WRITE_FAILED: " + $_.Exception.Message) -Encoding UTF8
        }
    }
}

function Save-RecoveryState {
    $script:State | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $StatePath -Encoding UTF8
}

function Test-LocalPort {
    param([int]$Port)
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $result = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
        $connected = $result.AsyncWaitHandle.WaitOne(1500, $false)
        if ($connected -and $client.Connected) {
            $client.EndConnect($result)
            $client.Close()
            return $true
        }
        $client.Close()
        return $false
    }
    catch {
        return $false
    }
}

function Test-BridgeHttp {
    try {
        $response = Invoke-WebRequest -Uri 'http://127.0.0.1:6080/vnc.html' -UseBasicParsing -TimeoutSec 5
        return ($response.StatusCode -eq 200)
    }
    catch {
        return $false
    }
}

function Get-VerifiedProcess {
    param([ValidateSet('websockify', 'cloudflared')][string]$Kind)

    foreach ($process in @(Get-CimInstance -ClassName Win32_Process -ErrorAction SilentlyContinue)) {
        $command = [string]$process.CommandLine
        if ([string]::IsNullOrWhiteSpace($command)) { continue }

        if ($Kind -eq 'websockify') {
            if (($process.Name -match '^(python|pythonw)\.exe$') -and
                ($command -match '(?i)-m\s+websockify') -and
                ($command -match '127\.0\.0\.1:6080')) {
                return $process
            }
        }
        elseif (($process.Name -ieq 'cloudflared.exe') -and
            ($command -match '(?i)\btunnel\b') -and
            ($command -match '127\.0\.0\.1:6080') -and
            ($process.ExecutablePath -ieq $script:State.CloudflaredPath)) {
            return $process
        }
    }

    return $null
}

function Stop-VerifiedProcess {
    param([ValidateSet('websockify', 'cloudflared')][string]$Kind)

    $process = Get-VerifiedProcess -Kind $Kind
    if ($null -eq $process) { return }

    try {
        Stop-Process -Id ([int]$process.ProcessId) -Force -ErrorAction Stop
        Write-RecoveryLog "[PROCESS STOPPED] Verified $Kind process PID $($process.ProcessId)."
    }
    catch {
        Write-RecoveryLog "[PROCESS STOP WARNING] Could not stop verified $Kind PID $($process.ProcessId): $($_.Exception.Message)"
    }
}

function Ensure-VncService {
    try {
        if (Test-LocalPort -Port 5900) {
            if (-not $script:VncReadyLogged) {
                Write-RecoveryLog "[VNC RECOVERED] TightVNC listener is ready on 127.0.0.1:5900." -PublishSummary
                $script:VncReadyLogged = $true
            }
            return $true
        }

        $service = Get-Service -Name 'tvnserver' -ErrorAction Stop
        if ($service.Status -ne 'Running') {
            Write-RecoveryLog "[RECOVERY] Starting TightVNC service (current state: $($service.Status))."
            Start-Service -Name 'tvnserver' -ErrorAction Stop
        }

        for ($attempt = 1; $attempt -le 8; $attempt++) {
            if (Test-LocalPort -Port 5900) {
                Write-RecoveryLog "[VNC RECOVERED] TightVNC is accepting connections on 127.0.0.1:5900." -PublishSummary
                $script:VncReadyLogged = $true
                return $true
            }
            Start-Sleep -Seconds 2
        }

        Write-RecoveryLog "[RECOVERY] TightVNC service is running but port 5900 is unavailable; restarting service."
        Restart-Service -Name 'tvnserver' -Force -ErrorAction Stop

        for ($attempt = 1; $attempt -le 10; $attempt++) {
            if (Test-LocalPort -Port 5900) {
                Write-RecoveryLog "[VNC RECOVERED] TightVNC listener returned after service restart." -PublishSummary
                $script:VncReadyLogged = $true
                return $true
            }
            Start-Sleep -Seconds 2
        }

        Write-RecoveryLog "[VNC RECOVERY FAILED] Port 5900 is still unavailable."
        return $false
    }
    catch {
        Write-RecoveryLog "[VNC RECOVERY ERROR] $($_.Exception.Message)"
        return $false
    }
}

function Ensure-Bridge {
    if ((Test-LocalPort -Port 6080) -and (Test-BridgeHttp)) {
        if (-not $script:BridgeReadyLogged) {
            Write-RecoveryLog "[NOVNC RECOVERED] Existing websockify bridge is healthy; HTTP /vnc.html returned 200." -PublishSummary
            $script:BridgeReadyLogged = $true
        }
        return $true
    }

    Write-RecoveryLog "[RECOVERY START] noVNC/websockify is missing or unhealthy; restarting bridge." -PublishSummary
    Stop-VerifiedProcess -Kind websockify

    try {
        $stdout = Join-Path $script:State.RuntimeDirectory 'websockify-recovery.stdout.log'
        $stderr = Join-Path $script:State.RuntimeDirectory 'websockify-recovery.stderr.log'
        $bridge = Start-Process -FilePath $script:State.PythonPath -ArgumentList @(
            '-m', 'websockify', '--web', $script:State.NoVncPath,
            '127.0.0.1:6080', '127.0.0.1:5900'
        ) -PassThru -WindowStyle Hidden -RedirectStandardOutput $stdout -RedirectStandardError $stderr

        for ($attempt = 1; $attempt -le 20; $attempt++) {
            Start-Sleep -Seconds 1
            $live = Get-Process -Id $bridge.Id -ErrorAction SilentlyContinue
            if ($null -eq $live) { break }
            if ((Test-LocalPort -Port 6080) -and (Test-BridgeHttp)) {
                Write-RecoveryLog "[NOVNC RECOVERED] HTTP /vnc.html returned 200; websockify PID $($bridge.Id)." -PublishSummary
                $script:BridgeReadyLogged = $true
                return $true
            }
        }

        Write-RecoveryLog "[NOVNC RECOVERY FAILED] Bridge did not pass process, TCP and HTTP checks."
        if (Get-Process -Id $bridge.Id -ErrorAction SilentlyContinue) {
            Stop-Process -Id $bridge.Id -Force -ErrorAction SilentlyContinue
        }
        return $false
    }
    catch {
        Write-RecoveryLog "[NOVNC RECOVERY ERROR] $($_.Exception.Message)"
        return $false
    }
}

function Test-PublicTunnel {
    if ([string]::IsNullOrWhiteSpace([string]$script:State.PublicUrl)) { return $false }

    try {
        $uri = ([string]$script:State.PublicUrl).TrimEnd('/') + '/vnc.html'
        $response = Invoke-WebRequest -Uri $uri -UseBasicParsing -TimeoutSec 10
        return ($response.StatusCode -eq 200)
    }
    catch {
        return $false
    }
}

function Ensure-Tunnel {
    $process = Get-VerifiedProcess -Kind cloudflared
    if (($null -ne $process) -and (Test-PublicTunnel)) {
        if (-not $script:TunnelReadyLogged) {
            Write-RecoveryLog "[TUNNEL RECOVERED] Existing Cloudflare Quick Tunnel is externally reachable." -PublishSummary
            $script:TunnelReadyLogged = $true
        }
        return $true
    }

    Write-RecoveryLog "[RECOVERY START] Cloudflare tunnel is absent or externally unhealthy; creating a replacement Quick Tunnel." -PublishSummary
    Stop-VerifiedProcess -Kind cloudflared

    try {
        if (-not (Test-Path -LiteralPath $script:State.CloudflaredPath)) {
            throw "cloudflared executable is missing: $($script:State.CloudflaredPath)"
        }

        if (Test-Path -LiteralPath $script:State.CloudflaredLog) {
            Remove-Item -LiteralPath $script:State.CloudflaredLog -Force -ErrorAction SilentlyContinue
        }

        $stdout = Join-Path $script:State.RuntimeDirectory 'cloudflared-recovery.stdout.log'
        $stderr = Join-Path $script:State.RuntimeDirectory 'cloudflared-recovery.stderr.log'
        $tunnel = Start-Process -FilePath $script:State.CloudflaredPath -ArgumentList @(
            'tunnel', '--no-autoupdate', '--url', 'http://127.0.0.1:6080',
            '--loglevel', 'info', '--logfile', $script:State.CloudflaredLog
        ) -PassThru -WindowStyle Hidden -RedirectStandardOutput $stdout -RedirectStandardError $stderr

        $newPublicUrl = $null
        for ($attempt = 1; $attempt -le 90; $attempt++) {
            Start-Sleep -Seconds 2
            if (-not (Get-Process -Id $tunnel.Id -ErrorAction SilentlyContinue)) {
                throw "cloudflared exited while creating a replacement tunnel."
            }

            if (Test-Path -LiteralPath $script:State.CloudflaredLog) {
                $content = Get-Content -LiteralPath $script:State.CloudflaredLog -Raw -ErrorAction SilentlyContinue
                $match = [regex]::Match([string]$content, 'https://[a-z0-9-]+\.trycloudflare\.com')
                if ($match.Success) {
                    $newPublicUrl = $match.Value
                    break
                }
            }
        }

        if ([string]::IsNullOrWhiteSpace($newPublicUrl)) {
            throw "Timed out waiting for the replacement trycloudflare.com hostname."
        }

        $script:State.PublicUrl = $newPublicUrl
        $script:State.DesktopUrl = "$newPublicUrl/vnc.html?autoconnect=true&reconnect=true&reconnect_delay=1000&resize=scale&quality=5&compression=1"
        Save-RecoveryState

        Write-RecoveryLog "[TUNNEL RECOVERED] Cloudflare Quick Tunnel is online (PID $($tunnel.Id))." -PublishSummary
        $script:TunnelReadyLogged = $true
        Write-RecoveryLog "[NEW BROWSER URL] $($script:State.DesktopUrl)" -PublishSummary
        Write-RecoveryLog "[OLD URL INVALID] Use only the replacement URL printed above." -PublishSummary
        return $true
    }
    catch {
        Write-RecoveryLog "[TUNNEL RECOVERY ERROR] $($_.Exception.Message)"
        return $false
    }
}

try {
    if (-not (Test-Path -LiteralPath $StatePath)) {
        throw "Recovery state file does not exist: $StatePath"
    }

    $script:State = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
    $env:PYTHONPATH = [string]$script:State.PythonModules
    $script:LogPath = [string]$script:State.RecoveryLog
    $script:SummaryPath = [string]$script:State.SummaryPath

    if ([string]::IsNullOrWhiteSpace($script:LogPath)) {
        throw 'RecoveryLog is missing from the persisted state.'
    }

    $logDirectory = Split-Path -Parent $script:LogPath
    if (-not (Test-Path -LiteralPath $logDirectory)) {
        New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
    }

    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    $currentBootUtc = ([datetime]$os.LastBootUpTime).ToUniversalTime()
    $initialBootUtc = [datetime]::MinValue
    [void][datetime]::TryParse([string]$script:State.InitialBootUtc, [ref]$initialBootUtc)

    Write-RecoveryLog "[STARTUP RECOVERY] Windows startup recovery supervisor launched as $([Security.Principal.WindowsIdentity]::GetCurrent().Name)."
    if ($currentBootUtc -gt $initialBootUtc.AddSeconds(5)) {
        Write-RecoveryLog "[RESTART DETECTED] Windows boot timestamp changed. Previous boot: $($initialBootUtc.ToString('o')); current boot: $($currentBootUtc.ToString('o'))." -PublishSummary
        Write-RecoveryLog "[RECOVERY START] Restoring TightVNC, websockify/noVNC and Cloudflare Quick Tunnel after Windows restart." -PublishSummary
    }
    else {
        Write-RecoveryLog "[STARTUP CHECK] Startup task ran without a newer Windows boot timestamp."
    }

    $deadlineUtc = [datetime]::Parse([string]$script:State.DeadlineUtc).ToUniversalTime()
    $cycle = 0
    $tunnelFailures = 0

    while ([datetime]::UtcNow -lt $deadlineUtc) {
        $cycle++
        [void](Ensure-VncService)
        [void](Ensure-Bridge)

        if (($cycle % 3) -eq 1) {
            if (Ensure-Tunnel) {
                $tunnelFailures = 0
            }
            else {
                $tunnelFailures++
                Write-RecoveryLog "[WATCHDOG] Cloudflare recovery attempt failed ($tunnelFailures); retrying after backoff."
            }
        }

        Start-Sleep -Seconds 10
    }

    $script:SessionExpired = $true
    Write-RecoveryLog "[SESSION EXPIRED] Configured remote desktop session duration has elapsed." -PublishSummary
}
catch {
    Write-RecoveryLog "[FATAL RECOVERY ERROR] $($_.Exception.Message)" -PublishSummary
    throw
}
finally {
    try {
        if ($script:SessionExpired) {
            Stop-VerifiedProcess -Kind cloudflared
            Stop-VerifiedProcess -Kind websockify
            Stop-Service -Name 'tvnserver' -Force -ErrorAction SilentlyContinue
            Write-RecoveryLog "[CLEANUP] Recovery supervisor stopped temporary services."

            if ($script:State -and -not [string]::IsNullOrWhiteSpace([string]$script:State.TaskName)) {
                Unregister-ScheduledTask -TaskName ([string]$script:State.TaskName) -Confirm:$false -ErrorAction SilentlyContinue
            }
        }
        else {
            Write-RecoveryLog "[RECOVERY RETRY] Startup recovery task remains registered so Task Scheduler can retry after this failed attempt."
        }
    }
    catch {
        Write-RecoveryLog "[CLEANUP WARNING] $($_.Exception.Message)"
    }
}
