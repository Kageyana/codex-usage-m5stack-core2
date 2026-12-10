[CmdletBinding()]
param(
    [string]$Port = "",
    [ValidateRange(1200, 4000000)]
    [int]$Baud = 115200,
    [ValidateRange(5, 86400)]
    [double]$Interval = 30,
    [ValidateRange(1, 3600)]
    [double]$ReconnectInterval = 2,
    [string]$CodexBin = "codex",
    [ValidateRange(30, 86400)]
    [double]$ClaudeInterval = 60,
    [string]$ClaudeBin = "claude",
    [switch]$Demo,
    [switch]$SelfTest
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "pc_sensors.ps1")
. (Join-Path $PSScriptRoot "claude_usage.ps1")
$script:SerialPort = $null
$script:LastHeartbeatUtc = [DateTime]::MinValue

function Get-Field {
    param([AllowNull()][object]$Object, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function Get-ObjectEntries {
    param([AllowNull()][object]$Object)

    if ($null -eq $Object) { return }
    if ($Object -is [System.Collections.IDictionary]) {
        foreach ($key in $Object.Keys) {
            [pscustomobject]@{ Name = [string]$key; Value = $Object[$key] }
        }
        return
    }
    foreach ($property in $Object.PSObject.Properties) {
        [pscustomobject]@{ Name = $property.Name; Value = $property.Value }
    }
}

function ConvertTo-SafeInteger {
    param([AllowNull()][object]$Value, [long]$Default = 0)

    if ($null -eq $Value -or $Value -is [bool]) { return $Default }
    try {
        if ($Value -is [ValueType]) { $number = [Convert]::ToDecimal($Value, [Globalization.CultureInfo]::InvariantCulture) }
        else { $number = [decimal]::Parse([string]$Value, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture) }
        if ($number -gt [long]::MaxValue -or $number -lt [long]::MinValue) { return $Default }
        return [long][decimal]::Truncate($number)
    } catch {
        return $Default
    }
}

function ConvertTo-NullableInteger {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value -or $Value -is [bool]) { return $null }
    try {
        if ($Value -is [ValueType]) { $number = [Convert]::ToDecimal($Value, [Globalization.CultureInfo]::InvariantCulture) }
        else { $number = [decimal]::Parse([string]$Value, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture) }
        if ($number -gt [long]::MaxValue -or $number -lt [long]::MinValue) { return $null }
        return [long][decimal]::Truncate($number)
    } catch {
        return $null
    }
}

function Get-RateLimitSnapshots {
    param([Parameter(Mandatory)][object]$Result)

    $legacy = Get-Field $Result "rateLimits"
    if ($null -ne $legacy) { $legacy }
    $byId = Get-Field $Result "rateLimitsByLimitId"
    foreach ($entry in (Get-ObjectEntries $byId)) {
        if ($null -ne $entry.Value) { $entry.Value }
    }
}

function Find-UsageWindow {
    param([Parameter(Mandatory)][object]$Result, [Parameter(Mandatory)][long]$DurationMinutes)

    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($snapshot in (Get-RateLimitSnapshots $Result)) {
        foreach ($slot in @("primary", "secondary")) {
            $window = Get-Field $snapshot $slot
            if ($null -eq $window) { continue }
            $duration = ConvertTo-NullableInteger (Get-Field $window "windowDurationMins")
            $resetAt = ConvertTo-NullableInteger (Get-Field $window "resetsAt")
            $used = ConvertTo-SafeInteger (Get-Field $window "usedPercent") 0
            $signature = "{0}|{1}|{2}" -f $duration, $resetAt, $used
            if (-not $seen.Add($signature)) { continue }
            if ($duration -eq $DurationMinutes) {
                return [pscustomobject]@{ Available = $true; UsedPercent = $used; ResetAt = $resetAt }
            }
        }
    }
    return [pscustomobject]@{ Available = $false; UsedPercent = 0; ResetAt = $null }
}

function Get-PreferredSnapshot {
    param([Parameter(Mandatory)][object]$Result)

    $byId = Get-Field $Result "rateLimitsByLimitId"
    $codex = Get-Field $byId "codex"
    if ($null -ne $codex) { return $codex }
    foreach ($entry in (Get-ObjectEntries $byId)) {
        if ($null -ne $entry.Value) { return $entry.Value }
    }
    $legacy = Get-Field $Result "rateLimits"
    if ($null -ne $legacy) { return $legacy }
    return [pscustomobject]@{}
}

function Format-ResetTime {
    param([AllowNull()][object]$ResetAt)

    $timestamp = ConvertTo-NullableInteger $ResetAt
    if ($null -eq $timestamp -or $timestamp -eq 0) {
        return [pscustomobject]@{ ResetText = "--"; ResetInText = "--" }
    }
    try {
        $resetDate = [DateTimeOffset]::FromUnixTimeSeconds($timestamp).ToLocalTime()
    } catch {
        return [pscustomobject]@{ ResetText = "--"; ResetInText = "--" }
    }

    $remaining = [Math]::Max([long]0, $timestamp - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
    $days = [long][Math]::Floor($remaining / 86400)
    $hours = [long][Math]::Floor(($remaining % 86400) / 3600)
    $minutes = [long][Math]::Floor(($remaining % 3600) / 60)
    if ($days -gt 0) { $relative = "{0}d {1}h" -f $days, $hours }
    elseif ($hours -gt 0) { $relative = "{0}h {1}m" -f $hours, $minutes }
    else { $relative = "{0}m" -f $minutes }

    $now = Get-Date
    if ($resetDate.Date -eq $now.Date) { $absolute = $resetDate.ToString("HH:mm", [Globalization.CultureInfo]::InvariantCulture) }
    else { $absolute = $resetDate.ToString("MM/dd HH:mm", [Globalization.CultureInfo]::InvariantCulture) }
    return [pscustomobject]@{ ResetText = $absolute; ResetInText = $relative }
}

function Format-CreditBalance {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return "--" }
    try {
        if ($Value -is [ValueType]) { $number = [Convert]::ToDecimal($Value, [Globalization.CultureInfo]::InvariantCulture) }
        else {
            $text = ([string]$Value).Trim()
            if (-not $text) { return "--" }
            $number = [decimal]::Parse($text, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture)
        }
        $rounded = [decimal]::Round($number, 0, [MidpointRounding]::AwayFromZero)
        return $rounded.ToString("0", [Globalization.CultureInfo]::InvariantCulture)
    } catch {
        return "--"
    }
}

function New-UsagePayload {
    param([Parameter(Mandatory)][object]$Result)

    $fiveHour = Find-UsageWindow $Result 300
    $weekly = Find-UsageWindow $Result 10080
    $snapshot = Get-PreferredSnapshot $Result
    $credits = Get-Field $snapshot "credits"
    $fiveReset = Format-ResetTime $fiveHour.ResetAt
    $weekReset = Format-ResetTime $weekly.ResetAt
    $plan = Get-Field $snapshot "planType"
    if ($null -eq $plan -or -not [string]$plan) { $plan = "--" }

    return [ordered]@{
        type = "codex_usage"
        ok = $true
        updated = (Get-Date).ToString("HH:mm:ss", [Globalization.CultureInfo]::InvariantCulture)
        plan = [string]$plan
        fiveHour = [ordered]@{
            available = [bool]$fiveHour.Available
            remainingPercent = if ($fiveHour.Available) { [int][Math]::Max(0, [Math]::Min(100, 100 - $fiveHour.UsedPercent)) } else { 0 }
            usedPercent = if ($fiveHour.Available) { $fiveHour.UsedPercent } else { 0 }
            resetAt = $fiveHour.ResetAt
            resetText = $fiveReset.ResetText
            resetInText = $fiveReset.ResetInText
        }
        weekly = [ordered]@{
            available = [bool]$weekly.Available
            remainingPercent = if ($weekly.Available) { [int][Math]::Max(0, [Math]::Min(100, 100 - $weekly.UsedPercent)) } else { 0 }
            usedPercent = if ($weekly.Available) { $weekly.UsedPercent } else { 0 }
            resetAt = $weekly.ResetAt
            resetText = $weekReset.ResetText
            resetInText = $weekReset.ResetInText
        }
        credits = [ordered]@{
            available = [bool](Get-Field $credits "hasCredits")
            unlimited = [bool](Get-Field $credits "unlimited")
            balance = Format-CreditBalance (Get-Field $credits "balance")
        }
    }
}

function New-ErrorPayload {
    param([Parameter(Mandatory)][string]$Message)

    if ($Message.Length -gt 180) { $Message = $Message.Substring(0, 180) }
    return [ordered]@{
        type = "codex_usage"
        ok = $false
        updated = (Get-Date).ToString("HH:mm:ss", [Globalization.CultureInfo]::InvariantCulture)
        error = $Message
    }
}

function New-DemoResult {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    return @{
        rateLimits = @{
            limitId = "codex"
            primary = @{ usedPercent = 18; windowDurationMins = 300; resetsAt = $now + 4 * 3600 + 6 * 60 }
            secondary = @{ usedPercent = 37; windowDurationMins = 10080; resetsAt = $now + 2 * 86400 + 14 * 3600 }
            credits = @{ hasCredits = $true; unlimited = $false; balance = "1240" }
            planType = "plus"
        }
    }
}

function Resolve-CodexExecutable {
    param([Parameter(Mandatory)][string]$Name)

    if ([IO.Path]::GetFileName($Name) -ne $Name) {
        if (Test-Path -LiteralPath $Name -PathType Leaf) {
            return (Get-Item -LiteralPath $Name).FullName
        }
        throw "Codex executable not found at '$Name'. Check the path passed to -CodexBin."
    }

    $command = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { return $command.Source }

    if ($Name -in @("codex", "codex.exe")) {
        if ($env:LOCALAPPDATA) {
            $installRoot = Join-Path $env:LOCALAPPDATA "OpenAI\Codex\bin"
            $candidates = @(Get-Item -LiteralPath (Join-Path $installRoot "codex.exe") -ErrorAction SilentlyContinue)
            $candidates += Get-ChildItem -LiteralPath $installRoot -Directory -ErrorAction SilentlyContinue |
                ForEach-Object { Get-Item -LiteralPath (Join-Path $_.FullName "codex.exe") -ErrorAction SilentlyContinue }
            $latest = $candidates | Where-Object { -not $_.PSIsContainer } |
                Sort-Object -Property LastWriteTimeUtc -Descending | Select-Object -First 1
            if ($latest) { return $latest.FullName }
        }

        $packages = @()
        try {
            $packages = @(Get-AppxPackage -Name "OpenAI.Codex" -ErrorAction Stop | Sort-Object -Property Version -Descending)
        } catch {
            Write-Verbose "Could not query the Codex Appx package: $($_.Exception.Message)"
        }
        foreach ($package in $packages) {
            if (-not $package.InstallLocation) { continue }
            $path = Join-Path $package.InstallLocation "app\resources\codex.exe"
            if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
        }

        # The package cmdlet can be unavailable or denied in the calling PowerShell session.
        $repository = "HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\Repository\Packages"
        $registrations = Get-ItemProperty -Path "$repository\OpenAI.Codex_[0-9]*" -Name PackageRootFolder -ErrorAction SilentlyContinue |
            Sort-Object -Property { [version](($_.PSChildName -split "_")[1]) } -Descending
        foreach ($registration in $registrations) {
            if (-not $registration.PackageRootFolder) { continue }
            $path = Join-Path $registration.PackageRootFolder "app\resources\codex.exe"
            if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
        }
    }

    throw "Codex executable '$Name' was not found. Install Codex CLI or pass its full path with -CodexBin."
}

function Test-SerialPortPresent {
    param([Parameter(Mandatory)][string]$PortName)

    try {
        return @([IO.Ports.SerialPort]::GetPortNames()) -contains $PortName
    } catch {
        return $false
    }
}

function Set-SerialModemState {
    param(
        [Parameter(Mandatory)][object]$Connection,
        [Parameter(Mandatory)][bool]$Dtr,
        [Parameter(Mandatory)][bool]$Rts
    )

    $Connection.DtrEnable = $Dtr
    $Connection.RtsEnable = $Rts
    # Some Windows USB serial drivers only propagate RTS after the current
    # DTR state is written again.
    $Connection.DtrEnable = $Dtr
}

function Reset-Core2SerialTarget {
    param([Parameter(Mandatory)][object]$Connection)

    # Core2 exposes the ESP32 reset control through the USB-UART modem
    # control lines.  A USB unplug/replug can leave the ESP32 serial driver
    # wedged while the COM port itself remains available.  Pulse RTS after
    # opening the port so the application starts receiving again without a
    # physical reset-button press.
    try {
        Set-SerialModemState -Connection $Connection -Dtr $false -Rts $false
        Set-SerialModemState -Connection $Connection -Dtr $false -Rts $true
        Start-Sleep -Milliseconds 120
        Set-SerialModemState -Connection $Connection -Dtr $false -Rts $false
        Start-Sleep -Milliseconds 1200
    } catch {
        throw [IO.IOException]::new("M5Stack reset pulse failed: $($_.Exception.Message)", $_.Exception)
    }
}

function Write-SerialMessage {
    param([Parameter(Mandatory)][object]$Message)

    if ($null -eq $script:SerialPort -or -not $script:SerialPort.IsOpen) {
        throw [IO.IOException]::new("serial port is not open")
    }
    $portProperty = $script:SerialPort.PSObject.Properties["PortName"]
    if ($null -ne $portProperty -and $portProperty.Value -and -not (Test-SerialPortPresent -PortName ([string]$portProperty.Value))) {
        throw [IO.IOException]::new("serial port disappeared: $($portProperty.Value)")
    }
    $json = ConvertTo-Json -InputObject $Message -Compress -Depth 20
    try {
        $script:SerialPort.WriteLine($json)
    } catch {
        throw [IO.IOException]::new("serial write failed: $($_.Exception.Message)", $_.Exception)
    }
}

function Send-HeartbeatIfDue {
    $now = [DateTime]::UtcNow
    if (($now - $script:LastHeartbeatUtc).TotalSeconds -ge 1) {
        Write-SerialMessage ([ordered]@{ type = "codex_heartbeat" })
        $script:LastHeartbeatUtc = $now
    }
}

function Write-AppServerDiagnostics {
    param([Parameter(Mandatory)][object]$App)

    $line = $null
    while ($App.Stderr.TryDequeue([ref]$line)) {
        if ($line) { [Console]::Error.WriteLine("[codex] {0}" -f $line.TrimEnd()) }
        $line = $null
    }
}

function Close-CodexAppServer {
    param([AllowNull()][object]$App)

    if ($null -eq $App) { return }
    try { $App.Process.StandardInput.Close() } catch { }
    try {
        if (-not $App.Process.WaitForExit(2000)) { $App.Process.Kill(); $App.Process.WaitForExit() }
    } catch { }
    foreach ($source in @($App.StdoutEvent, $App.StderrEvent)) {
        if ($source) {
            $subscriber = Get-EventSubscriber -SourceIdentifier $source -ErrorAction SilentlyContinue
            Unregister-Event -SourceIdentifier $source -ErrorAction SilentlyContinue
            if ($subscriber -and $subscriber.Action) {
                Stop-Job -Job $subscriber.Action -ErrorAction SilentlyContinue
                Remove-Job -Job $subscriber.Action -Force -ErrorAction SilentlyContinue
            }
        }
    }
    $App.Process.Dispose()
}

function Start-CodexAppServer {
    param([Parameter(Mandatory)][string]$Executable)

    $resolved = Resolve-CodexExecutable $Executable
    $process = [Diagnostics.Process]::new()
    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    if ([IO.Path]::GetExtension($resolved) -in @(".cmd", ".bat")) {
        $comspec = if ($env:ComSpec) { $env:ComSpec } else { "cmd.exe" }
        $quoted = '"' + $resolved.Replace('"', '""') + '" app-server --listen stdio://'
        $startInfo.FileName = $comspec
        $startInfo.Arguments = '/d /s /c "' + $quoted + '"'
    } else {
        $startInfo.FileName = $resolved
        $startInfo.Arguments = "app-server --listen stdio://"
    }
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $startInfo.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    $process.StartInfo = $startInfo

    try {
        if (-not $process.Start()) { throw "Process.Start returned false" }
    } catch {
        $process.Dispose()
        throw [InvalidOperationException]::new("Codex app-server failed to start using '$resolved': $($_.Exception.Message)", $_.Exception)
    }

    $stdout = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
    $stderr = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
    $eventPrefix = "CodexUsageBridge-{0}" -f [guid]::NewGuid().ToString("N")
    $stdoutEvent = "$eventPrefix-stdout"
    $stderrEvent = "$eventPrefix-stderr"
    Register-ObjectEvent -InputObject $process -EventName OutputDataReceived -SourceIdentifier $stdoutEvent -MessageData $stdout -Action {
        $line = $Event.SourceEventArgs.Data
        if ($null -ne $line) { [void]$Event.MessageData.Enqueue([string]$line) }
    } | Out-Null
    Register-ObjectEvent -InputObject $process -EventName ErrorDataReceived -SourceIdentifier $stderrEvent -MessageData $stderr -Action {
        $line = $Event.SourceEventArgs.Data
        if ($null -ne $line) { [void]$Event.MessageData.Enqueue([string]$line) }
    } | Out-Null
    $process.BeginOutputReadLine()
    $process.BeginErrorReadLine()
    $app = [pscustomobject]@{
        Process = $process
        Stdout = $stdout
        Stderr = $stderr
        StdoutEvent = $stdoutEvent
        StderrEvent = $stderrEvent
    }

    try {
        $null = Invoke-CodexRequest -App $app -Method "initialize" -Params @{
            clientInfo = @{ name = "codex_usage_m5stack_core2"; title = "Codex Usage M5Stack Core2"; version = "0.1.0" }
            capabilities = @{ experimentalApi = $true }
        } -TimeoutSeconds 15
        Send-CodexNotification -App $app -Method "initialized"
        return $app
    } catch {
        Close-CodexAppServer $app
        if ($_.Exception -is [IO.IOException]) { throw }
        throw [InvalidOperationException]::new($_.Exception.Message, $_.Exception)
    }
}

function Send-CodexNotification {
    param([Parameter(Mandatory)][object]$App, [Parameter(Mandatory)][string]$Method)

    try {
        $json = ConvertTo-Json -InputObject @{ method = $Method } -Compress -Depth 20
        $App.Process.StandardInput.WriteLine($json)
        $App.Process.StandardInput.Flush()
    } catch {
        throw [InvalidOperationException]::new("Codex app-server write failed: $($_.Exception.Message)", $_.Exception)
    }
}

function Invoke-CodexRequest {
    param(
        [Parameter(Mandatory)][object]$App,
        [Parameter(Mandatory)][string]$Method,
        [AllowNull()][object]$Params,
        [ValidateRange(1, 300)][int]$TimeoutSeconds = 15
    )

    $requestId = [guid]::NewGuid().ToString()
    $request = [ordered]@{ id = $requestId; method = $Method }
    if ($null -ne $Params) { $request.params = $Params }
    try {
        $json = ConvertTo-Json -InputObject $request -Compress -Depth 20
        $App.Process.StandardInput.WriteLine($json)
        $App.Process.StandardInput.Flush()
    } catch {
        throw [InvalidOperationException]::new("Codex app-server write failed: $($_.Exception.Message)", $_.Exception)
    }

    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        Write-AppServerDiagnostics $App
        if ($App.Process.HasExited) {
            throw [InvalidOperationException]::new("Codex app-server exited with code $($App.Process.ExitCode)")
        }
        $line = $null
        while ($App.Stdout.TryDequeue([ref]$line)) {
            try { $response = ConvertFrom-Json -InputObject $line -ErrorAction Stop } catch { $line = $null; continue }
            $responseId = Get-Field $response "id"
            if ([string]$responseId -ne $requestId) { $line = $null; continue }
            $remoteError = Get-Field $response "error"
            if ($null -ne $remoteError) {
                throw [InvalidOperationException]::new("${Method}: $($remoteError | ConvertTo-Json -Compress -Depth 10)")
            }
            $result = Get-Field $response "result"
            if ($null -eq $result -or $result -is [string] -or $result -is [ValueType]) {
                throw [InvalidOperationException]::new("${Method}: invalid result")
            }
            return $result
        }
        Send-HeartbeatIfDue
        Start-Sleep -Milliseconds 100
        $line = $null
    }
    throw [InvalidOperationException]::new("Timeout waiting for $Method")
}

