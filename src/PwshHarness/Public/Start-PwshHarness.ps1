#Requires -Version 7.6
function Start-PwshHarness {
    <#
    .SYNOPSIS
    Start the terminal assistant with explicit user actions, or with -Prompt run one headless prompt: the answer on stdout,
    diagnostics on stderr, and a terminating error (non-zero exit under pwsh -Command) when the run fails.
    .DESCRIPTION
    Interactive sessions default to Auto unless Approve or ReadOnly was selected or saved. Non-interactive runs (including
    redirected stdin without -Prompt and -Prompt headless runs) stay in Approve unless -Autonomy Auto or -Options @{ Autonomy = 'Auto' }
    is passed explicitly. Headless failures throw a terminating ErrorRecord with a structured ExitCode in
    $_.Exception.Data['ExitCode'] (and $_.TargetObject.ExitCode when available): 1 for run failure, 2 for usage or
    configuration errors, and 130 for cancellation.
    #>
    [CmdletBinding()]
    param(
        [switch]$NoTui,
        [string]$Provider,
        [string]$Model,
        [string]$BaseUrl,
        [ValidateSet('code', 'auto', 'chat')][string]$Behavior,
        [Security.SecureString]$ApiKey,
        [switch]$SaveConfig,
        [switch]$Agent,
        [ValidateSet('Approve', 'Auto', 'ReadOnly')][string]$Autonomy,
        [string]$ConfigPath,
        [hashtable]$Options = @{},
        [string]$Resume,
        [string]$Path,
        [string[]]$IncludeFiles = @(),
        [switch]$IncludeDiff,
        [string]$Renderer = 'Default',
        [switch]$NoPersist,
        [object]$HarnessHost,
        [string]$Prompt,
        [Parameter(ValueFromPipeline)][object]$InputObject,
        [ValidateSet('Text', 'Json', 'StreamJson')][string]$OutputFormat = 'Text',
        [switch]$PassThru,
        [ValidateRange(1, 256)][int]$MaxSteps,
        [ValidateRange(1, 86400)][int]$TimeoutSeconds,
        [string]$SystemPrompt,
        [string[]]$AllowedTools,
        [string[]]$OptionalExtensions,
        [switch]$Version,
        [switch]$Help
    )
    begin {
        $pipedItems = [Collections.Generic.List[string]]::new()
        $pipedBytes = 0
        $pipedTruncated = $false
        $maxStdinBytes = 262144
        $utf8 = [Text.UTF8Encoding]::new($false)
    }
    process {
        if (-not $PSBoundParameters.ContainsKey('InputObject') -or $null -eq $InputObject -or $pipedTruncated) {
            return
        }
        $itemText = ($InputObject -is [string]) ? $InputObject : (($InputObject | Out-String).TrimEnd())
        $separatorBytes = $pipedItems.Count -gt 0 ? 1 : 0
        $itemBytes = $utf8.GetByteCount($itemText)
        if ($pipedBytes + $separatorBytes + $itemBytes -le $maxStdinBytes) {
            $pipedItems.Add($itemText)
            $pipedBytes += $separatorBytes + $itemBytes
        }
        else {
            $remaining = $maxStdinBytes - $pipedBytes - $separatorBytes
            if ($remaining -gt 0) {
                $excerpt = Get-HarnessTextExcerpt -Text $itemText -MaxBytes $remaining
                if ($excerpt.Text) {
                    $pipedItems.Add($excerpt.Text)
                }
            }
            $pipedTruncated = $true
        }
    }
    end {
        if ($Version) {
            $moduleVersion = if ($MyInvocation.MyCommand.Module -and $MyInvocation.MyCommand.Module.Version) {
                $MyInvocation.MyCommand.Module.Version.ToString()
            }
            else {
                [string](Import-PowerShellDataFile -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'PwshHarness.psd1')).ModuleVersion
            }
            Write-Output "PwshHarness $moduleVersion"
            return
        }
        if ($Help) {
            Write-Output (Get-HarnessCliHelpText)
            return
        }
        $arguments = @{} + $PSBoundParameters
        $arguments.Remove('Agent')
        $arguments.Remove('Autonomy')
        foreach ($name in @('Prompt', 'InputObject', 'OutputFormat', 'PassThru', 'MaxSteps', 'TimeoutSeconds', 'SystemPrompt', 'AllowedTools', 'OptionalExtensions', 'Version', 'Help')) {
            $arguments.Remove($name)
        }
        $headless = $PSBoundParameters.ContainsKey('Prompt')
        $interactive = -not $headless -and (Test-HarnessInteractive)
        if (-not $headless -and ($PassThru -or $PSBoundParameters.ContainsKey('OutputFormat'))) {
            $usageError = [ArgumentException]::new('-OutputFormat and -PassThru require -Prompt.')
            $usageError.Data['ExitCode'] = 2
            $PSCmdlet.ThrowTerminatingError([Management.Automation.ErrorRecord]::new(
                    $usageError, 'PwshHarness.UsageError', [Management.Automation.ErrorCategory]::InvalidArgument, [pscustomobject]@{ ExitCode = 2; Code = 'UsageError' }))
        }
        $connectionParameters = @{}
        foreach ($name in @('ApiKey', 'SaveConfig', 'BaseUrl', 'Provider', 'Model', 'Behavior')) {
            if ($name -in @('BaseUrl', 'Provider', 'Model') -and $PSBoundParameters.ContainsKey($name)) {
                $connectionParameters[$name] = $PSBoundParameters[$name]
            }
            $arguments.Remove($name)
        }
        $selection = Resolve-HarnessAgentSelection $Options $PSBoundParameters
        $Options = Merge-HarnessCliFlagOption -Options $selection.Options -BoundParameters $PSBoundParameters
        $selectedMode = $selection.Mode
        foreach ($name in @('Provider', 'Model', 'BaseUrl', 'Behavior')) {
            if ($PSBoundParameters.ContainsKey($name)) {
                $Options[$name] = if ($name -eq 'Behavior') {
                    $PSBoundParameters[$name].ToLowerInvariant()
                }
                else {
                    $PSBoundParameters[$name]
                }
            }
        }
        $ownsHost = -not $HarnessHost
        $session = $null
        try {
            if ($PSBoundParameters.ContainsKey('Path')) {
                $Options.ContextPath = $Path
                $arguments.Remove('Path')
            }
            if ($ownsHost) {
                $HarnessHost = New-HarnessHost -ConfigPath $ConfigPath -Options $Options
            }
            $config = $HarnessHost.ConfigService.Resolve($Options, $ConfigPath)
            $HarnessHost.ExtensionLoader.Load($config.ExtensionPaths)
            $session = $HarnessHost.NewSession($config)
            Initialize-HarnessConnection -HarnessHost $HarnessHost -Session $session -Config $config -ApiKey $ApiKey -Interactive $interactive -SaveConfig:$SaveConfig -ConfigPath $ConfigPath -ConnectionParameters $connectionParameters -Options $Options
            if (-not $Resume -and $env:PSHARN_RELOAD_HANDOFF -and [IO.File]::Exists($env:PSHARN_RELOAD_HANDOFF)) {
                # A development reload continues the conversation it handed off.
                $Resume = (Invoke-HarnessFileRetry { [IO.File]::ReadAllText($env:PSHARN_RELOAD_HANDOFF) } | ConvertFrom-Json).SessionId
            }
            if ($Resume) {
                # Resume before selecting a mode: changing the conversation revokes Auto.
                $null = $HarnessHost.Commands.Invoke("/resume $Resume", $session, $null)
                $arguments.Remove('Resume')
            }
            $source = $selection.Source
            if (-not $selectedMode -and $Options['Agent.Enabled'] -ne $false) {
                # Interactive sessions start in Auto unless disabled or a restrictive mode was saved.
                $saved = $HarnessHost.ConfigService.GetPath($ConfigPath)
                $saved = [IO.File]::Exists($saved) ? ([IO.File]::ReadAllText($saved) | ConvertFrom-Json -AsHashtable)['Autonomy'] : $null
                if ($saved -ceq 'ReadOnly') {
                    $selectedMode = 'ReadOnly'; $source = 'Default'
                }
                elseif ($saved -cne 'Approve' -and $interactive) {
                    # Only interactive sessions start in Auto by default; headless or redirected runs stay in Approve unless -Autonomy Auto is passed.
                    $selectedMode = 'Auto'; $source = 'Default'
                }
            }
            if ($selectedMode) {
                $null = $HarnessHost.AgentControl.SelectMode($session, $selectedMode, $source)
            }
            if ($headless) {
                $session.Persist = -not $NoPersist
                if (-not $Options.ContainsKey('Agent.Enabled')) {
                    $Options['Agent.Enabled'] = [bool]$session.Config.'Agent.Enabled'
                }
                $effectivePrompt = $Prompt
                if ($pipedItems.Count -gt 0) {
                    $effectivePrompt = Format-HarnessStdinPrompt -Prompt $Prompt -StdinText ($pipedItems -join "`n") -MaxBytes $maxStdinBytes -Truncated:$pipedTruncated
                }
                elseif ([Console]::IsInputRedirected) {
                    $redirectedStdin = Read-HarnessRedirectedStdin -MaxBytes $maxStdinBytes
                    if ($redirectedStdin) {
                        $effectivePrompt = Format-HarnessStdinPrompt -Prompt $Prompt -StdinText $redirectedStdin -MaxBytes $maxStdinBytes
                    }
                }
                $headlessArguments = @{
                    HarnessHost = $HarnessHost; State = $session; Config = $config; Prompt = $effectivePrompt; Options = $Options
                    ApiKey = $ApiKey; IncludeFiles = $IncludeFiles; IncludeDiff = $IncludeDiff
                }
                return Invoke-HarnessHeadless -OutputFormat $OutputFormat -PassThru:$PassThru -Arguments $headlessArguments
            }
            $arguments.HarnessHost = $HarnessHost
            $arguments.Config = $config
            $arguments.Session = $session
            $arguments.Options = $Options
            PwshHarness.Tui\Start-PwshHarness @arguments
        }
        catch {
            if ($interactive) {
                $record = $_
                $message = & (Get-Module PwshHarness.Tui -All | Where-Object Path -EQ (Join-Path (Split-Path $PSScriptRoot -Parent) 'Modules/PwshHarness.Tui/PwshHarness.Tui.psm1') | Select-Object -First 1) {
                    param($failure)
                    # The process exits here, so the in-session hints (F12 logs, retry with Enter) do not apply.
                    ConvertTo-HarnessSafeText ((Get-TuiFrontendErrorMessage $failure) -replace ' Details: F12 \(/logs\)\..*\z', '')
                } $record
                [Console]::Error.WriteLine($PSStyle.Foreground.Yellow + '! Setup stopped: ' + $message + $PSStyle.Reset)
                $setupException = [InvalidOperationException]::new($message)
                $setupException.Data['ExitCode'] = 2
                $setupException.Data['AlreadyReported'] = $true
                $setupError = [Management.Automation.ErrorRecord]::new($setupException, 'PwshHarness.SetupStopped',
                    [Management.Automation.ErrorCategory]::InvalidOperation, [pscustomobject]@{ ExitCode = 2; Code = 'SetupStopped' })
                $PSCmdlet.WriteError($setupError)
            }
            else {
                if ($headless -and $_.FullyQualifiedErrorId -cnotlike 'PwshHarness.HeadlessFailure*') {
                    $targetException = $_.Exception
                    while ($targetException.InnerException -and ($targetException -is [Management.Automation.MethodInvocationException] -or
                            $targetException -is [Reflection.TargetInvocationException])) {
                        $targetException = $targetException.InnerException
                    }
                    if (-not $targetException.Data.Contains('ExitCode')) {
                        $targetException.Data['ExitCode'] = 2
                    }
                }
                Invoke-HarnessPublicError $PSCmdlet $_
            }
        }
        finally {
            if ($session) {
                $HarnessHost.AgentControl.Revoke($session)
                $HarnessHost.Credentials.Set($session, $null)
            }
            if ($ownsHost -and $HarnessHost) {
                $HarnessHost.Dispose()
                # The shell outlives the session: return the session's index, transcript and frame garbage now. An idle
                # prompt may never reach the next collection, and the shell kept 513 MB after /quit (wlab, 2026-11-03).
                $arguments = $session = $HarnessHost = $null
                [GC]::Collect(2, [GCCollectionMode]::Aggressive, $true, $true)
            }
        }
    }
}
