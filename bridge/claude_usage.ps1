# Claude Code usage limits, read with the OAuth sign-in that Claude Code keeps
# on this PC.  The endpoint is the one Claude Code's /usage screen uses; it is
# not a documented public API and may change.

$script:ClaudeUsageUri = "https://api.anthropic.com/api/oauth/usage"
$script:ClaudeHttpClient = $null

function Get-ClaudeCredentialsPath {
    $configDir = $env:CLAUDE_CONFIG_DIR
    if (-not $configDir) {
        $homeDir = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
        $configDir = Join-Path $homeDir ".claude"
    }
    return Join-Path $configDir ".credentials.json"
}

function Read-ClaudeOAuth {
    param([string]$CredentialsPath = (Get-ClaudeCredentialsPath))

    if ($env:CLAUDE_CODE_OAUTH_TOKEN) {
        return [pscustomobject]@{ Token = $env:CLAUDE_CODE_OAUTH_TOKEN; Plan = "--" }
    }
    if (-not (Test-Path -LiteralPath $CredentialsPath -PathType Leaf)) {
        throw [InvalidOperationException]::new("Claude Code not signed in (run claude and /login)")
    }
    try {
        $text = [IO.File]::ReadAllText($CredentialsPath, [Text.Encoding]::UTF8)
        $credentials = ConvertFrom-Json -InputObject $text -ErrorAction Stop
    } catch {
        # Keep file errors apart from serial IOExceptions, which end the session.
        throw [InvalidOperationException]::new("Claude credentials unreadable: $($_.Exception.Message)")
    }
    $oauth = Get-Field $credentials "claudeAiOauth"
    $token = [string](Get-Field $oauth "accessToken")
    if (-not $token) {
        throw [InvalidOperationException]::new("Claude Code not signed in (run claude and /login)")
    }
    $expiresAt = ConvertTo-NullableInteger (Get-Field $oauth "expiresAt")
    if ($null -ne $expiresAt -and $expiresAt -gt 0 -and
        $expiresAt -lt [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) {
        throw [InvalidOperationException]::new("Claude sign-in expired (start claude to refresh)")
    }
    $plan = [string](Get-Field $oauth "subscriptionType")
    if (-not $plan) { $plan = "--" }
    return [pscustomobject]@{ Token = $token; Plan = $plan }
}

function ConvertTo-UnixSeconds {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $null }
    try {
        if ($Value -is [DateTimeOffset]) { return $Value.ToUnixTimeSeconds() }
        # PowerShell 7's ConvertFrom-Json turns ISO 8601 strings into DateTime.
        if ($Value -is [DateTime]) { return ([DateTimeOffset]$Value).ToUnixTimeSeconds() }
        $text = ([string]$Value).Trim()
        if (-not $text) { return $null }
        return [DateTimeOffset]::Parse($text, [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AssumeUniversal).ToUnixTimeSeconds()
    } catch {
        return $null
    }
}

function ConvertTo-ClaudeWindow {
    param([AllowNull()][object]$Window)

    $utilization = $null
    if ($null -ne $Window) {
        $raw = Get-Field $Window "utilization"
        [double]$number = 0
        if ($null -ne $raw -and -not ($raw -is [bool]) -and
            [double]::TryParse([string]$raw, [Globalization.NumberStyles]::Float,
                [Globalization.CultureInfo]::InvariantCulture, [ref]$number) -and
            -not [double]::IsNaN($number) -and -not [double]::IsInfinity($number)) {
            $utilization = $number
        }
    }
    if ($null -eq $utilization) {
        return [ordered]@{ available = $false; remainingPercent = 0; usedPercent = 0; resetAt = $null; resetText = "--"; resetInText = "--" }
    }

    $used = [int][Math]::Max(0, [Math]::Min(100, [Math]::Round($utilization, [MidpointRounding]::AwayFromZero)))
    $resetAt = ConvertTo-UnixSeconds (Get-Field $Window "resets_at")
    $reset = Format-ResetTime $resetAt
    return [ordered]@{
        available = $true
        remainingPercent = 100 - $used
        usedPercent = $used
        resetAt = $resetAt
        resetText = $reset.ResetText
        resetInText = $reset.ResetInText
    }
}

function New-ClaudeUsagePayload {
    param([Parameter(Mandatory)][object]$Usage, [AllowNull()][string]$Plan = "--")

    # Pro plans report only Sonnet; show whichever model-specific weekly limit is present.
    $modelLabel = "SONNET WEEK"
    $modelWindow = ConvertTo-ClaudeWindow (Get-Field $Usage "seven_day_sonnet")
    if (-not $modelWindow.available) {
        $opusWindow = ConvertTo-ClaudeWindow (Get-Field $Usage "seven_day_opus")
        if ($opusWindow.available) { $modelLabel = "OPUS WEEK"; $modelWindow = $opusWindow }
    }
    if (-not $Plan) { $Plan = "--" }

    return [ordered]@{
        type = "claude_usage"
        ok = $true
        updated = (Get-Date).ToString("HH:mm:ss", [Globalization.CultureInfo]::InvariantCulture)
        plan = $Plan
        fiveHour = ConvertTo-ClaudeWindow (Get-Field $Usage "five_hour")
        weekly = ConvertTo-ClaudeWindow (Get-Field $Usage "seven_day")
        modelLabel = $modelLabel
        modelWeekly = $modelWindow
    }
}

function New-ClaudeErrorPayload {
    param([Parameter(Mandatory)][string]$Message)

    if ($Message.Length -gt 180) { $Message = $Message.Substring(0, 180) }
    return [ordered]@{
        type = "claude_usage"
        ok = $false
        updated = (Get-Date).ToString("HH:mm:ss", [Globalization.CultureInfo]::InvariantCulture)
        error = $Message
    }
}

function New-ClaudeDemoUsage {
    $now = [DateTimeOffset]::UtcNow
    return @{
        five_hour = @{ utilization = 27.0; resets_at = $now.AddHours(2).AddMinutes(41).ToString("o") }
        seven_day = @{ utilization = 44.0; resets_at = $now.AddDays(3).AddHours(5).ToString("o") }
        seven_day_sonnet = @{ utilization = 12.0; resets_at = $now.AddDays(3).AddHours(5).ToString("o") }
        seven_day_opus = $null
    }
}

function Wait-ClaudeTask {
    param([Parameter(Mandatory)][Threading.Tasks.Task]$Task)

    while (-not $Task.IsCompleted) {
        Send-HeartbeatIfDue
        Start-Sleep -Milliseconds 100
    }
    if ($Task.IsCanceled) { throw [InvalidOperationException]::new("Claude usage request timed out") }
    if ($Task.IsFaulted) {
        throw [InvalidOperationException]::new("Claude usage request failed: $($Task.Exception.GetBaseException().Message)")
    }
}

function Invoke-ClaudeUsageRequest {
    param([Parameter(Mandatory)][string]$Token, [ValidateRange(1, 300)][int]$TimeoutSeconds = 20)

    if ($null -eq $script:ClaudeHttpClient) {
        Add-Type -AssemblyName System.Net.Http
        if ($PSVersionTable.PSEdition -ne "Core") {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        }
        $script:ClaudeHttpClient = [Net.Http.HttpClient]::new()
        $script:ClaudeHttpClient.Timeout = [Threading.Timeout]::InfiniteTimeSpan
    }

    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, $script:ClaudeUsageUri)
    $request.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new("Bearer", $Token)
    [void]$request.Headers.TryAddWithoutValidation("anthropic-beta", "oauth-2025-04-20")
    [void]$request.Headers.TryAddWithoutValidation("Accept", "application/json")
    [void]$request.Headers.TryAddWithoutValidation("User-Agent", "codex-usage-m5stack-core2/0.1")
    $cancel = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSeconds))
    $response = $null
    try {
        # Poll the task so the Core2 keeps receiving heartbeats meanwhile.
        $sendTask = $script:ClaudeHttpClient.SendAsync($request, $cancel.Token)
        Wait-ClaudeTask $sendTask
        $response = $sendTask.Result
        $bodyTask = $response.Content.ReadAsStringAsync()
        Wait-ClaudeTask $bodyTask
        $status = [int]$response.StatusCode
        if ($status -eq 401 -or $status -eq 403) {
            throw [InvalidOperationException]::new("Claude sign-in rejected (start claude to refresh)")
        }
        if ($status -eq 429) { throw [InvalidOperationException]::new("Claude usage API rate limited (HTTP 429)") }
        if (-not $response.IsSuccessStatusCode) {
            throw [InvalidOperationException]::new("Claude usage API returned HTTP $status")
        }
        try {
            return ConvertFrom-Json -InputObject $bodyTask.Result -ErrorAction Stop
        } catch {
            throw [InvalidOperationException]::new("Claude usage API returned invalid JSON")
        }
    } finally {
        if ($null -ne $response) { $response.Dispose() }
        $request.Dispose()
        $cancel.Dispose()
    }
}

function Get-ClaudeUsageMessage {
    param([switch]$Demo)

    if ($Demo) { return New-ClaudeUsagePayload (New-ClaudeDemoUsage) "max" }
    try {
        $auth = Read-ClaudeOAuth
        $usage = Invoke-ClaudeUsageRequest -Token $auth.Token
        $payload = New-ClaudeUsagePayload $usage $auth.Plan
        Write-Host "[CLAUDE] usage updated"
        return $payload
    } catch [IO.IOException] {
        throw
    } catch {
        [Console]::Error.WriteLine("[CLAUDE] {0}" -f $_.Exception.Message)
        return New-ClaudeErrorPayload $_.Exception.Message
    }
}
