#Requires -Version 7.6
function New-EngineUsage {
    [CmdletBinding()]
    param()
    New-HarnessUsage -InputTokens 0 -OutputTokens 0 -TotalTokens 0 -CachedInputTokens 0 -ReasoningTokens 0 -Cost 0
}
function Add-EngineUsage {
    [CmdletBinding()]
    param($Total, $Usage)
    foreach ($name in @('InputTokens', 'OutputTokens', 'TotalTokens', 'CachedInputTokens', 'ReasoningTokens')) {
        $Total[$name] += Get-HarnessUsageCounter $Usage $name
    }
    $Total.Cost = ($null -ne $Total.Cost -and $null -ne $Usage -and $null -ne $Usage.Cost) ? ($Total.Cost + $Usage.Cost) : $null
}
function Add-EngineFailureUsage {
    [CmdletBinding()]
    param($State, $Usage, [hashtable]$Metadata)
    Add-EngineUsage $State.Usage $Usage
    if (-not @(@('InputTokens', 'OutputTokens', 'TotalTokens', 'CachedInputTokens', 'ReasoningTokens') | Where-Object { (Get-HarnessUsageCounter $Usage $_) -gt 0 }).Count) {
        return
    }
    $Metadata.Usage = $Usage
    try {
        Add-EngineTranscript -State $State -Role 'request-failure' -Text ("Uncommitted request usage: $((Get-HarnessUsageCounter $Usage 'TotalTokens')) tokens.") -Metadata $Metadata
    }
    catch {
        $Metadata.TranscriptFailure = $_.Exception.Message
    }
}
function Get-EngineCalibrationKey {
    [CmdletBinding()]
    [OutputType([string])]
    param($Config)
    $Config.ModelProfile ? [string]$Config.ModelProfile : [string]$Config.Model
}
function Get-EngineCalibration {
    [CmdletBinding()]
    param($Store, $Config)
    $profileKey = Get-EngineCalibrationKey -Config $Config
    $key = "$($Config.DataDirectory)/$profileKey"
    if (-not $Store.Calibrations.ContainsKey($key)) {
        $path = Join-Path $Config.DataDirectory 'token-calibration.json'
        $values = @{}
        try {
            $file = Read-HarnessFileByte -Path $path -MaximumBytes 1048576 -AllowMissing -NoHardLinks
            if ($file.Exists) {
                $reader = [IO.StreamReader]::new([IO.MemoryStream]::new($file.Bytes), [Text.UTF8Encoding]::new($false, $true), $true)
                try {
                    $parsed = $reader.ReadToEnd() | ConvertFrom-Json -AsHashtable
                }
                finally {
                    $reader.Dispose()
                }
                if ($parsed -is [Collections.IDictionary]) {
                    $values = $parsed
                }
            }
        }
        catch {
            Write-EngineFault -Store $Store -Extension '<engine>' -Point 'calibration' -Failure $_
        }
        $ratio = if ($values.ContainsKey($profileKey)) {
            [double]$values[$profileKey]
        }
        else {
            1.0
        }
        if ($ratio -le 0 -or [double]::IsNaN($ratio) -or [double]::IsInfinity($ratio)) {
            $ratio = 1.0
        }
        $ratio = [Math]::Clamp($ratio, 0.1, 10.0)
        $Store.Calibrations[$key] = @{ Ratio = $ratio; Path = $path; Values = $values; Key = $profileKey }
    }
    $Store.Calibrations[$key]
}
function Update-EngineCalibration {
    # Input: actual and uncalibrated request estimate. EMA alpha is 0.2, independently keyed by profile or model.
    [CmdletBinding()]
    param($Store, $Config, [long]$Actual, [int]$Estimated)
    if ($Actual -le 0 -or $Estimated -le 0) {
        return
    }
    $calibration = Get-EngineCalibration $Store $Config
    $calibration.Ratio = [Math]::Clamp(0.8 * $calibration.Ratio + 0.2 * ($Actual / [double]$Estimated), 0.1, 10.0)
    $calibration.Values[$calibration.Key] = $calibration.Ratio
    try {
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($calibration.Values | ConvertTo-Json))
        Write-HarnessAtomicFile -Path $calibration.Path -Bytes $bytes
    }
    catch {
        Write-EngineFault -Store $Store -Extension '<engine>' -Point 'calibration' -Failure $_
    }
}
