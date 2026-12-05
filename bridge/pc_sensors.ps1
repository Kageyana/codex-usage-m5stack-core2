$script:HwinfoCpuPowerNames = @(
    'CPU Package Power \(SMU\)'
    'CPU Package Power'
    'CPU \u30d1\u30c3\u30b1\u30fc\u30b8\s*\u96fb\u529b(?:\s*\(SMU\))?'
    'CPU PPT'
)

function ConvertTo-SensorNumber {
    param([AllowNull()][object]$Value)

    [double]$number = 0
    if ([double]::TryParse([string]$Value, [Globalization.NumberStyles]::Float,
            [Globalization.CultureInfo]::InvariantCulture, [ref]$number) -and
        -not [double]::IsNaN($number) -and -not [double]::IsInfinity($number)) {
        return [Math]::Round($number, 1)
    }
}

function Get-HwinfoSensorValue {
    param([string[]]$Labels, [string[]]$Values, [string[]]$Names, [string]$Unit)

    foreach ($name in $Names) {
        for ($index = 2; $index -lt $Labels.Count; $index++) {
            if ($Labels[$index] -notmatch "(^|\|)$name\s*\[[^\]]*$Unit\](?:_\d+)?$") { continue }
            $number = ConvertTo-SensorNumber ([string]$Values[$index]).Replace(",", ".")
            if ($null -ne $number) { return $number }
        }
    }
}

function Read-HwinfoSensorLog {
    param([string]$Path)

    $file = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if (-not $file -or $file.PSIsContainer -or ([DateTime]::UtcNow - $file.LastWriteTimeUtc).TotalSeconds -gt 30) { return }

    $header = Get-Content -LiteralPath $file.FullName -TotalCount 1 -Encoding UTF8 -ErrorAction Stop
    $sample = Get-Content -LiteralPath $file.FullName -Tail 4 -Encoding UTF8 -ErrorAction Stop |
        Where-Object { $_ -match '^\s*"?\d' } | Select-Object -Last 1
    if (-not $header -or -not $sample) { return }

    $delimiter = if ($header -match '^\s*"?[^",;]+"?;') { ';' } else { ',' }
    # Temporary column names preserve duplicate labels in HWiNFO's CSV header.
    $columnNames = 0..([regex]::Matches($header, $delimiter).Count) | ForEach-Object { "column$_" }
    $labels = ($header | ConvertFrom-Csv -Header $columnNames -Delimiter $delimiter).PSObject.Properties.Value
    $values = ($sample | ConvertFrom-Csv -Header $columnNames -Delimiter $delimiter).PSObject.Properties.Value

    return @{
        cpu = @{
            temperatureC = Get-HwinfoSensorValue $labels $values @('CPU \(Tctl/Tdie\)', 'CPU Package', 'Core Max') 'C'
            powerW = Get-HwinfoSensorValue $labels $values $script:HwinfoCpuPowerNames 'W'
        }
        gpu0 = @{
            temperatureC = Get-HwinfoSensorValue $labels $values @('GPU 0 Temperature') 'C'
            powerW = Get-HwinfoSensorValue $labels $values @('GPU 0 Power') 'W'
        }
        gpu1 = @{
            temperatureC = Get-HwinfoSensorValue $labels $values @('GPU 1 Temperature') 'C'
            powerW = Get-HwinfoSensorValue $labels $values @('GPU 1 Power') 'W'
        }
        psuOutputW = Get-HwinfoSensorValue $labels $values @('PSU Output Power', 'PSU Power Out', 'PSU Power', '[^|]*HX1000i[^|]*\|(?:Total )?Power Out(?:put)?') 'W'
    }
}

function Read-HwinfoGadgetSensors {
    if (-not (Get-Process -Name HWiNFO64 -ErrorAction SilentlyContinue)) { return }

    foreach ($hive in @([Microsoft.Win32.Registry]::CurrentUser, [Microsoft.Win32.Registry]::LocalMachine)) {
        $key = $null
        try {
            $key = $hive.OpenSubKey('SOFTWARE\HWiNFO64\VSB')
            if (-not $key) { continue }

            $sensors = @(foreach ($name in ($key.GetValueNames() | Where-Object { $_ -match '^Label\d+$' })) {
                $index = $name.Substring(5)
                $raw = $key.GetValue("ValueRaw$index")
                if ($null -eq $raw) { continue }
                [pscustomobject]@{
                    Group = $key.GetValue("Sensor$index")
                    Label = $key.GetValue($name)
                    Formatted = $key.GetValue("Value$index")
                    Raw = $raw
                }
            })
            if ($sensors.Count -gt 0) { return $sensors }
        } catch {
            Write-Verbose "HWiNFO gadget unavailable in $($hive.Name): $($_.Exception.Message)"
        } finally {
            if ($key) { $key.Dispose() }
        }
    }
}

function Get-HwinfoGadgetValue {
    param([object[]]$Sensors, [string[]]$Names, [string]$Unit)

    $unitPattern = if ($Unit -eq 'C') { '(?:\u2103|\u2109|\u00b0?[CF])\s*$' } else { '\d\s*W\s*$' }
    foreach ($name in $Names) {
        foreach ($sensor in ($Sensors | Where-Object { $_.Label -match "^(?:$name)$" -and $_.Formatted -match $unitPattern })) {
            $value = ConvertTo-SensorNumber ([string]$sensor.Raw).Replace(",", ".")
            if ($null -eq $value) { continue }
            if ($Unit -eq 'C' -and $sensor.Formatted -match '(?:\u2109|F)\s*$') {
                return [Math]::Round(($value - 32) * 5 / 9, 1)
            }
            return $value
        }
    }
}

