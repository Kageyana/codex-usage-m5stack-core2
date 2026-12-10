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
    [switch]$NoStartupRegistration
)

function Register-BridgeStartupTask {
    param([string]$ScriptPath, [System.Collections.Generic.IDictionary[string, object]]$BridgeParameters)

    $taskName = 'Codex Usage M5Stack Core2'
    if (Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue) { return }

    $windowsPowerShell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $startupArguments = @('-NoProfile', '-WindowStyle', 'Hidden', '-File', ('"' + $ScriptPath + '"'), '-NoStartupRegistration')
    foreach ($name in @('Port', 'Baud', 'Interval', 'ReconnectInterval', 'CodexBin', 'ClaudeInterval', 'ClaudeBin')) {
        if (-not $BridgeParameters.ContainsKey($name)) { continue }
        $value = [Convert]::ToString($BridgeParameters[$name], [Globalization.CultureInfo]::InvariantCulture)
        # Double backslashes before embedded quotes and the closing quote.
        $quoted = '"' + ($value -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
        $startupArguments += @("-$name", $quoted)
    }

    $location = Get-Location
    $workingDirectory = if ($location.Provider.Name -eq 'FileSystem') { $location.ProviderPath } else { $PSScriptRoot }
    $action = New-ScheduledTaskAction -Execute $windowsPowerShell -Argument ($startupArguments -join ' ') -WorkingDirectory $workingDirectory -ErrorAction Stop
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $user = $identity.Name
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user -ErrorAction Stop
        $trigger.Delay = 'PT30S'
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited -ErrorAction Stop
    } finally {
        $identity.Dispose()
    }
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -RestartCount 3 -RestartInterval ([TimeSpan]::FromMinutes(1)) -ErrorAction Stop
    Register-ScheduledTask -TaskName $taskName -TaskPath '\' -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
        -Description 'Start the Codex usage and PC sensor bridge after sign-in.' -ErrorAction Stop | Out-Null
    Write-Host "[STARTUP] registered '$taskName' for your Windows sign-in"
}

$bridgePath = Join-Path $PSScriptRoot "codex_usage_bridge.ps1"
if (-not (Test-Path -LiteralPath $bridgePath -PathType Leaf)) {
    throw "Bridge script not found: $bridgePath"
}

if (-not $Demo -and -not $NoStartupRegistration) {
    try {
        Register-BridgeStartupTask -ScriptPath $PSCommandPath -BridgeParameters $PSBoundParameters
    } catch {
        Write-Warning "Could not register the Windows sign-in task: $($_.Exception.Message)"
    }
}

[void]$PSBoundParameters.Remove('NoStartupRegistration')
& $bridgePath @PSBoundParameters
