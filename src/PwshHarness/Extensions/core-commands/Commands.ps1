function Add-CoreCommandRegistration {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Handler,
        [Parameter(Mandatory)][string]$Description,
        [string]$Usage = '',
        [scriptblock]$Completer = $null
    )
    $supportsCompleter = $false
    if ($Completer) {
        $addMethod = $script:Harness.Commands.PSObject.Methods['Add']
        if ($addMethod -and $addMethod.PSObject.Properties['Script'] -and $addMethod.Script -and $addMethod.Script.Ast -and $addMethod.Script.Ast.ParamBlock) {
            $parameters = $addMethod.Script.Ast.ParamBlock.Parameters
            if ($parameters.Count -ge 5 -and ($parameters[4].Name.VariablePath.UserPath -ceq 'Completer' -or $parameters[4].StaticType -eq [scriptblock])) {
                $supportsCompleter = $true
            }
        }
        elseif ($script:Harness.Commands.PSObject.Methods['Complete']) {
            $supportsCompleter = $true
        }
    }
    if ($supportsCompleter) {
        $script:Harness.Commands.Add($Name, $Handler, $Description, $Usage, $Completer)
    }
    elseif ($Usage) {
        $script:Harness.Commands.Add($Name, $Handler, $Description, $Usage)
    }
    else {
        $script:Harness.Commands.Add($Name, $Handler, $Description)
    }
}
function Initialize-CoreCommandCommand {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'c', Justification = 'Callback scriptblock signature fixed by its invoker.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'State', Justification = 'Completer callback signature fixed by its invoker.')]
    [CmdletBinding()]
    param()
    $script:Harness.Commands.Add('help', {
            param($c)
            ($script:Harness.Commands.List() | Where-Object Name -NE exit | ForEach-Object { "/$($_.Name) — $($_.Description)" }) -join "`n"
        }, 'List commands. PgUp/PgDn scroll; F5 review and approve; F10 discard; F12 logs; Ctrl+C cancels.')
    $modelCompleter = {
        param($Arguments, $State)
        $prefix = [string]$Arguments
        $candidates = [Collections.Generic.List[string]]::new()
        if ($State -and $State.Config) {
            foreach ($key in @('Model', 'Agent.ExploreModel', 'Agent.FallbackModel', 'Agent.StallModel')) {
                if ($State.Config.ContainsKey($key) -and $State.Config[$key]) {
                    $value = [string]$State.Config[$key]
                    if (-not $candidates.Contains($value)) {
                        $candidates.Add($value)
                    }
                }
            }
        }
        @($candidates | Where-Object { -not $prefix -or $_.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) } | Sort-Object -Unique)
    }
    Add-CoreCommandRegistration -Name 'model' -Handler {
        param($c) if ($c.Arguments) {
            $c.State.Settings.Set('Model', $c.Arguments)
        }
        "Model: $($c.State.Config.Model)"
    } -Description 'Get/set model id.' -Usage '/model [id]' -Completer $modelCompleter
    $providerCompleter = {
        param($Arguments, $State)
        $prefix = [string]$Arguments
        @($script:Harness.Providers.List() | ForEach-Object { $_.Name } | Where-Object { -not $prefix -or $_.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) } | Sort-Object -Unique)
    }
    Add-CoreCommandRegistration -Name 'provider' -Handler {
        param($c)
        if ($c.Arguments) {
            if (-not $script:Harness.Providers.Contains($c.Arguments)) {
                throw 'Unknown provider.'
            }
            $c.State.Settings.Set('Provider', $c.Arguments)
        }
        "Provider: $($c.State.Config.Provider)"
    } -Description 'Get/set provider.' -Usage '/provider [name]' -Completer $providerCompleter
    $script:Harness.Commands.Add('system', {
            param($c) if ($c.Arguments) {
                $c.State.Settings.Set('SystemPrompt', $c.Arguments)
            }
            $c.State.Config.SystemPrompt
        }, 'Get/set system prompt.')
    $script:Harness.Commands.Add('temp', {
            param($c)
            if ($c.Arguments) {
                $value = [double]::Parse($c.Arguments, [Globalization.CultureInfo]::InvariantCulture)
                $c.State.Settings.Set('Temperature', $value)
            }
            "Temperature: $($c.State.Config.Temperature)"
        }, 'Get/set temperature (0–2).')
    $script:Harness.Commands.Add('clear', {
            param($c)
            if ($c.State.Busy) {
                throw 'Cannot clear the conversation while an operation is running. Cancel it and wait for it to finish.'
            }
            $script:Harness.Events.Publish('ext.core-commands.ConversationReset', @{ SessionId = $c.State.SessionId })
            $c.State.Transcript.Clear()
            $c.State.History.Clear()
            $c.State.LastPrompt = ''
            $c.State.LastResult = $null
            'Conversation cleared (saved session log retained).'
        }, 'Clear current conversation context.')
    $script:Harness.Commands.Add('image', {
            param($c)
            if ($c.UserInitiated -cne $true) {
                throw 'Images attach only from typed input.'
            }
            $pending = $c.State.Context.Images
            if ($c.Arguments -ceq 'clear') {
                $count = $pending.Count
                $pending.Clear()
                $c.State.Context.OmitImages = $true
                return "Dropped $count pending image(s); images already in the conversation are omitted from later requests."
            }
            $root = [IO.Path]::GetFullPath([string]$c.State.Context.Path)
            $root = [IO.File]::Exists($root) ? [IO.Path]::GetDirectoryName($root) : $root
            foreach ($match in [regex]::Matches($c.Arguments, '"(?<path>[^"]+)"|(?<path>\S+)')) {
                $path = $match.Groups['path'].Value -replace '^~(?=$|[\\/])', $HOME
                $full = [IO.Path]::GetFullPath($path, $root)
                $relative = [IO.Path]::GetRelativePath($root, $full)
                # A relative path stays inside the workspace; an absolute or ~ path may name a screenshot anywhere.
                if (-not [IO.Path]::IsPathRooted($path) -and ($relative -eq '..' -or $relative.StartsWith('..' + [IO.Path]::DirectorySeparatorChar) -or [IO.Path]::IsPathRooted($relative))) {
                    throw "$path is outside the workspace; give an absolute path to attach an image from elsewhere."
                }
                if (@($pending | Where-Object { $_.Path -eq $full }).Count) {
                    continue
                }
                if ($pending.Count -ge 8) {
                    throw 'A prompt carries at most 8 images.'
                }
                $pending.Add(@{ Path = $full; Image = (Read-HarnessImageFile -Path $full).Image })
            }
            if (-not $pending.Count) {
                return 'No images attached. Use /image <path> [more paths]; absolute paths may be outside the workspace.'
            }
            'Attached to the next prompt: ' + (@($pending | ForEach-Object { Get-HarnessImageLabel $_.Image }) -join ' ')
        }, 'Attach PNG, JPEG, WebP or GIF images (5 MiB each, 8 per prompt) to the next prompt; /image clear drops them and omits earlier images.', '/image <path> [more paths] | clear')
    $script:Harness.Commands.Add('rewind', {
            param($c)
            if ($c.State.Busy) {
                throw 'Cannot rewind the conversation while an operation is running. Cancel it and wait for it to finish.'
            }
            # Prompts are user records other than steering notes, which belong to their run's exchange.
            $prompts = @(for ($i = 0; $i -lt $c.State.Transcript.Count; $i++) {
                    $record = $c.State.Transcript[$i]
                    $metadata = $record.PSObject.Properties['Metadata'] ? $record.Metadata : $null
                    if ($record.Role -ceq 'user' -and -not ($metadata -and ($metadata -is [Collections.IDictionary] ? $metadata['Steering'] : ($metadata.PSObject.Properties['Steering'] -and $metadata.Steering)))) {
                        $i
                    }
                })
            if (-not $c.Arguments) {
                if (-not $prompts.Count) {
                    return 'The conversation has no prompts to rewind.'
                }
                $lines = for ($n = 1; $n -le [Math]::Min(10, $prompts.Count); $n++) {
                    $text = ((ConvertTo-HarnessSafeText ([string]$c.State.Transcript[$prompts[$prompts.Count - $n]].Text)) -replace '\s+', ' ').Trim()
                    "$n. $($text.Length -gt 60 ? $text.Substring(0, 59) + '…' : $text)"
                }
                return ((@('Prompts, newest first; /rewind N removes prompt N and everything after it from the conversation.') + $lines) -join "`n")
            }
            if ($c.Arguments -cnotmatch '\A[1-9][0-9]{0,3}\z' -or [int]$c.Arguments -gt $prompts.Count) {
                throw "Use /rewind to list prompts, or /rewind N with N from 1 to $($prompts.Count)."
            }
            $index = $prompts[$prompts.Count - [int]$c.Arguments]
            # As /clear does, discard pending work and agent authority tied to the conversation.
            $script:Harness.Events.Publish('ext.core-commands.ConversationReset', @{ SessionId = $c.State.SessionId })
            $removed = $c.State.Transcript.Count - $index
            $c.State.Transcript.RemoveRange($index, $removed)
            $previous = @($prompts.Where({ $_ -lt $index }, 'Last'))
            $c.State.LastPrompt = $previous.Count ? [string]$c.State.Transcript[$previous[0]].Text : ''
            $c.State.LastResult = $null
            "Conversation rewound: $removed records removed (saved session log retained). File changes are not reverted; /undo list shows agent runs to undo."
        }, 'List recent prompts, or remove prompt N and everything after it from the conversation: /rewind [N].')
    $script:Harness.Commands.Add('tokens', {
            param($c)
            $last = if ($c.State.LastResult) {
                $c.State.LastResult.Usage
            }
            else {
                $null
            }
            $budget = if ($c.State.LastResult -and $c.State.LastResult.PSObject.Properties['InputBudget']) {
                $c.State.LastResult.InputBudget
            }
            else {
                $null
            }
            [pscustomobject]@{ LastTurn = $last; Session = $c.State.Usage; InputBudget = $budget } | ConvertTo-Json -Depth 6
        }, 'Show actual input/output, cached/reasoning counters and session totals.')
    $script:Harness.Commands.Add('history', {
            param($c) ($c.State.Transcript |
                    ForEach-Object {
                        "[$($_.Role)] $($_.Text)"
                    }) -join "`n"
        }, 'Show transcript.')
    $script:Harness.Commands.Add('logs', {
            param($c)
            $location = if ($c.State.Persist) {
                'Session log: ' + (Join-Path $c.State.Config.SessionDirectory ($c.State.SessionId + '.jsonl'))
            }
            else {
                'Session log: memory only (persistence disabled).'
            }
            $entries = @($c.State.Transcript | Where-Object Role -In @('approval', 'patch', 'patch-rollback', 'run', 'request-failure', 'notice', 'agent-stop') | Select-Object -Last 20)
            $location + "`n" + $(if ($entries.Count) {
                    ($entries | ForEach-Object { "[$($_.Time)] [$($_.Role)] $($_.Text)" + $(if ($_.Metadata -and (($_.Metadata -is [Collections.IDictionary] -and $_.Metadata.Keys -contains 'Detail') -or $_.Metadata.PSObject.Properties['Detail'])) {
                                "`n" + $_.Metadata.Detail
                            }) }) -join "`n`n"
                }
                else {
                    'No operations logged yet.'
                })
        }, 'Show the session log location and the latest approvals, file changes and command output.')
    $script:Harness.Commands.Add('save', {
            param($c) if (-not $c.Arguments) {
                throw 'Usage: /save path.ps1'
            }
            Invoke-CoreCommandAction save $c
        }, 'Save generated block: /save [block-number] path.ps1.')
    $script:Harness.Commands.Add('blocks', {
            param($c)
            if (-not $c.State.LastResult -or -not $c.State.LastResult.CodeBlocks.Count) {
                throw 'There is no generated block. Ask for a fenced powershell block.'
            }
            $number = 0
            ($c.State.LastResult.CodeBlocks | ForEach-Object {
                $number++
                "Block $number`n$($_.Code)"
            }) -join "`n`n"
        }, 'List generated code blocks with one-based numbers.')
    $script:Harness.Commands.Add('apply', {
            param($c)
            if (-not $c.Arguments) {
                throw 'Usage: /apply [block-number] path.ps1'
            }
            if ($c.Arguments -ieq 'all') {
                return Invoke-CoreCommandAction apply-all $c
            }
            Invoke-CoreCommandAction apply $c
        }, 'Preview full-file replacement and require APPLY: /apply [block-number] path.ps1.')
    $script:Harness.Commands.Add('exec', {
            param($c)
            if (-not $c.Arguments) {
                throw 'Usage: /exec PowerShell command'
            }
            Invoke-CoreCommandAction run $c -Block (New-HarnessCodeBlock -Code $c.Arguments)
        }, 'Preview and run an explicitly entered PowerShell command after RUN confirmation.')
    $script:Harness.Commands.Add('copy', { param($c) Invoke-CoreCommandAction copy $c }, 'Copy primary block (Windows).')
    $script:Harness.Commands.Add('validate', {
            param($c)
            $validation = $script:Harness.TestCode($c.State.LastResult.CodeBlocks[0], $c.State.Config)
            $c.State.LastResult.Validation = @($validation)
            $validation | ConvertTo-Json -Depth 10
        }, 'Parse, analyze, and inspect risk patterns.')
    $script:Harness.Commands.Add('run', {
            param($c)
            if ($c.Arguments -match '^--block\s+(?<index>\d+)\s*$') {
                $index = [int]$Matches.index
                $block = @($c.State.LastResult.CodeBlocks | Where-Object Index -EQ $index)
                if ($block.Count -ne 1) {
                    throw 'The selected generated block does not exist.'
                }
                return $script:Harness.Actions.Invoke('run', $c.State, $block[0], '', $c.Confirm)
            }
            if ($c.Arguments -and $c.Arguments -notmatch '^[1-9][0-9]*$') {
                throw 'Usage: /run [block-number | --block N]'
            }
            Invoke-CoreCommandAction run $c
        }, 'Run primary block after explicit RUN confirmation.')
    $script:Harness.Commands.Add('whatif', {
            param($c) Invoke-CoreCommandAction whatif $c
        }, 'Confirm and run with -WhatIf if script supports it: /whatif [block-number].')
    $script:Harness.Commands.Add('export', {
            param($c)
            if (-not $c.Arguments) {
                throw 'Usage: /export [--format <format>] <path>'
            }
            $format = 'markdown'
            $targetPath = $c.Arguments
            if ($targetPath -match '^(?i)--format(?:=|\s+)(?<fmt>\S+)\s+(?<path>[\s\S]+)$') {
                $format = $Matches.fmt.Trim('"', "'")
                $targetPath = $Matches.path.Trim()
            }
            elseif ($targetPath -match '^(?i)--format(?:=|\s|$)') {
                throw 'Usage: /export [--format <format>] <path>'
            }
            $targetPath = $targetPath.Trim('"', "'")
            if (-not $targetPath) {
                throw 'Usage: /export [--format <format>] <path>'
            }
            Export-CoreCommandTranscript -State $c.State -Path $targetPath -Format $format
        }, 'Export transcript (Markdown default; --format delegates to Exporter adapters): /export [--format <format>] <path>.', '/export [--format <format>] <path>')
    $script:Harness.Commands.Add('retry', {
            param($c) if (-not $c.State.LastPrompt) {
                throw 'No prior prompt.'
            }
            [pscustomobject]@{
                Action = 'Send'
                Prompt = $c.State.LastPrompt
            }
        }, 'Send last prompt again.')
    $configCompleter = {
        param($Arguments, $State)
        $text = [string]$Arguments
        if ($text -match '^(?<action>get|set)\s+(?<prefix>\S*)$') {
            $action = $Matches.action
            $prefix = $Matches.prefix
            return @($script:Harness.ConfigService.Describe() | ForEach-Object { $_.Name } |
                    Where-Object { -not $prefix -or $_.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) } |
                    Sort-Object | ForEach-Object { "$action $_" })
        }
        if ($text -notmatch '\s') {
            return @('get', 'schema', 'set' | Where-Object { -not $text -or $_.StartsWith($text, [StringComparison]::OrdinalIgnoreCase) })
        }
        @()
    }
    Add-CoreCommandRegistration -Name 'config' -Handler {
        param($c) Invoke-CoreCommandConfigCommand $c
    } -Description 'Show config; /config schema; /config get Name; /config set Name JSON-value (session only). Persist with config.json or Set-PwshHarnessConfig.' -Usage '/config [schema | get Name | set Name JSON-value]' -Completer $configCompleter
    $script:Harness.Commands.Add('extensions', {
            param($c) $script:Harness.GetExtensionInfo() | Format-Table Name, Source, Generation, State -AutoSize | Out-String
        }, 'List extensions with source, generation and state.')
    foreach ($name in @('quit', 'exit')) {
        $script:Harness.Commands.Add($name, { param($c) [pscustomobject]@{
                    Action = 'Quit'
                    Text   = 'Goodbye.'
                } }, ($name -ceq 'exit' ? 'Quit pwsh-harness (alias of /quit).' : 'Quit pwsh-harness (/exit).'))
    }
    $resumeCompleter = {
        param($Arguments, $State)
        $prefix = [string]$Arguments
        $candidates = [Collections.Generic.List[string]]::new()
        $candidates.Add('last')
        if ($State -and $State.Config) {
            foreach ($item in @(Get-CoreCommandSession -Config $State.Config | Sort-Object LastWriteTime, BaseName -Descending | Select-Object -First 20)) {
                if ($item.BaseName -and -not $candidates.Contains($item.BaseName)) {
                    $candidates.Add($item.BaseName)
                }
            }
        }
        @($candidates | Where-Object { -not $prefix -or $_.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
    }
    Add-CoreCommandRegistration -Name 'resume' -Handler {
        param($c)
        if (-not $c.Arguments) {
            $sessions = @(Get-CoreCommandSession -Config $c.State.Config | Sort-Object LastWriteTime, BaseName -Descending)
            if (-not $sessions.Count) {
                return 'No saved sessions.'
            }
            $number = 0
            return ((@('Saved sessions, newest first; /resume N, /resume last, or /resume session-id:') + @($sessions | ForEach-Object { $number++; "$number. $($_.BaseName)  $($_.LastWriteTime)" })) -join "`n")
        }
        if ($c.State.Busy) {
            throw 'Cannot resume another conversation while an operation is running. Cancel it and wait for it to finish.'
        }
        $sessions = @(Get-CoreCommandSession -Config $c.State.Config | Sort-Object LastWriteTime, BaseName -Descending)
        if (-not @($sessions | Where-Object BaseName -CEQ $c.Arguments).Count) {
            if ($c.Arguments -ceq 'last' -and $sessions.Count) {
                $c.Arguments = $sessions[0].BaseName
            }
            elseif ($c.Arguments -cmatch '\A[1-9][0-9]{0,5}\z' -and [int]$c.Arguments -le $sessions.Count) {
                $c.Arguments = $sessions[[int]$c.Arguments - 1].BaseName
            }
        }
        $entries = @(Get-CoreCommandSession -Id $c.Arguments -Config $c.State.Config)
        $script:Harness.Events.Publish('ext.core-commands.ConversationReset', @{ SessionId = $c.State.SessionId })
        $c.State.Transcript.Clear()
        $c.State.History.Clear()
        $c.State.LastPrompt = ''
        foreach ($entry in $entries) {
            $c.State.Transcript.Add($entry)
            if ($entry.Role -eq 'user') {
                $c.State.History.Add($entry.Text)
                $c.State.LastPrompt = $entry.Text
            }
        }
        $c.State.SessionId = $c.Arguments
        $c.State.LastResult = $null
        $last = $entries | Where-Object Role -EQ assistant | Select-Object -Last 1
        if ($last) {
            $c.State.LastResult = $script:Harness.RestoreResult($last.Text, $c.State.Config, $c.State, $last.Metadata)
        }
        $script:Harness.Events.Publish('ext.core-commands.ConversationRestored', @{ SessionId = $c.State.SessionId })
        "Resumed $($c.Arguments)."
    } -Description 'List numbered sessions or /resume N|last|session-id.' -Usage '/resume [N | last | session-id]' -Completer $resumeCompleter
}
function Invoke-CoreCommandConfigCommand {
    [CmdletBinding()]
    param($Context)
    if ($Context.Arguments -ceq 'schema') {
        return @($script:Harness.ConfigService.Describe()) | ConvertTo-Json -Depth 10
    }
    if (-not $Context.Arguments) {
        return $Context.State.Config | ConvertTo-Json -Depth 10
    }
    if ($Context.Arguments -notmatch '^(?<action>get|set)\s+(?<name>\S+)(?:\s+(?<value>[\s\S]+))?$') {
        throw 'Use /config get Name or /config set Name JSON-value.'
    }
    $action = $Matches.action; $name = $Matches.name
    $text = if ($Matches.ContainsKey('value')) {
        $Matches.value
    }
    else {
        ''
    }
    if (Test-HarnessSecretName $name) {
        throw 'API secrets must not be passed in config.'
    }
    if ($action -eq 'get') {
        if ($text -or -not $Context.State.Config.ContainsKey($name)) {
            throw 'Use /config get with one existing setting name.'
        }
        return @{ Name = $name; Value = $Context.State.Config[$name] } | ConvertTo-Json -Depth 10
    }
    if ($Context.State.Busy) {
        throw 'Wait for the active operation to finish before changing settings.'
    }
    if (-not $text) {
        throw 'Use /config set Name JSON-value.'
    }
    try {
        $value = ConvertFrom-Json -InputObject $text -AsHashtable -NoEnumerate -Depth 30 -ErrorAction Stop
    }
    catch {
        throw 'The setting value must be valid JSON: a number, true/false, a quoted string, an array or an object.'
    }
    $Context.State.Settings.Set($name, $value)
    "Session setting updated: $name. Persist with config.json or Set-PwshHarnessConfig."
}


function Invoke-CoreCommandAction {
    [CmdletBinding()]
    param([string]$Name, $Context, $Block = $null)
    $arguments = if ($Block -and $Name -eq 'run') {
        ''
    }
    else {
        $Context.Arguments
    }
    if (-not $Block) {
        if (-not $Context.State.LastResult -or -not $Context.State.LastResult.CodeBlocks.Count) {
            throw 'There is no generated block. Ask for a fenced powershell block.'
        }
        $number = 1
        if ($Name -in @('run', 'whatif') -and $arguments) {
            if ($arguments -notmatch '^[1-9][0-9]*$' -or -not [int]::TryParse($arguments, [ref]$number)) {
                throw "Usage: /$Name [block-number]"
            }
            $arguments = ''
        }
        elseif ($Name -in @('save', 'apply') -and $arguments -match '^(?<number>[1-9][0-9]*)\s+(?<path>.+)$') {
            if (-not [int]::TryParse($Matches.number, [ref]$number)) {
                throw 'Block number is too large.'
            }
            $arguments = $Matches.path
        }
        if ($number -gt $Context.State.LastResult.CodeBlocks.Count) {
            throw "There is no block $number. Use /blocks."
        }
        $Block = $Context.State.LastResult.CodeBlocks[$number - 1]
    }
    $script:Harness.Actions.Invoke($Name, $Context.State, $Block, $arguments.Trim('"', "'"), $Context.Confirm)
}

function Get-CoreCommandSession {
    [CmdletBinding()]
    param($Id, [Collections.IDictionary]$Config)
    $script:Harness.GetSession($Config, $Id)
}
function Export-CoreCommandTranscript {
    [OutputType([string])]
    [CmdletBinding(SupportsShouldProcess)]
    param([object]$State, [Parameter(Mandatory)][string]$Path, [string]$Format = 'markdown')
    $resolved = Resolve-HarnessFileSystemPath -Path $Path -Purpose 'transcript export'
    $normalizedFormat = $Format.Trim().ToLowerInvariant()
    $content = $null
    if ($normalizedFormat -in @('markdown', 'md')) {
        $markdown = [Text.StringBuilder]::new()
        $null = $markdown.AppendLine("# PowerShell harness session $($State.SessionId)")
        foreach ($entry in $State.Transcript) {
            $null = $markdown.AppendLine("`n## $($entry.Role) — $($entry.Time)`n")
            $null = $markdown.AppendLine($entry.Text)
        }
        $content = $markdown.ToString()
    }
    else {
        if ($script:Harness.PSObject.Properties['PlatformAdapters']) {
            $matchedName = $null
            foreach ($adapter in @($script:Harness.PlatformAdapters.List('Exporter'))) {
                $adapterFormat = if ($adapter -is [Collections.IDictionary]) {
                    (@($adapter.Keys) -contains 'Format') ? [string]$adapter['Format'] : ''
                }
                elseif ($null -ne $adapter -and $adapter.PSObject.Properties['Format']) {
                    [string]$adapter.Format
                }
                else {
                    ''
                }
                $adapterName = if ($adapter -is [Collections.IDictionary]) {
                    (@($adapter.Keys) -contains 'Name') ? [string]$adapter['Name'] : ''
                }
                elseif ($null -ne $adapter -and $adapter.PSObject.Properties['Name']) {
                    [string]$adapter.Name
                }
                else {
                    ''
                }
                if ($adapterName -and ($adapterFormat -ieq $normalizedFormat -or $adapterName -ieq $normalizedFormat)) {
                    $matchedName = $adapterName
                    break
                }
            }
            if ($matchedName) {
                $snapshot = [pscustomobject]@{
                    SessionId  = $State.SessionId
                    Transcript = @($State.Transcript)
                    Usage      = $State.Usage
                    Config     = $State.Config
                }
                $exported = $script:Harness.PlatformAdapters.Invoke('Exporter', $matchedName, 'Export', @($snapshot, @{ Format = $normalizedFormat; Path = $resolved }))
                if ($exported -is [array] -and $exported.Count -eq 1) {
                    $exported = $exported[0]
                }
                if ($exported -isnot [string]) {
                    throw "Exporter '$matchedName' did not return string content for format '$normalizedFormat'."
                }
                $content = $exported
            }
        }
        if ($null -eq $content) {
            throw "Unsupported export format '$Format'. Install an Exporter plug-in for '$Format' or omit --format for Markdown."
        }
    }
    if ($PSCmdlet.ShouldProcess($Path, "Export $normalizedFormat transcript")) {
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes($content)
        Write-HarnessAtomicFile -Path $resolved -Bytes $bytes
    }
    "Exported transcript to $Path"
}