function Get-RegistrySerialPortCandidates {
    param([Parameter(Mandatory)][string[]]$Ports)

    # Some Windows installations cannot query Win32_SerialPort without
    # elevated WMI access, or expose the adapter with a generic description.
    # CH9102 is commonly registered as VID_1A86&PID_55D4, so use the USB
    # registry as a read-only fallback for the known USB-serial vendors.
    $knownVendors = @("VID_1A86", "VID_10C4", "VID_0403")
    $result = [System.Collections.Generic.List[string]]::new()
    try {
        $usbRoot = "Registry::HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Enum\USB"
        foreach ($deviceKey in (Get-ChildItem -LiteralPath $usbRoot -ErrorAction Stop)) {
            $vendor = (($deviceKey.PSChildName -split "&")[0]).ToUpperInvariant()
            if ($knownVendors -notcontains $vendor) { continue }
            foreach ($parametersKey in (Get-ChildItem -LiteralPath $deviceKey.PSPath -Recurse -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -eq "Device Parameters" })) {
                $portName = [string](Get-ItemProperty -LiteralPath $parametersKey.PSPath -Name PortName -ErrorAction SilentlyContinue).PortName
                if ($portName -and ($Ports -contains $portName) -and -not $result.Contains($portName)) {
                    $result.Add($portName)
                }
            }
        }
    } catch {
        Write-Verbose "Could not read USB serial registry entries: $($_.Exception.Message)"
    }
    return @($result)
}

