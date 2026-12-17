#Requires -Version 7.6
function Resolve-HarnessWorkspacePath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    Resolve-HarnessFileSystemPath -Path $Path -Purpose workspace
}
function Invoke-HarnessPublicError {
    [CmdletBinding()]
    param([Management.Automation.PSCmdlet]$Command, [Management.Automation.ErrorRecord]$Record)
    $exception = $Record.Exception
    # Script-method and reflection wrappers add implementation details, not actionable context.
    while ($exception.InnerException -and ($exception -is [Management.Automation.MethodInvocationException] -or
            $exception -is [Reflection.TargetInvocationException])) {
        $exception = $exception.InnerException
    }
    if ($exception -eq $Record.Exception) {
        $Command.ThrowTerminatingError($Record)
    }
    # RuntimeException carries its own ErrorRecord; detach it so PowerShell does not
    # reintroduce the original method wrapper when throwing the copied record.
    $actionable = [Exception]::new($exception.Message)
    foreach ($name in @('UserMessage', 'RetryInput', 'ExitCode', 'FailureCode')) {
        if ($exception.Data.Contains($name)) {
            $actionable.Data[$name] = $exception.Data[$name]
        }
    }
    # ErrorRecord's copy constructor retains the old Exception. Construct a replacement
    # with the same ID/category/target; ThrowTerminatingError supplies the public invocation.
    $clean = [Management.Automation.ErrorRecord]::new($actionable, $Record.FullyQualifiedErrorId,
        $Record.CategoryInfo.Category, $Record.TargetObject)
    if ($Record.ErrorDetails) {
        $clean.ErrorDetails = [Management.Automation.ErrorDetails]::new($exception.Message)
        $clean.ErrorDetails.RecommendedAction = $Record.ErrorDetails.RecommendedAction
    }
    $Command.ThrowTerminatingError($clean)
}
function Read-HarnessRedirectedStdin {
    [CmdletBinding()]
    [OutputType([string])]
    param([ValidateRange(1, 16777216)][int]$MaxBytes = 262144)
    if (-not [Console]::IsInputRedirected) {
        return ''
    }
    $reader = [Console]::In
    $builder = [Text.StringBuilder]::new()
    $buffer = [char[]]::new(4096)
    $utf8 = [Text.UTF8Encoding]::new($false)
    $totalBytes = 0
    $truncated = $false
    while (($read = $reader.Read($buffer, 0, $buffer.Length)) -gt 0) {
        $chunkBytes = $utf8.GetByteCount($buffer, 0, $read)
        if ($totalBytes + $chunkBytes -le $MaxBytes) {
            $null = $builder.Append($buffer, 0, $read)
            $totalBytes += $chunkBytes
            continue
        }
        $remaining = $MaxBytes - $totalBytes
        if ($remaining -gt 0) {
            $end = 0
            while ($end -lt $read) {
                $step = ([char]::IsHighSurrogate($buffer[$end]) -and ($end + 1) -lt $read -and [char]::IsLowSurrogate($buffer[$end + 1])) ? 2 : 1
                $charBytes = $utf8.GetByteCount($buffer, $end, $step)
                if ($charBytes -gt $remaining) {
                    break
                }
                $remaining -= $charBytes
                $totalBytes += $charBytes
                $end += $step
            }
            if ($end -gt 0) {
                $null = $builder.Append($buffer, 0, $end)
            }
        }
        $truncated = $true
        break
    }
    $text = $builder.ToString()
    if ($truncated) {
        return ($text + "`n[stdin truncated at $MaxBytes bytes]")
    }
    $text
}
function Format-HarnessStdinPrompt {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowEmptyString()][string]$Prompt = '',
        [AllowEmptyString()][string]$StdinText = '',
        [ValidateRange(1, 16777216)][int]$MaxBytes = 262144,
        [switch]$Truncated
    )
    if ([string]::IsNullOrEmpty($StdinText)) {
        return $Prompt
    }
    $excerpt = Get-HarnessTextExcerpt -Text $StdinText -MaxBytes $MaxBytes
    $bounded = $excerpt.Text
    if (($excerpt.Truncated -or $Truncated) -and -not $bounded.EndsWith("[stdin truncated at $MaxBytes bytes]", [StringComparison]::Ordinal)) {
        $bounded += "`n[stdin truncated at $MaxBytes bytes]"
    }
    if ([string]::IsNullOrWhiteSpace($Prompt)) {
        return $bounded
    }
    "$Prompt`n`n<STDIN>`n$bounded`n</STDIN>"
}
function New-HarnessHeadlessEnvelope {
    [CmdletBinding()]
    [OutputType([Collections.Specialized.OrderedDictionary])]
    param(
        [object]$SessionId,
        [AllowEmptyString()][string]$Text = '',
        [object]$Failure = $null,
        [object]$Usage = $null,
        [object]$Model = $null,
        [object]$Provider = $null,
        [object]$AgentSummary = $null,
        [object[]]$CodeBlocks = @(),
        [object[]]$Diagnostics = @()
    )
    [ordered]@{
        SessionId    = $SessionId
        Text         = $Text
        Failure      = $Failure
        Usage        = $Usage
        Model        = $Model
        Provider     = $Provider
        AgentSummary = $AgentSummary
        CodeBlocks   = @($CodeBlocks)
        Diagnostics  = @($Diagnostics)
    }
}
function Get-HarnessCliHelpText {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    @'
Usage: pwsh-harness [options]

Options:
  -Prompt <text>              Run one headless prompt (reads redirected stdin up to 256 KiB as <STDIN>).
  -OutputFormat <fmt>         Headless output format: Text (default), Json, or StreamJson (NDJSON).
  -PassThru                   Return the HarnessTurnResult object (requires -Prompt).
  -Provider <name>            Provider name (e.g. OpenAICompatible, GoogleGemini, Mock).
  -Model <id>                 Model identifier.
  -BaseUrl <url>              Gateway base URL.
  -Behavior <mode>            Response behavior: auto, code, or chat.
  -ApiKey <SecureString>      Session API key (SecureString only).
  -Path <dir>                 Workspace directory path.
  -IncludeFiles <paths[]>     Files or globs to include in context.
  -IncludeDiff                Include local Git diff in context.
  -Agent                      Enable or disable bounded agent mode.
  -Autonomy <mode>            Approve, Auto, or ReadOnly.
  -MaxSteps <1..256>          Maximum agent model steps (Agent.MaxSteps).
  -TimeoutSeconds <1..86400>  Request and agent run timeout in seconds.
  -SystemPrompt <text>        Override system prompt.
  -AllowedTools <names[]>     Restrict allowed agent tool names.
  -OptionalExtensions <ids[]> Load optional plug-in extensions by name.
  -Resume <id|last|N>         Resume a saved session.
  -NoPersist                  Do not write session journal to disk.
  -NoTui                      Use line-oriented interactive mode instead of TUI.
  -SaveConfig                 Save non-secret settings (and API key privately).
  -Configure                  Configure and save settings without starting a session.
  -Options <hashtable|json>   Additional settings hashtable or JSON object string.
  -Version                    Print module version and exit.
  -Help                       Print this help text and exit.

Exit codes:
  0    Success
  1    Run failure
  2    Usage or configuration error
  130  Cancelled

Examples:
  git diff | pwsh-harness -Prompt "Review this diff"
  pwsh-harness -Prompt "Summarize README" -OutputFormat Json -NoPersist
  pwsh-harness -Prompt "Inspect files" -OutputFormat StreamJson -Autonomy ReadOnly
'@
}
function Get-HarnessRecordValue {
    [CmdletBinding()]
    param([object]$Record, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $Record) {
        return $null
    }
    if ($Record -is [Collections.IDictionary]) {
        foreach ($key in $Record.Keys) {
            if ($key -ceq $Name) {
                return $Record[$key]
            }
        }
        return $null
    }
    if ($Record.PSObject.Properties[$Name]) {
        return $Record.$Name
    }
    $null
}
function Invoke-HarnessHeadless {
    <#
    .SYNOPSIS
    Run one prompt for a script or shell: the answer on stdout, diagnostics on stderr, failure as a terminating error.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Arguments,
        [ValidateSet('Text', 'Json', 'StreamJson')][string]$OutputFormat = 'Text',
        [switch]$PassThru
    )
    $outcome = @{ Result = $null }
    $cause = $null
    $streamJson = $OutputFormat -ceq 'StreamJson' -and -not $PassThru
    $streamHost = ($streamJson -and $Arguments.ContainsKey('HarnessHost') -and $Arguments.HarnessHost -and $Arguments.HarnessHost.PSObject.Properties['Events']) ? $Arguments.HarnessHost : $null
    $streamSubName = 'headless-stream-' + [guid]::NewGuid().ToString('N')
    $streamEvents = @('TurnStarted', 'ChunkReceived', 'AgentRunStarted', 'AgentToolStarted', 'AgentToolCompleted', 'AgentRunStopped', 'TurnCompleted', 'Notice')
    $sessionId = ($Arguments.ContainsKey('State') -and $Arguments.State -and $Arguments.State.PSObject.Properties['SessionId']) ? $Arguments.State.SessionId : $null
    $subscribed = [Collections.Generic.List[string]]::new()
    try {
        if ($streamHost) {
            $getValue = ${function:Get-HarnessRecordValue}
            foreach ($eventName in $streamEvents) {
                $capturedEvent = $eventName
                $capturedSession = $sessionId
                $streamHost.Events.Subscribe($capturedEvent, $streamSubName, {
                        param($payload)
                        $payloadSession = & $getValue $payload 'SessionId'
                        if ($capturedSession -and $payloadSession -and $payloadSession -cne $capturedSession) {
                            return
                        }
                        $line = [ordered]@{
                            Type      = $capturedEvent
                            Timestamp = [datetime]::UtcNow.ToString('o')
                            SessionId = $payloadSession ? $payloadSession : $capturedSession
                            Data      = $payload
                        } | ConvertTo-Json -Depth 8 -Compress
                        [Console]::Out.WriteLine($line)
                        [Console]::Out.Flush()
                    }.GetNewClosure())
                $subscribed.Add($capturedEvent)
            }
        }
        Invoke-PwshHarness @Arguments *>&1 | ForEach-Object {
            if ($_ -is [HarnessTurnResult]) {
                $outcome.Result = $_
            }
            else {
                # Warning and information records default to stdout in pwsh; stream them to stderr immediately.
                [Console]::Error.WriteLine((ConvertTo-HarnessSafeText (($_ | Out-String).TrimEnd())))
                [Console]::Error.Flush()
            }
        }
    }
    catch {
        if ($PassThru) {
            throw
        }
        $cause = $_.Exception.GetBaseException()
    }
    finally {
        if ($streamHost -and -not $streamHost.IsDisposed) {
            foreach ($eventName in $subscribed) {
                try {
                    $streamHost.Events.Unsubscribe($eventName, $streamSubName)
                }
                catch {
                    # Host teardown may already have cleared event subscriptions.
                    Write-Verbose "StreamJson unsubscribe skipped for $eventName."
                }
            }
        }
    }
    $result = $outcome.Result
    if ($PassThru) {
        return $result
    }
    $agentSummary = ($result -and $result.PSObject.Properties['AgentSummary']) ? $result.AgentSummary : $null
    $stopReason = [string](Get-HarnessRecordValue -Record $agentSummary -Name 'StopReason')
    $resultFailure = ($result -and $result.PSObject.Properties['Failure']) ? $result.Failure : $null
    $reason = $cause ? ($cause -is [OperationCanceledException] ? 'Cancelled' : 'RequestFailed') : $stopReason
    $message = if ($cause) {
        ($cause.Data -and $cause.Data.Contains('UserMessage') -and $cause.Data['UserMessage']) ? [string]$cause.Data['UserMessage'] : $cause.Message
    }
    elseif ($resultFailure) {
        [string]$resultFailure.Message
    }
    $hint = $null
    if ($reason -ceq 'AwaitingApproval') {
        $reason = 'ApprovalRequired'
        $message = 'The run stopped because an operation awaits approval.'
        $hint = 'Headless runs cannot approve operations. Re-run with -Autonomy Auto to allow them without confirmation.'
    }
    $failed = [bool]($cause -or $resultFailure -or ($reason -and $reason -cne 'Complete'))
    $message = ConvertTo-HarnessSafeText (($message ? $message : "The run stopped: $reason.").Trim())
    $failure = $failed ? [ordered]@{ Code = $reason ? $reason : 'RequestFailed'; Message = $message } : $null
    $text = $result ? (ConvertTo-HarnessSafeText ([string]$result.Text)) : ''
    $agentUsage = Get-HarnessRecordValue -Record $agentSummary -Name 'Usage'
    $usage = $result ? ($result.Usage ?? $agentUsage) : $null
    $config = $Arguments.ContainsKey('Config') ? $Arguments.Config : $null
    $configModel = Get-HarnessRecordValue -Record $config -Name 'Model'
    $model = if ($result -and $result.Model) {
        [string]$result.Model
    }
    elseif ($configModel) {
        [string]$configModel
    }
    else {
        $null
    }
    $configProvider = Get-HarnessRecordValue -Record $config -Name 'Provider'
    $provider = if ($result -and $result.Provider) {
        [string]$result.Provider
    }
    elseif ($configProvider) {
        [string]$configProvider
    }
    else {
        $null
    }
    $codeBlocks = ($result -and $result.CodeBlocks) ? @($result.CodeBlocks) : @()
    $diagnostics = ($result -and $result.Diagnostics) ? @($result.Diagnostics) : @()
    if ($OutputFormat -ceq 'Json') {
        $envelope = New-HarnessHeadlessEnvelope -SessionId $sessionId -Text $text -Failure $failure -Usage $usage `
            -Model $model -Provider $provider -AgentSummary $agentSummary -CodeBlocks $codeBlocks -Diagnostics $diagnostics
        [Console]::Out.WriteLine(($envelope | ConvertTo-Json -Depth 8 -Compress))
        [Console]::Out.Flush()
    }
    elseif ($OutputFormat -ceq 'StreamJson') {
        $envelope = New-HarnessHeadlessEnvelope -SessionId $sessionId -Text $text -Failure $failure -Usage $usage `
            -Model $model -Provider $provider -AgentSummary $agentSummary -CodeBlocks $codeBlocks -Diagnostics $diagnostics
        $finalEvent = [ordered]@{
            Type      = 'result'
            Timestamp = [datetime]::UtcNow.ToString('o')
            SessionId = $sessionId
            Data      = $envelope
        }
        [Console]::Out.WriteLine(($finalEvent | ConvertTo-Json -Depth 8 -Compress))
        [Console]::Out.Flush()
    }
    elseif ($text) {
        [Console]::Out.WriteLine($text)
        [Console]::Out.Flush()
    }
    if ($failed) {
        $exitCode = $failure.Code -ceq 'Cancelled' ? 130 : 1
        $failureException = [InvalidOperationException]::new(((@($message, $hint) | Where-Object { $_ }) -join ' '))
        $failureException.Data['ExitCode'] = $exitCode
        $failureException.Data['FailureCode'] = $failure.Code
        $record = [Management.Automation.ErrorRecord]::new($failureException,
            'PwshHarness.HeadlessFailure', [Management.Automation.ErrorCategory]::OperationStopped, [pscustomobject]@{ ExitCode = $exitCode; Code = $failure.Code })
        throw $record
    }
}
function Test-HarnessInteractive {
    [CmdletBinding()]
    param()
    -not [Console]::IsInputRedirected -and
    -not @([Environment]::GetCommandLineArgs() | Where-Object { $_ -match '^-NonI(nteractive)?$' }).Count
}
function Read-HarnessConfigurationPrompt {
    [CmdletBinding()]
    param([string]$Message, [switch]$Secret)
    if ($Secret) {
        Read-Host -Prompt $Message -AsSecureString
    }
    else {
        Read-Host -Prompt $Message
    }
}
function Test-HarnessCredentialAvailable {
    [CmdletBinding()]
    param($HarnessHost, $Session, $Config)
    $key = $HarnessHost.Credentials.Get($Session)
    if ($key -and $key.Length -gt 0) {
        return $true
    }
    if ([Environment]::GetEnvironmentVariable($Config.ApiKeyEnvironment)) {
        return $true
    }
    if ($Config.SecretName -and (Get-Command Get-Secret -ErrorAction Ignore)) {
        try {
            # Probe without converting a SecureString. Resolve again at request time.
            $secret = Get-Secret -Name $Config.SecretName -ErrorAction Stop
            if (($secret -is [Security.SecureString] -and $secret.Length -gt 0) -or
                ($secret -is [string] -and $secret.Length -gt 0)) {
                return $true
            }
        }
        catch {
            # A saved origin-bound credential may still be available.
            $secret = $null
        }
    }
    $key = $HarnessHost.Credentials.GetSaved($Session, $Config)
    $key -and $key.Length -gt 0
}
function Assert-HarnessSavedOption {
    [CmdletBinding()]
    param($HarnessHost, [hashtable]$Options)
    $declared = $HarnessHost.GetRegistry().Settings
    foreach ($name in $Options.Keys) {
        if ($name -eq 'Autonomy' -and $Options[$name] -eq 'Auto') {
            throw 'Autonomy=Auto cannot be persisted; select it explicitly for each conversation.'
        }
        if ((Test-HarnessSecretName $name) -or
            $Options[$name] -is [Security.SecureString]) {
            throw 'Secret values must be supplied only through -ApiKey (SecureString), not -Options.'
        }
        if ($name -notin $declared) {
            throw "Cannot save undeclared setting '$name'."
        }
    }
}
function Save-HarnessConfiguration {
    [CmdletBinding()]
    param($HarnessHost, $Config, [hashtable]$Options, [Security.SecureString]$Key, [string]$ConfigPath, [switch]$KeepSessionKey)
    Assert-HarnessSavedOption $HarnessHost $Options
    $settings = @{}
    foreach ($name in @('Provider', 'Model', 'BaseUrl') + @($Options.Keys)) {
        $settings[$name] = $Config[$name]
    }
    $null = $HarnessHost.ConfigService.Resolve($settings, $ConfigPath)
    if ($Key -and $Key.Length) {
        $null = Get-HarnessCredentialOrigin $Config.BaseUrl
        Initialize-HarnessCredentialDirectory ([IO.Path]::GetDirectoryName($HarnessHost.ConfigService.GetPath($ConfigPath)))
    }
    $HarnessHost.ConfigService.Save($settings, $ConfigPath)
    if ($Key -and $Key.Length) {
        try {
            $HarnessHost.Credentials.Save($Config, $Key, $ConfigPath)
        }
        catch {
            if (-not $KeepSessionKey) {
                throw
            }
            # The key the user typed still works; a store this logon cannot use (DPAPI without a loaded profile) only
            # loses the save, so the session starts instead of exiting.
            Write-Warning (ConvertTo-HarnessSafeText "The API key was not saved and applies to this session only: $($_.Exception.GetBaseException().Message)")
        }
    }
}
function Initialize-HarnessConnection {
    [CmdletBinding()]
    param($HarnessHost, $Session, $Config, [Security.SecureString]$ApiKey, [bool]$Interactive, [switch]$SaveConfig, [string]$ConfigPath,
        [hashtable]$ConnectionParameters = @{}, [hashtable]$Options = @{})
    $offerSave = $false
    if ($SaveConfig) {
        Assert-HarnessSavedOption $HarnessHost $Options
    }
    $HarnessHost.Credentials.SetConfigPath($Session, $HarnessHost.ConfigService.GetPath($ConfigPath))
    $pending = @{ Key = $ApiKey; Prompted = $false }
    $prompt = ${function:Read-HarnessConfigurationPrompt}
    $hasCredential = ${function:Test-HarnessCredentialAvailable}
    $connection = [pscustomobject]@{ Config = $Config; Interactive = $Interactive }
    $connection | Add-Member NoteProperty Prompt ({
            param([string]$Text)
            & $prompt (ConvertTo-HarnessSafeText $Text -EscapeControls -MaxLength 1024)
        }.GetNewClosure())
    $connection | Add-Member NoteProperty HasCredential ({
            if ($pending.Key -and $pending.Key.Length) {
                return $true
            }
            & $hasCredential $HarnessHost $Session $Config
        }.GetNewClosure())
    $connection | Add-Member NoteProperty PromptCredential ({
            $key = & $prompt 'API key' -Secret
            if ($key -isnot [Security.SecureString]) {
                throw 'The API key prompt must return a SecureString.'
            }
            $pending.Key = $key; $pending.Prompted = $true
        }.GetNewClosure())
    $configured = $HarnessHost.Providers.Configure($Config.Provider, $connection)
    if ($configured.Error) {
        throw $configured.Error
    }
    $offerSave = $pending.Prompted -or @($configured.Value | Where-Object { $_.Prompted }).Count -gt 0
    if ($pending.Key) {
        $HarnessHost.Credentials.Set($Session, $pending.Key)
    }
    $save = $SaveConfig.IsPresent
    $keyToSave = $HarnessHost.Credentials.Get($Session)
    if (-not $save -and $Interactive) {
        $destination = $HarnessHost.ConfigService.GetPath($ConfigPath)
        if ($ConnectionParameters.Count) {
            $stored = if ([IO.File]::Exists($destination)) {
                [IO.File]::ReadAllText($destination) | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            }
            else {
                @{}
            }
            foreach ($name in $ConnectionParameters.Keys) {
                if (-not $stored.ContainsKey($name) -or $ConnectionParameters[$name] -cne $stored[$name]) {
                    $offerSave = $true
                }
            }
        }
        if ($offerSave) {
            $directory = [IO.Path]::GetDirectoryName($destination)
            $what = if ($keyToSave -and $keyToSave.Length) {
                'settings and API key'
            }
            else {
                'settings'
            }
            $answer = Read-HarnessConfigurationPrompt "Save $what to $directory`? [y/N]"
            $save = $answer -match '^(?i)y(es)?$'
        }
    }
    if ($save) {
        Save-HarnessConfiguration -HarnessHost $HarnessHost -Config $Config -Options $Options -Key $keyToSave -ConfigPath $ConfigPath -KeepSessionKey:(-not $SaveConfig)
    }
}