function Read-NvidiaSensorRows {
    $nvidiaSmi = Get-Command -Name "nvidia-smi.exe" -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $nvidiaSmi) { return }

    $process = [Diagnostics.Process]::new()
    try {
        $process.StartInfo.FileName = $nvidiaSmi.Source
        $process.StartInfo.Arguments = "--query-gpu=index,temperature.gpu,power.draw,name --format=csv,noheader,nounits"
        $process.StartInfo.UseShellExecute = $false
        $process.StartInfo.CreateNoWindow = $true
        $process.StartInfo.RedirectStandardOutput = $true
        $process.StartInfo.RedirectStandardError = $true
        if (-not $process.Start()) { return }

        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(2000)) {
            $process.Kill()
            return
        }
        if ($process.ExitCode -ne 0) {
            Write-Verbose "GPU sensors unavailable: $($stderr.GetAwaiter().GetResult().Trim())"
            return
        }

        foreach ($line in ($stdout.GetAwaiter().GetResult() -split '\r?\n')) {
            if ($line -match '^\s*(\d+)\s*,\s*([^,]+),\s*([^,]+),\s*(.+)$') {
                [pscustomobject]@{
                    Index = [int]$Matches[1]
                    TemperatureC = ConvertTo-SensorNumber $Matches[2]
                    PowerW = ConvertTo-SensorNumber $Matches[3]
                    Model = $Matches[4].Trim()
                }
            }
        }
    } catch {
        Write-Verbose "GPU sensors unavailable: $($_.Exception.Message)"
    } finally {
        $process.Dispose()
    }

}

function Get-PcSensorPayload {
    param([string]$HwinfoLog)

    $csv = $null
    if ($HwinfoLog) {
        try {
            $csv = Read-HwinfoSensorLog $HwinfoLog
        } catch {
            Write-Verbose "HWiNFO log unavailable: $($_.Exception.Message)"
        }
    }

    $gadget = @(Read-HwinfoGadgetSensors)
    $cpuSensors = @($gadget | Where-Object { $_.Group -match '^CPU\s+\[#0\]:' })
    $cpuTemperature = Get-HwinfoGadgetValue $cpuSensors @('CPU \(Tctl/Tdie\)', 'CPU Package', 'Core Max') 'C'
    $cpuPower = Get-HwinfoGadgetValue $cpuSensors $script:HwinfoCpuPowerNames 'W'
    $psuSensors = @($gadget | Where-Object { $_.Group -match 'Corsair|\bPSU\b|Power Supply' })
    $psuOutput = Get-HwinfoGadgetValue $psuSensors @('PSU Output Power', 'PSU (?:Power|\u96fb\u529b) Out(?:put)?', '(?:Total )?Power Out(?:put)?', 'PSU Power') 'W'

    $payload = [ordered]@{
        type = "pc_sensors"
        cpu = @{
            temperatureC = if ($null -ne $cpuTemperature) { $cpuTemperature } else { $csv.cpu.temperatureC }
            powerW = if ($null -ne $cpuPower) { $cpuPower } else { $csv.cpu.powerW }
        }
        gpu0 = $null
        gpu1 = $null
        psuOutputW = if ($null -ne $psuOutput) { $psuOutput } else { $csv.psuOutputW }
    }

    $nvidia = @(Read-NvidiaSensorRows)
    for ($index = 0; $index -lt 2; $index++) {
        $key = "gpu$index"
        $driver = $nvidia | Where-Object Index -eq $index | Select-Object -First 1
        $matchingSensors = if ($driver) {
            $modelPattern = "^(?:dGPU|GPU)\s+\[#\d+\]:\s*$([regex]::Escape($driver.Model))(?:\s*:.*)?$"
            $cardCount = @($nvidia | Where-Object Model -eq $driver.Model).Count
            if ($cardCount -eq 1) { $gadget | Where-Object { $_.Group -match $modelPattern } }
        } else {
            $gadget | Where-Object { $_.Group -match "^(?:dGPU|GPU)\s+\[#$index\]:" }
        }

        $temperature = Get-HwinfoGadgetValue $matchingSensors @('GPU Memory Junction Temperature', 'GPU \u30e1\u30e2\u30ea.*\u6e29\u5ea6') 'C'
        $kind = if ($null -ne $temperature) { "memory" } else { "core" }
        if ($null -eq $temperature) {
            $temperature = Get-HwinfoGadgetValue $matchingSensors @('GPU Temperature', 'GPU \u6e29\u5ea6') 'C'
        }
        if ($null -eq $temperature -and $csv) { $temperature = $csv[$key].temperatureC }
        if ($null -eq $temperature) { $temperature = $driver.TemperatureC }

        $gpuPower = Get-HwinfoGadgetValue $matchingSensors @('GPU Power', 'GPU \u96fb\u529b') 'W'
        if ($null -eq $gpuPower -and $csv) { $gpuPower = $csv[$key].powerW }
        if ($null -eq $gpuPower) { $gpuPower = $driver.PowerW }
        if ($null -ne $temperature -or $null -ne $gpuPower) {
            $payload[$key] = @{ temperatureC = $temperature; temperatureKind = $kind; powerW = $gpuPower }
        }
    }
    return $payload
}