function Get-Core2Port {
    param([AllowEmptyString()][string]$ExplicitPort)

    $ports = @([IO.Ports.SerialPort]::GetPortNames())
    if ($ExplicitPort) {
        if ($ports -contains $ExplicitPort) { return $ExplicitPort }
        return $null
    }
    if ($ports.Count -eq 0) { return $null }

    $candidateNames = @()
    try {
        foreach ($device in (Get-CimInstance -ClassName Win32_SerialPort -ErrorAction Stop)) {
            $description = "{0} {1} {2}" -f $device.Name, $device.Manufacturer, $device.PNPDeviceID
            if ($description -match "(?i)cp210|silicon labs|ch910|m5stack") {
                $candidateNames += [string]$device.DeviceID
            }
        }
    } catch {
        Write-Verbose "Could not read serial device descriptions: $($_.Exception.Message)"
    }
    $registryCandidates = @(Get-RegistrySerialPortCandidates -Ports $ports)
    $candidates = @($candidateNames + $registryCandidates | Where-Object { $ports -contains $_ } | Select-Object -Unique)
    if ($candidates.Count -eq 1) { return $candidates[0] }
    if ($candidates.Count -gt 1) {
        [Console]::Error.WriteLine("[SERIAL] multiple M5Stack candidate ports: {0}; specify -Port", ($candidates -join ", "))
        return $null
    }
    if ($ports.Count -eq 1) { return $ports[0] }
    [Console]::Error.WriteLine("[SERIAL] no M5Stack candidate port among {0}; specify -Port", ($ports -join ", "))
    return $null
}

