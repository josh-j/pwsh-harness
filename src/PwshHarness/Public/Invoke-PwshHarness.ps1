#Requires -Version 7.6
function Invoke-PwshHarness {
    <#
    .SYNOPSIS
    Return one proposal, or run the explicitly requested bounded agent.
    .DESCRIPTION
    Returns a structured [HarnessTurnResult] (or [string] for /extend commands) by default for scripting callers.
    Pipeline input supplied via -InputObject is bounded to 256 KiB UTF-8 and attached as <STDIN> context to -Prompt,
    or used directly as the prompt when -Prompt is omitted.
    Pass -PassThru:$false to suppress pipeline output while still executing the turn or command.
    #>
    [CmdletBinding()]
    [OutputType([HarnessTurnResult], [string])]
    param(
        [Parameter(Position = 0)][string]$Prompt,
        [Parameter(ValueFromPipeline)][object]$InputObject,
        [string]$Provider, [string]$Model, [string]$BaseUrl, [ValidateSet('code', 'auto', 'chat')][string]$Behavior, [Security.SecureString]$ApiKey, [switch]$SaveConfig, [switch]$NoValidate, [switch]$PassThru, [switch]$Agent, [ValidateSet('Approve', 'Auto', 'ReadOnly')][string]$Autonomy,
        [hashtable]$Config, [string]$ConfigPath, [string]$Path, [string[]]$IncludeFiles = @(), [switch]$IncludeDiff,
        [hashtable]$Options = @{}, [object]$State, [object]$HarnessHost, [scriptblock]$OnToken,
        [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None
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
        $selectedMode = $null
        try {
            $stdinText = $pipedItems.Count ? ($pipedItems -join "`n") : ''
            $effectivePrompt = Format-HarnessStdinPrompt -Prompt $Prompt -StdinText $stdinText -MaxBytes $maxStdinBytes -Truncated:$pipedTruncated
            if ([string]::IsNullOrWhiteSpace($effectivePrompt)) {
                throw [ArgumentException]::new('Specify -Prompt or supply text through the pipeline.')
            }
            $selection = Resolve-HarnessAgentSelection $Options $PSBoundParameters
            $Options = $selection.Options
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
            if ($PSBoundParameters.ContainsKey('Path')) {
                $Options.ContextPath = $Path
            }
            if (-not $HarnessHost) {
                $HarnessHost = if ($State) {
                    $reference = $script:Hosts[$State.HostId]
                    $owner = if ($reference) {
                        $reference.Target
                    }
                    else {
                        $null
                    }
                    if (-not $owner -or $owner.IsDisposed) {
                        throw 'The session host has been disposed or collected; retain its host while using the session.'
                    }
                    $owner
                }
                else {
                    Get-HarnessDefaultHarnessHost -ConfigPath $ConfigPath -Options $Options
                }
            }
            if (-not $Config) {
                $Config = $HarnessHost.ConfigService.Resolve($Options, $ConfigPath)
            }
            else {
                $Config = $HarnessHost.ConfigService.Copy($Config, $Options)
            }
            if (-not $Options.ContainsKey('Agent.Enabled')) {
                # Scripting compatibility is invocation-local, not an implicitly saved preference.
                $Config['Agent.Enabled'] = $false
            }
            if ($NoValidate) {
                $Config.Validate = $false
            }
            $HarnessHost.ExtensionLoader.Load($Config.ExtensionPaths)
            if (-not $State) {
                $State = $HarnessHost.NewSession($Config)
            }
            Initialize-HarnessConnection -HarnessHost $HarnessHost -Session $State -Config $Config -ApiKey $ApiKey -Interactive $false -SaveConfig:$SaveConfig -ConfigPath $ConfigPath -Options $Options
            if ($Options.ContainsKey('Agent.Enabled')) {
                $null = $HarnessHost.AgentControl.SetEnabled($State, $Options['Agent.Enabled'], 'Options')
            }
            $State.Config = $Config
            if ($Options.ContainsKey('ContextPath')) {
                $State.Context.Path = $Config.ContextPath
            }
            foreach ($file in $IncludeFiles) {
                if (-not $State.Context.IncludeFiles.Contains($file)) {
                    $State.Context.IncludeFiles.Add($file)
                }
            }
            if ($IncludeDiff) {
                $State.Context.IncludeDiff = $true
            }
            if ($selectedMode) {
                $null = $HarnessHost.AgentControl.SelectMode($State, $selectedMode, $selection.Source)
            }
            $result = if ($effectivePrompt -match '^/extend(?:\s|$)') {
                $HarnessHost.Commands.Invoke($effectivePrompt, $State, $null)
            }
            elseif ($State.Config.'Agent.Enabled') {
                $HarnessHost.SendAgent($effectivePrompt, $State, $OnToken, $CancellationToken)
            }
            else {
                $HarnessHost.Send($effectivePrompt, $State, $OnToken, $CancellationToken)
            }
            if (-not $PSBoundParameters.ContainsKey('PassThru') -or $PassThru) {
                $result
            }
        }
        catch {
            Invoke-HarnessPublicError $PSCmdlet $_
        }
        finally {
            if ($selectedMode -ceq 'Auto' -and $State -and $HarnessHost) {
                $HarnessHost.AgentControl.Revoke($State)
            }
        }
    }
}
