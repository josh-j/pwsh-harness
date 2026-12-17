#!/usr/bin/env -S pwsh -NoLogo -NoProfile -File
#Requires -Version 7.6
# PwshHarness portable launcher.
<#
.SYNOPSIS
Launch or configure a portable checkout or bundle, falling back to saved per-user configuration.
-Prompt runs one headless prompt: the answer (or -OutputFormat Json|StreamJson) on stdout, diagnostics on stderr.
Exit codes: 0 success, 1 run failure, 2 usage or configuration error, 130 cancelled.
#>
[CmdletBinding()]
param(
    [string]$Prompt,
    [string]$Provider,
    [string]$Model,
    [string]$BaseUrl,
    [ValidateSet('code', 'auto', 'chat')][string]$Behavior,
    [Security.SecureString]$ApiKey,
    [string]$Path,
    [string[]]$IncludeFiles = @(),
    [switch]$IncludeDiff,
    [switch]$NoTui,
    [switch]$Agent,
    [ValidateSet('Approve', 'Auto', 'ReadOnly')][string]$Autonomy,
    [string]$Resume,
    [switch]$NoPersist,
    [ValidateSet('Text', 'Json', 'StreamJson')][string]$OutputFormat = 'Text',
    [switch]$SaveConfig,
    [switch]$PassThru,
    [switch]$Configure,
    [ValidateRange(1, 256)][int]$MaxSteps,
    [ValidateRange(1, 86400)][int]$TimeoutSeconds,
    [string]$SystemPrompt,
    [string[]]$AllowedTools,
    [string[]]$OptionalExtensions,
    [switch]$Version,
    [switch]$Help,
    [Parameter(ValueFromPipeline)][object]$InputObject,
    # A hashtable, or a JSON object string for cmd and POSIX shells.
    [object]$Options = @{}
)
begin {
    $pipedInput = [Collections.Generic.List[object]]::new()
}
process {
    if ($PSBoundParameters.ContainsKey('InputObject') -and $null -ne $InputObject) {
        $pipedInput.Add($InputObject)
    }
}
end {
    $ErrorActionPreference = 'Stop'
    $exitCode = 0
    $stateRoot = Join-Path $PSScriptRoot state
    $instance = $null
    function ConvertTo-LauncherOptionValue {
        # JSON integers parse as Int64; settings are Int32.
        [CmdletBinding()]
        param($Value)
        if ($Value -is [long] -and $Value -ge [int]::MinValue -and $Value -le [int]::MaxValue) {
            [int]$Value
        }
        elseif ($Value -is [hashtable]) {
            $copy = @{}
            foreach ($key in $Value.Keys) {
                $copy[$key] = ConvertTo-LauncherOptionValue -Value $Value[$key]
            }
            $copy
        }
        elseif ($Value -is [object[]]) {
            , @($Value | ForEach-Object { ConvertTo-LauncherOptionValue -Value $_ })
        }
        else {
            $Value
        }
    }
    function Split-LauncherCommaList {
        [CmdletBinding()]
        [OutputType([string[]])]
        param([string[]]$Items)
        $list = [Collections.Generic.List[string]]::new()
        foreach ($item in $Items) {
            if ($null -eq $item) {
                continue
            }
            foreach ($part in ($item -split ',')) {
                $trimmed = $part.Trim()
                if ($trimmed) {
                    $list.Add($trimmed)
                }
            }
        }
        , ([string[]]$list.ToArray())
    }
    function Get-LauncherUserConfigPath {
        [CmdletBinding()]
        param()
        if ($IsWindows) {
            Join-Path (Join-Path $env:APPDATA 'PwshHarness') 'config.json'
        }
        else {
            $configBase = if ($env:XDG_CONFIG_HOME) {
                $env:XDG_CONFIG_HOME
            }
            else {
                Join-Path $HOME '.config'
            }
            Join-Path (Join-Path $configBase 'pwsh-harness') 'config.json'
        }
    }
    function Test-LauncherStateWritable {
        [CmdletBinding()]
        param([string]$StateRoot, [string]$LauncherRoot)
        if ([IO.File]::Exists($StateRoot)) {
            return $false
        }
        $directory = [IO.Directory]::Exists($StateRoot) ? $StateRoot : $LauncherRoot
        if (-not [IO.Directory]::Exists($directory)) {
            return $false
        }
        $probe = Join-Path $directory ('.pwsh-harness-write-probe-' + [guid]::NewGuid().ToString('N'))
        $stream = $null
        try {
            $stream = [IO.FileStream]::new($probe, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            $stream.Dispose()
            $stream = $null
            $true
        }
        catch {
            $false
        }
        finally {
            if ($stream) {
                $stream.Dispose()
            }
            if ([IO.File]::Exists($probe)) {
                [IO.File]::Delete($probe)
            }
        }
    }
    function Split-LauncherIncludeFile {
        [CmdletBinding()]
        param([string[]]$Items, [string]$Workspace)
        if ($Items.Count -ne 1) {
            return , $Items
        }
        $item = $Items[0]
        if (-not $item.Contains(',')) {
            return , $Items
        }
        $combined = [IO.Path]::Combine($Workspace, $item)
        if ((Test-Path -LiteralPath $combined) -or (Test-Path -Path $combined)) {
            return , $Items
        }
        # pwsh -File binds unquoted a,b as one string; split only top-level commas (outside {...}) when every part resolves.
        $parts = [Collections.Generic.List[string]]::new()
        $buffer = [Text.StringBuilder]::new()
        $depth = 0
        foreach ($char in $item.ToCharArray()) {
            if ($char -eq '{') {
                $depth++
                $null = $buffer.Append($char)
            }
            elseif ($char -eq '}' -and $depth -gt 0) {
                $depth--
                $null = $buffer.Append($char)
            }
            elseif ($char -eq ',' -and $depth -eq 0) {
                $segment = $buffer.ToString()
                if ($segment) {
                    $parts.Add($segment)
                }
                $null = $buffer.Clear()
            }
            else {
                $null = $buffer.Append($char)
            }
        }
        if ($buffer.Length -gt 0) {
            $parts.Add($buffer.ToString())
        }
        if ($parts.Count -le 1) {
            return , $Items
        }
        foreach ($part in $parts) {
            $candidate = [IO.Path]::Combine($Workspace, $part)
            if (-not ((Test-Path -LiteralPath $candidate) -or (Test-Path -Path $candidate))) {
                return , $Items
            }
        }
        , ([string[]]$parts.ToArray())
    }
    try {
        $manifestPath = Join-Path $PSScriptRoot 'src/PwshHarness/PwshHarness.psd1'
        if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
            $versions = @(foreach ($moduleRoot in @((Join-Path $PSScriptRoot 'PwshHarness'), (Join-Path $PSScriptRoot 'modules/PwshHarness'))) {
                    if (-not [IO.Directory]::Exists($moduleRoot)) {
                        continue
                    }
                    Get-ChildItem -LiteralPath $moduleRoot -Directory | Where-Object {
                        $parsed = $null
                        [version]::TryParse($_.Name, [ref]$parsed) -and
                        (Test-Path -LiteralPath (Join-Path $_.FullName 'PwshHarness.psd1'))
                    }
                })
            $versions = @($versions | Sort-Object { [version]$_.Name } -Descending)
            if (-not $versions.Count) {
                throw 'Module not found beside the launcher. Clone the complete repository or unpack the complete bundle.'
            }
            $manifestPath = Join-Path $versions[0].FullName 'PwshHarness.psd1'
        }
        if ($Version) {
            $manifestData = Import-PowerShellDataFile -LiteralPath $manifestPath
            Write-Output "PwshHarness $($manifestData.ModuleVersion)"
            exit 0
        }
        if ($Help) {
            Import-Module -Name $manifestPath -Force
            Start-PwshHarness -Help
            exit 0
        }
        if ($Options -is [string]) {
            try {
                $Options = $Options.Trim() ? (ConvertTo-LauncherOptionValue -Value ($Options | ConvertFrom-Json -AsHashtable -ErrorAction Stop)) : @{}
            }
            catch {
                throw "-Options must be a hashtable or a JSON object string: $($_.Exception.Message)"
            }
        }
        if ($Options -isnot [hashtable]) {
            throw '-Options must be a hashtable or a JSON object string.'
        }
        $Options = $Options.Clone()
        if ($PSBoundParameters.ContainsKey('MaxSteps')) {
            $Options['Agent.MaxSteps'] = $MaxSteps
        }
        if ($PSBoundParameters.ContainsKey('TimeoutSeconds')) {
            $Options['TimeoutSeconds'] = $TimeoutSeconds
            $Options['Agent.MaxRunSeconds'] = $TimeoutSeconds
        }
        if ($PSBoundParameters.ContainsKey('SystemPrompt')) {
            $Options['SystemPrompt'] = $SystemPrompt
        }
        if ($PSBoundParameters.ContainsKey('AllowedTools')) {
            $Options['Agent.AllowedTools'] = Split-LauncherCommaList -Items $AllowedTools
        }
        if ($PSBoundParameters.ContainsKey('OptionalExtensions')) {
            $Options['Extensions.Optional'] = Split-LauncherCommaList -Items $OptionalExtensions
        }
        Import-Module -Name $manifestPath -Force
        $parameters = @{}
        foreach ($name in @('Provider', 'Model', 'BaseUrl', 'Behavior', 'ApiKey')) {
            if ($PSBoundParameters.ContainsKey($name)) {
                $parameters[$name] = $PSBoundParameters[$name]
            }
        }
        if ($PSBoundParameters.ContainsKey('Options') -or $Options.Count) {
            $parameters.Options = $Options
        }
        $portableConfig = Join-Path $stateRoot 'config.json'
        $userConfig = Get-LauncherUserConfigPath
        $usePortable = (Test-Path -LiteralPath $portableConfig -PathType Leaf) -or (-not (Test-Path -LiteralPath $userConfig -PathType Leaf) -and (Test-LauncherStateWritable -StateRoot $stateRoot -LauncherRoot $PSScriptRoot))
        if ($Configure) {
            if ($usePortable) {
                $parameters.ConfigPath = $portableConfig
            }
            Set-PwshHarnessConfig @parameters
        }
        else {
            $hostParameters = @{ Options = $Options }
            if ($usePortable) {
                $hostParameters.ConfigPath = $portableConfig
                $hostParameters.DataDirectory = Join-Path $stateRoot 'data'
            }
            $instance = New-HarnessHost @hostParameters
            foreach ($name in @('Path', 'IncludeFiles', 'IncludeDiff', 'SaveConfig', 'Agent', 'Autonomy', 'Resume', 'NoPersist')) {
                if ($PSBoundParameters.ContainsKey($name)) {
                    $parameters[$name] = $PSBoundParameters[$name]
                }
            }
            if ($parameters.ContainsKey('IncludeFiles')) {
                $workspace = $Path ? $Path : (Get-Location).ProviderPath
                $parameters.IncludeFiles = Split-LauncherIncludeFile -Items $IncludeFiles -Workspace $workspace
            }
            if ($PSBoundParameters.ContainsKey('Prompt')) {
                if ($pipedInput.Count -gt 0) {
                    $pipedInput | Start-PwshHarness -HarnessHost $instance -Prompt $Prompt -OutputFormat $OutputFormat -PassThru:$PassThru @parameters
                }
                else {
                    Start-PwshHarness -HarnessHost $instance -Prompt $Prompt -OutputFormat $OutputFormat -PassThru:$PassThru @parameters
                }
            }
            else {
                Start-PwshHarness -HarnessHost $instance -NoTui:$NoTui @parameters
            }
        }
    }
    catch [Management.Automation.PipelineStoppedException] {
        $exitCode = 130
    }
    catch {
        # A failed headless run carries its exit code; anything else here is a usage or configuration error.
        $isHeadlessFailure = $_.FullyQualifiedErrorId -clike 'PwshHarness.HeadlessFailure*'
        $exitCode = if ($isHeadlessFailure -and $null -ne $_.TargetObject -and $null -ne $_.TargetObject.ExitCode) {
            [int]$_.TargetObject.ExitCode
        }
        elseif ($_.Exception.Data -and $_.Exception.Data.Contains('ExitCode')) {
            [int]$_.Exception.Data['ExitCode']
        }
        else {
            2
        }
        $message = $_.Exception.Message
        if (-not $isHeadlessFailure -and $OutputFormat -cin @('Json', 'StreamJson') -and -not $PassThru) {
            $safeMessage = (Get-Command -Name ConvertTo-HarnessSafeText -ErrorAction Ignore) ? (ConvertTo-HarnessSafeText $message) : $message
            $envelope = [ordered]@{
                SessionId    = $null
                Text         = ''
                Failure      = [ordered]@{ Code = 'ConfigurationError'; Message = $safeMessage }
                Usage        = $null
                Model        = $Model ? $Model : $null
                Provider     = $Provider ? $Provider : $null
                AgentSummary = $null
                CodeBlocks   = @()
                Diagnostics  = @()
            }
            $payload = if ($OutputFormat -ceq 'StreamJson') {
                [ordered]@{
                    Type      = 'result'
                    Timestamp = [datetime]::UtcNow.ToString('o')
                    SessionId = $null
                    Data      = $envelope
                }
            }
            else {
                $envelope
            }
            [Console]::Out.WriteLine(($payload | ConvertTo-Json -Depth 6 -Compress))
            [Console]::Out.Flush()
        }
        if (-not ($_.Exception.Data -and $_.Exception.Data.Contains('AlreadyReported') -and $_.Exception.Data['AlreadyReported'])) {
            [Console]::Error.WriteLine($message)
        }
    }
    finally {
        if ($instance) {
            $instance.Dispose()
        }
    }
    exit $exitCode
}