function Wait-WithHeartbeat {
    param([Parameter(Mandatory)][double]$Seconds, [AllowNull()][object]$App)

    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($timer.Elapsed.TotalSeconds -lt $Seconds) {
        Send-HeartbeatIfDue
        if ($null -ne $App) { Write-AppServerDiagnostics $App }
        Start-Sleep -Milliseconds 200
    }
}

function Invoke-SerialSession {
    param([Parameter(Mandatory)][object]$Connection)

    $script:SerialPort = $Connection
    $script:LastHeartbeatUtc = [DateTime]::MinValue
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $app = $null
    $nextAppRetryAt = 0.0
    $nextRefreshAt = 0.0
    $nextSensorRefreshAt = 0.0
    $nextClaudeRefreshAt = 0.0
    $retryDelay = [Math]::Max(1.0, $ReconnectInterval)
    $refreshDelay = [Math]::Max(5.0, $Interval)

    try {
        Send-HeartbeatIfDue
        Write-Host "[SERIAL] connected $($Connection.PortName)"
        Wait-WithHeartbeat -Seconds 1.5 -App $null
        while ($true) {
            Send-HeartbeatIfDue
            if ($clock.Elapsed.TotalSeconds -ge $nextSensorRefreshAt) {
                if ($Demo) {
                    Write-SerialMessage @{
                        type = "pc_sensors"
                        cpu = @{ temperatureC = 52; powerW = 47.6 }
                        gpu0 = @{ temperatureC = 46; powerW = 39.2 }
                        gpu1 = @{ temperatureC = 41; powerW = 12.8 }
                        psuOutputW = 158.9
                    }
                } else {
                    Write-SerialMessage (Get-PcSensorPayload)
                }
                $nextSensorRefreshAt = $clock.Elapsed.TotalSeconds + 5
            }
            if ($clock.Elapsed.TotalSeconds -ge $nextClaudeRefreshAt) {
                Write-SerialMessage (Get-ClaudeUsageMessage -Demo:$Demo -Executable $ClaudeBin)
                $nextClaudeRefreshAt = $clock.Elapsed.TotalSeconds + $ClaudeInterval
            }
            if (-not $Demo -and $null -eq $app) {
                if ($clock.Elapsed.TotalSeconds -lt $nextAppRetryAt) {
                    Wait-WithHeartbeat -Seconds ([Math]::Min(0.25, $nextAppRetryAt - $clock.Elapsed.TotalSeconds)) -App $null
                    continue
                }
                Write-Host "[CODEX] app-server connecting"
                try {
                    $app = Start-CodexAppServer -Executable $CodexBin
                    Write-Host "[CODEX] app-server started"
                    $nextAppRetryAt = 0.0
                } catch [IO.IOException] {
                    throw
                } catch {
                    [Console]::Error.WriteLine("[CODEX] app-server reconnecting: {0}" -f $_.Exception.Message)
                    $nextAppRetryAt = $clock.Elapsed.TotalSeconds + $retryDelay
                    continue
                }
            }

            if ($clock.Elapsed.TotalSeconds -lt $nextRefreshAt) {
                Wait-WithHeartbeat -Seconds ([Math]::Min(0.25, $nextRefreshAt - $clock.Elapsed.TotalSeconds)) -App $app
                continue
            }

            if ($Demo) {
                $result = New-DemoResult
            } else {
                try {
                    $result = Invoke-CodexRequest -App $app -Method "account/rateLimits/read" -Params $null -TimeoutSeconds 20
                } catch [IO.IOException] {
                    throw
                } catch {
                    [Console]::Error.WriteLine("[CODEX] app-server error: {0}" -f $_.Exception.Message)
                    Close-CodexAppServer $app
                    $app = $null
                    $nextAppRetryAt = $clock.Elapsed.TotalSeconds + $retryDelay
                    Write-SerialMessage (New-ErrorPayload "Codex app-server unavailable: $($_.Exception.Message)")
                    continue
                }
            }

            try {
                $payload = New-UsagePayload $result
            } catch {
                [Console]::Error.WriteLine("[CODEX] rate-limit data conversion failed: {0}" -f $_.Exception.Message)
                $payload = New-ErrorPayload "Invalid rate-limit data: $($_.Exception.Message)"
            }
            Write-SerialMessage $payload
            if ($payload.ok) { Write-Host "[CODEX] rate limits updated" }
            $nextRefreshAt = $clock.Elapsed.TotalSeconds + $refreshDelay
        }
    } finally {
        Close-CodexAppServer $app
        $script:SerialPort = $null
        try { $Connection.Close() } catch { }
    }
}

function Invoke-BridgeSelfTest {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $result = @{
        rateLimits = @{
            primary = @{ usedPercent = 35; windowDurationMins = 10080; resetsAt = $now + 500 }
            secondary = @{ usedPercent = 10; windowDurationMins = 300; resetsAt = $now + 100 }
            credits = @{ hasCredits = $true; unlimited = $false; balance = "12.5" }
            planType = "plus"
        }
    }
    $payload = New-UsagePayload $result
    if ($payload.fiveHour.remainingPercent -ne 90) { throw "Self-test failed: 5-hour classification" }
    if ($payload.weekly.remainingPercent -ne 65) { throw "Self-test failed: weekly classification" }
    if ($payload.credits.balance -ne "13") { throw "Self-test failed: credit rounding" }

    $numericCredits = New-UsagePayload @{ rateLimits = @{ primary = @{ usedPercent = [double]20.5; windowDurationMins = 300 }; credits = @{ balance = [double]2.5 } } }
    if ($numericCredits.fiveHour.remainingPercent -ne 80) { throw "Self-test failed: numeric percentage conversion" }
    if ($numericCredits.credits.balance -ne "3") { throw "Self-test failed: numeric credit rounding" }

    $missing = New-UsagePayload @{ rateLimits = @{ primary = @{ usedPercent = 31; windowDurationMins = 10080 } } }
    if ($missing.fiveHour.available) { throw "Self-test failed: missing window handling" }
    if ($missing.weekly.remainingPercent -ne 69) { throw "Self-test failed: remaining percentage" }

    $badValues = New-UsagePayload @{ rateLimits = @{ primary = @{ usedPercent = @(); windowDurationMins = @(); resetsAt = "invalid" }; credits = @{ balance = @{ unexpected = "object" } } } }
    if ($badValues.fiveHour.available) { throw "Self-test failed: invalid duration handling" }
    if ($badValues.credits.balance -ne "--") { throw "Self-test failed: invalid credit handling" }

    $claude = New-ClaudeUsagePayload (ConvertFrom-Json @'
{"five_hour":{"utilization":6.4,"resets_at":"2099-11-04T04:59:59.943648+00:00"},
 "seven_day":{"utilization":35.5,"resets_at":"2099-11-06T03:59:59+00:00"},
 "seven_day_opus":{"utilization":3.0,"resets_at":null},
 "seven_day_sonnet":null,
 "extra_usage":{"is_enabled":false}}
'@) "max"
    if ($claude.type -ne "claude_usage" -or -not $claude.ok -or $claude.plan -ne "max") { throw "Self-test failed: Claude payload shape" }
    if ($claude.fiveHour.remainingPercent -ne 94 -or $claude.weekly.remainingPercent -ne 64) { throw "Self-test failed: Claude utilization" }
    if ($claude.fiveHour.resetAt -ne 4097451599 -or $claude.fiveHour.resetText -eq "--") { throw "Self-test failed: Claude reset time" }
    if ($claude.modelLabel -ne "OPUS WEEK" -or $claude.modelWeekly.remainingPercent -ne 97) { throw "Self-test failed: Claude model weekly fallback" }
    $claudeMissing = New-ClaudeUsagePayload @{ five_hour = $null; seven_day = @{ utilization = "bad" } }
    if ($claudeMissing.fiveHour.available -or $claudeMissing.weekly.available -or $claudeMissing.modelWeekly.available) { throw "Self-test failed: Claude missing windows" }
    $claudeDemo = Get-ClaudeUsageMessage -Demo
    if (-not $claudeDemo.fiveHour.available -or $claudeDemo.modelLabel -ne "SONNET WEEK") { throw "Self-test failed: Claude demo payload" }

    $testRoot = Join-Path ([IO.Path]::GetTempPath()) ("codex-usage-bridge-test-" + [guid]::NewGuid().ToString("N"))
    $fakeServerPath = Join-Path $testRoot "fake-app-server.ps1"
    $fakeCommandPath = Join-Path $testRoot "fake-codex.cmd"
    $null = New-Item -Path $testRoot -ItemType Directory
    try {
        $tokenEnv = $env:CLAUDE_CODE_OAUTH_TOKEN
        try {
            $env:CLAUDE_CODE_OAUTH_TOKEN = $null
            $credentialsPath = Join-Path $testRoot ".credentials.json"
            $future = [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeMilliseconds()
            Set-Content -LiteralPath $credentialsPath -Encoding UTF8 -Value ('{"claudeAiOauth":{"accessToken":"test-token","expiresAt":' + $future + ',"subscriptionType":"pro"}}')
            $auth = Read-ClaudeOAuth -CredentialsPath $credentialsPath
            if ($auth.Token -ne "test-token" -or $auth.Plan -ne "pro") { throw "Self-test failed: Claude credentials" }
            Set-Content -LiteralPath $credentialsPath -Encoding UTF8 -Value '{"claudeAiOauth":{"accessToken":"old","expiresAt":1000}}'
            $expired = $false
            try { $null = Read-ClaudeOAuth -CredentialsPath $credentialsPath } catch [InvalidOperationException] { $expired = $true }
            if (-not $expired) { throw "Self-test failed: expired Claude token" }

            $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            if (Test-ClaudeSignInRefreshDue ([pscustomobject]@{ ExpiresAt = $nowMs + 3600000; FromEnvironment = $false })) { throw "Self-test failed: fresh Claude sign-in refreshed" }
            if (-not (Test-ClaudeSignInRefreshDue ([pscustomobject]@{ ExpiresAt = $nowMs + 60000; FromEnvironment = $false }))) { throw "Self-test failed: expiring Claude sign-in not refreshed" }
            if (Test-ClaudeSignInRefreshDue ([pscustomobject]@{ ExpiresAt = 1000; FromEnvironment = $true })) { throw "Self-test failed: environment Claude token refreshed" }

            # Fake Claude Code commands: one renews the sign-in the way Claude Code does, one fails.
            $fakeClaudeScript = Join-Path $testRoot "fake-claude.ps1"
            @'
if ($args -notcontains "/usage") { exit 2 }
$expiresAt = [DateTimeOffset]::UtcNow.AddHours(8).ToUnixTimeMilliseconds()
$path = Join-Path $env:CLAUDE_CONFIG_DIR ".credentials.json"
Set-Content -LiteralPath $path -Encoding UTF8 -Value ('{"claudeAiOauth":{"accessToken":"renewed","expiresAt":' + $expiresAt + ',"subscriptionType":"pro"}}')
'@ | Set-Content -LiteralPath $fakeClaudeScript -Encoding UTF8
            $fakeClaudePath = Join-Path $testRoot "fake-claude.cmd"
            Set-Content -LiteralPath $fakeClaudePath -Encoding ASCII -Value "@echo off`r`n`"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`" -NoProfile -ExecutionPolicy Bypass -File `"$fakeClaudeScript`" %*`r`n"
            $failingClaudePath = Join-Path $testRoot "failing-claude.cmd"
            Set-Content -LiteralPath $failingClaudePath -Encoding ASCII -Value "@echo off`r`necho refresh token expired 1>&2`r`nexit /b 3`r`n"

            $configDir = $env:CLAUDE_CONFIG_DIR
            $refreshSerial = [pscustomobject]@{ IsOpen = $true; Messages = [System.Collections.Generic.List[string]]::new() }
            $refreshSerial | Add-Member -MemberType ScriptMethod -Name WriteLine -Value { param($line) $this.Messages.Add([string]$line) }
            try {
                $env:CLAUDE_CONFIG_DIR = $testRoot
                $script:SerialPort = $refreshSerial
                $script:LastHeartbeatUtc = [DateTime]::MinValue
                $script:ClaudeNextRefreshAttemptUtc = [DateTime]::MinValue
                $renewed = Update-ClaudeSignIn -Auth (Read-ClaudeOAuth -AllowExpired) -Executable $fakeClaudePath
                if ($renewed.Token -ne "renewed" -or (Test-ClaudeSignInRefreshDue $renewed)) { throw "Self-test failed: Claude sign-in refresh" }

                Set-Content -LiteralPath $credentialsPath -Encoding UTF8 -Value '{"claudeAiOauth":{"accessToken":"old","expiresAt":1000}}'
                $failed = Update-ClaudeSignIn -Auth (Read-ClaudeOAuth -AllowExpired) -Executable $failingClaudePath
                if ($failed.Token -ne "old" -or $script:ClaudeLastRefreshError -notmatch "exit 3") { throw "Self-test failed: failed Claude sign-in refresh" }
                $throttled = Update-ClaudeSignIn -Auth $failed -Executable $fakeClaudePath
                if ($throttled.Token -ne "old") { throw "Self-test failed: Claude sign-in refresh retry delay" }
                $expiredMessage = Get-ClaudeUsageMessage -Executable $fakeClaudePath
                if ($expiredMessage.ok -or $expiredMessage.error -notmatch "exit 3") { throw "Self-test failed: Claude refresh error payload" }
            } finally {
                $env:CLAUDE_CONFIG_DIR = $configDir
                $script:SerialPort = $null
                $script:ClaudeNextRefreshAttemptUtc = [DateTime]::MinValue
                $script:ClaudeLastRefreshError = $null
            }
        } finally {
            $env:CLAUDE_CODE_OAUTH_TOKEN = $tokenEnv
        }

        $gadgetSample = & {
            function Read-HwinfoGadgetSensors {
                $sensors = ConvertFrom-Json @'
[
  {"Group":"CPU [#0]: Ryzen","Label":"CPU (Tctl/Tdie)","Formatted":"61.1 \u2103","Raw":"61.1"},
  {"Group":"CPU [#0]: Ryzen","Label":"CPU \u30d1\u30c3\u30b1\u30fc\u30b8\u96fb\u529b","Formatted":"60.294 W","Raw":"60.294"},
  {"Group":"CPU [#0]: Ryzen","Label":"CPU PPT","Formatted":"63.0 W","Raw":"63.0"},
  {"Group":"dGPU [#1]: NVIDIA GeForce RTX 3090","Label":"GPU \u30e1\u30e2\u30ea \u30b8\u30e3\u30f3\u30af\u30b7\u30e7\u30f3\u6e29\u5ea6","Formatted":"76.0 \u2103","Raw":"76.0"},
  {"Group":"dGPU [#0]: NVIDIA GeForce RTX 4070: MSI","Label":"GPU Temperature","Formatted":"41.0 \u2103","Raw":"41.0"},
  {"Group":"Corsair HX1000i","Label":"PSU \u96fb\u529b In","Formatted":"456.0 W","Raw":"456.0"},
  {"Group":"Corsair HX1000i","Label":"PSU \u96fb\u529b Out","Formatted":"422.0 W","Raw":"422.0"}
]
'@
                $sensors
            }
            function Read-NvidiaSensorRows {
                [pscustomobject]@{ Index = 0; Model = 'NVIDIA GeForce RTX 3090'; TemperatureC = 53; PowerW = 41 }
                [pscustomobject]@{ Index = 1; Model = 'NVIDIA GeForce RTX 4070'; TemperatureC = 40; PowerW = 8 }
            }
            Get-PcSensorPayload
        }
        if ($gadgetSample.cpu.temperatureC -ne 61.1 -or $gadgetSample.cpu.powerW -ne 60.3 -or
            $gadgetSample.psuOutputW -ne 422 -or
            $gadgetSample.gpu0.temperatureC -ne 76 -or $gadgetSample.gpu0.temperatureKind -ne "memory" -or
            $gadgetSample.gpu0.powerW -ne 41 -or
            $gadgetSample.gpu1.temperatureC -ne 41 -or $gadgetSample.gpu1.temperatureKind -ne "core") {
            throw "Self-test failed: HWiNFO Gadget CPU, GPU and PSU readings"
        }

        $fakePackageRoot = Join-Path $testRoot "Codex Desktop"
        $fakePackageExe = Join-Path $fakePackageRoot "app\resources\codex.exe"
        $null = New-Item -Path $fakePackageExe -ItemType File -Force
        $localAppData = $env:LOCALAPPDATA
        try {
            $env:LOCALAPPDATA = $testRoot
            $resolvedPackageExe = & {
                function Get-Command { }
                function Get-AppxPackage {
                    [pscustomobject]@{ InstallLocation = $fakePackageRoot; Version = [version]"1.0.0.0" }
                }
                Resolve-CodexExecutable "codex"
            }
            if ($resolvedPackageExe -ne $fakePackageExe) { throw "Self-test failed: Codex Desktop resolution without PATH" }
        } finally {
            $env:LOCALAPPDATA = $localAppData
        }

        @'
while ($null -ne ($line = [Console]::In.ReadLine())) {
    try { $request = ConvertFrom-Json -InputObject $line -ErrorAction Stop } catch { continue }
    if ($null -eq $request.id) { continue }
    if ($request.method -eq "account/rateLimits/read") {
        $answer = @{ rateLimits = @{ primary = @{ usedPercent = 20; windowDurationMins = 300; resetsAt = $null } } }
    } else {
        $answer = @{ ready = $true }
    }
    [Console]::Out.WriteLine((ConvertTo-Json -InputObject @{ id = $request.id; result = $answer } -Compress -Depth 20))
    [Console]::Out.Flush()
}
'@ | Set-Content -LiteralPath $fakeServerPath -Encoding UTF8
        $fakeCommand = "@echo off`r`n`"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`" -NoProfile -ExecutionPolicy Bypass -File `"$fakeServerPath`"`r`n"
        Set-Content -LiteralPath $fakeCommandPath -Value $fakeCommand -Encoding ASCII

        $messageList = [System.Collections.Generic.List[string]]::new()
        $fakeSerial = [pscustomobject]@{ IsOpen = $true; Messages = $messageList }
        $fakeSerial | Add-Member -MemberType ScriptMethod -Name WriteLine -Value { param($line) $this.Messages.Add([string]$line) }
        $script:SerialPort = $fakeSerial
        $script:LastHeartbeatUtc = [DateTime]::MinValue
        $fakeApp = Start-CodexAppServer -Executable $fakeCommandPath
        try {
            $fakeResult = Invoke-CodexRequest -App $fakeApp -Method "account/rateLimits/read" -Params $null -TimeoutSeconds 10
            $fakePayload = New-UsagePayload $fakeResult
            if ($fakePayload.fiveHour.remainingPercent -ne 80) { throw "Self-test failed: app-server JSON-RPC response" }
            if ($messageList.Count -eq 0) { throw "Self-test failed: heartbeat during app-server startup" }
        } finally {
            Close-CodexAppServer $fakeApp
            $script:SerialPort = $null
        }
    } finally {
        if (Test-Path -LiteralPath $testRoot) { Remove-Item -LiteralPath $testRoot -Recurse -Force }
    }
    Write-Host "PowerShell bridge self-test passed."
}

if ($SelfTest) {
    Invoke-BridgeSelfTest
    return
}

if (-not $IsWindows -and $PSVersionTable.PSEdition -eq "Core") {
    throw "This bridge requires Windows because it uses a local COM serial port."
}

while ($true) {
    $portName = Get-Core2Port -ExplicitPort $Port
    if (-not $portName) {
        if ($Port) { [Console]::Error.WriteLine("[SERIAL] $Port is unavailable") }
        Start-Sleep -Seconds ([Math]::Max(1.0, $ReconnectInterval))
        continue
    }

    $connection = $null
    try {
        Write-Host "[SERIAL] connecting $portName @ $Baud"
        $connection = [IO.Ports.SerialPort]::new($portName, $Baud)
        $connection.Encoding = [Text.UTF8Encoding]::new($false)
        $connection.NewLine = "`n"
        $connection.WriteTimeout = 2000
        # Do not hold the Core2's USB-UART reset control line while the
        # application is running.  The board can remain powered from its
        # battery when USB is unplugged, so an asserted modem-control line
        # can leave the ESP32 unable to receive after reconnect.
        $connection.DtrEnable = $false
        $connection.RtsEnable = $false
        $connection.Open()
        Write-Host "[SERIAL] resetting Core2 target"
        Reset-Core2SerialTarget -Connection $connection
        Invoke-SerialSession -Connection $connection
    } catch {
        [Console]::Error.WriteLine("[SERIAL] disconnected: {0}" -f $_.Exception.Message)
        if ($null -ne $connection) {
            try { $connection.Close() } catch { }
            $connection.Dispose()
        }
    }
    Start-Sleep -Seconds ([Math]::Max(1.0, $ReconnectInterval))
}
