#Requires -Version 7.6
# Hooks: the user's commands at session, prompt, tool and stop events, each a bounded `pwsh -NoProfile -Command` child
# with the event JSON on stdin. A hook may block (exit 2) or annotate (stdout or stderr); it never approves, raises
# authority, changes a call or result, or grants anything. Project hooks run only under a grant bound to their bytes.
$script:HooksEvents = @('SessionStart', 'UserPromptSubmit', 'PreToolUse', 'PostToolUse', 'Stop')
$script:HooksSessions = [Runtime.CompilerServices.ConditionalWeakTable[object, object]]::new()
$script:HooksGrantVersion = 0L
function Test-HooksDefinition {
    # '' for a valid { "<Event>": [ { "matcher", "command", "timeout" } ] } definition, otherwise the reason.
    [CmdletBinding()]
    [OutputType([string])]
    param($Definition)
    if ($Definition -isnot [Collections.IDictionary]) {
        return 'Hooks must be an object keyed by event name.'
    }
    foreach ($name in $Definition.Keys) {
        if ($name -cnotin $script:HooksEvents) {
            return "Unknown hook event '$name'; use $($script:HooksEvents -join ', ')."
        }
        if ($Definition[$name] -isnot [Collections.IList] -or $Definition[$name].Count -gt 32) {
            return "$name must be an array of at most 32 hooks."
        }
        foreach ($hook in $Definition[$name]) {
            if ($hook -isnot [Collections.IDictionary] -or @($hook.Keys | Where-Object { $_ -cnotin @('matcher', 'command', 'timeout') }).Count -or
                $hook['command'] -isnot [string] -or [string]::IsNullOrWhiteSpace($hook['command']) -or $hook['command'].Length -gt 8192) {
                return "Each $name hook is an object with a command of at most 8192 characters, and optional matcher and timeout."
            }
            if ($hook.Contains('matcher') -and ($name -cnotin @('PreToolUse', 'PostToolUse') -or $hook['matcher'] -isnot [string] -or $hook['matcher'].Length -gt 256)) {
                return 'Only PreToolUse and PostToolUse hooks take a matcher: a tool-name wildcard of at most 256 characters.'
            }
            if ($hook.Contains('timeout') -and (($hook['timeout'] -isnot [int] -and $hook['timeout'] -isnot [long]) -or $hook['timeout'] -lt 1 -or $hook['timeout'] -gt 600)) {
                return 'A hook timeout is a whole number of seconds from 1 to 600.'
            }
        }
    }
    ''
}
function Get-HooksSession {
    [CmdletBinding()]
    param($State)
    $session = $null
    if (-not $script:HooksSessions.TryGetValue($State, [ref]$session)) {
        $session = @{ Started = $false; SessionNote = ''; PromptKey = $null; PromptNote = ''; Reported = [Collections.Generic.HashSet[string]]::new(); RunCache = $null }
        $script:HooksSessions.Add($State, $session)
    }
    $session
}
function Get-HooksRoot {
    [CmdletBinding()]
    [OutputType([string])]
    param($State)
    $State.Context.Project -and $State.Context.Project.Root ? [string]$State.Context.Project.Root : (Get-HarnessOperationDirectory $State)
}
function Get-HooksGrantPath {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    Join-Path ([IO.Path]::GetDirectoryName($script:Harness.ConfigService.GetPath(''))) 'hook-grants.json'
}
function Read-HooksGrant {
    # Project hook file path -> granted SHA-256; an unreadable store grants nothing.
    [CmdletBinding()]
    param()
    $grants = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::FromComparison((Get-HarnessPathComparison)))
    try {
        $document = (Read-HarnessTextFile (Get-HooksGrantPath) 262144 -AllowMissing -NoHardLinks).Text | ConvertFrom-Json -AsHashtable
        foreach ($grant in @($document ? $document.Grants : @()) | Select-Object -First 256) {
            if ($grant.Path -is [string] -and $grant.Sha256 -cmatch '\A[0-9a-f]{64}\z') {
                $grants[$grant.Path] = $grant.Sha256
            }
        }
    }
    catch {
        $grants.Clear()
    }
    , $grants
}
function Save-HooksGrant {
    [CmdletBinding()]
    param($Grants)
    $records = @(foreach ($pair in $Grants.GetEnumerator()) {
            @{ Path = $pair.Key; Sha256 = $pair.Value }
        })
    Write-HarnessAtomicFile (Get-HooksGrantPath) ([Text.Encoding]::UTF8.GetBytes((@{ Version = 1; Grants = $records } | ConvertTo-Json -Depth 4))) -Private
    $script:HooksGrantVersion++
}
function Get-HooksProject {
    # The workspace's .agents/hooks.json: its hash, definition or error, and whether the user granted these exact bytes.
    # A grant for different bytes is revoked. Within a single run ($RunLease), an unchanged file's grant decision is
    # reused without re-reading hook-grants.json, while every call still hashes the file's current bytes.
    [CmdletBinding()]
    param($State, $RunLease = $null)
    $path = [IO.Path]::Combine((Get-HooksRoot $State), '.agents', 'hooks.json')
    $project = @{ Path = $path; Exists = [IO.Path]::Exists($path); Hash = ''; Definition = $null; Error = ''; Granted = $false; Revoked = $false }
    if (-not $project.Exists) {
        return $project
    }
    $file = $null
    try {
        $file = Read-HarnessTextFile $path 65536 -NoHardLinks
        $project.Hash = $file.Hash
    }
    catch {
        $project.Error = $_.Exception.GetBaseException().Message
    }
    $session = $null -ne $RunLease ? (Get-HooksSession $State) : $null
    $grantPath = $session ? (Get-HooksGrantPath) : ''
    if ($session -and $file -and $session.RunCache -and
        [object]::ReferenceEquals($session.RunCache.Lease, $RunLease) -and
        $session.RunCache.GrantVersion -eq $script:HooksGrantVersion -and
        $session.RunCache.GrantPath -ceq $grantPath -and
        [string]::Equals($session.RunCache.Path, $path, (Get-HarnessPathComparison)) -and
        $session.RunCache.Hash -ceq $file.Hash) {
        return $session.RunCache.Project
    }
    if ($file) {
        try {
            $definition = $file.Text | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            $project.Error = Test-HooksDefinition $definition
            $project.Definition = $project.Error ? $null : $definition
        }
        catch {
            $project.Error = $_.Exception.GetBaseException().Message
        }
    }
    $grants = Read-HooksGrant
    $granted = $null
    if ($grants.TryGetValue($path, [ref]$granted)) {
        if ($granted -ceq $project.Hash) {
            $project.Granted = $true
        }
        else {
            $null = $grants.Remove($path)
            Save-HooksGrant $grants
            $project.Revoked = $true
        }
    }
    if ($session) {
        $session.RunCache = ($file -and -not $project.Revoked) ? @{
            Lease        = $RunLease
            GrantVersion = $script:HooksGrantVersion
            GrantPath    = $grantPath
            Path         = $path
            Hash         = $file.Hash
            Project      = $project
        } : $null
    }
    $project
}
function Get-HooksEntry {
    # The hooks of one event that may run: the user's, then the granted project file's, filtered by tool matcher.
    [CmdletBinding()]
    param($State, $Config, [string]$EventName, [string]$Tool = '', $RunLease = $null)
    $sources = [Collections.Generic.List[object]]::new()
    if ($Config['Hooks'] -is [Collections.IDictionary] -and $Config['Hooks'].Contains($EventName)) {
        $sources.Add(@{ Source = 'user'; Hooks = $Config['Hooks'][$EventName] })
    }
    $project = Get-HooksProject -State $State -RunLease $RunLease
    if ($project.Granted -and $project.Definition) {
        if ($project.Definition.Contains($EventName)) {
            $sources.Add(@{ Source = 'project'; Hooks = $project.Definition[$EventName] })
        }
    }
    elseif ($project.Exists -and (Get-HooksSession $State).Reported.Add($project.Hash)) {
        $reason = $project.Revoked ? 'changed since you granted it, so the grant was revoked' : ($project.Error ? "invalid ($($project.Error))" : 'not granted')
        $script:Harness.Events.Notify([string]$State.SessionId, 'Hook', "Project hooks in $($project.Path) are $reason; they do not run. Review them with /hooks.")
    }
    foreach ($source in $sources) {
        $index = 0
        foreach ($hook in $source.Hooks) {
            $index++
            $matcher = [string]$hook['matcher']
            if ($Tool -and $matcher -and $matcher -cne '*' -and -not @($matcher.Split('|') | Where-Object { $Tool -clike $_.Trim() }).Count) {
                continue
            }
            @{ Source = $source.Source; Index = $index; Command = [string]$hook['command']; Timeout = ($hook.Contains('timeout') ? [int]$hook['timeout'] : 30); Matcher = $matcher }
        }
    }
}
function Invoke-HooksProcess {
    # One hook: pwsh -NoProfile -Command on every platform, event JSON on stdin, output bounded to 64 KiB a stream.
    # The timeout or the run's cancellation kills the whole process tree. The model credential is not inherited.
    [CmdletBinding()]
    param([string]$Command, [string]$Json, [string]$Root, [int]$Timeout, $Request, $Config)
    $info = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')))
    foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-Command', $Command)) {
        $info.ArgumentList.Add($argument)
    }
    $info.WorkingDirectory = $Root
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $true; $info.RedirectStandardOutput = $true; $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.UTF8Encoding]::new($false); $info.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    # No provider's key variable (ApiKeyEnvironment, Gemini.ApiKeyEnvironment, ...) reaches a hook.
    foreach ($name in @($Config.Keys | Where-Object { $_ -cmatch '(^|\.)ApiKeyEnvironment$' })) {
        if ($Config[$name]) {
            $null = $info.Environment.Remove([string]$Config[$name])
        }
    }
    $info.Environment['PWSH_HARNESS_PROJECT_DIR'] = $Root
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $started = $false
    try {
        $started = $process.Start()
        $bytes = [Text.Encoding]::UTF8.GetBytes($Json)
        $writing = $process.StandardInput.BaseStream.WriteAsync($bytes, 0, $bytes.Length)
        $captures = @(foreach ($reader in @($process.StandardOutput, $process.StandardError)) {
                $buffer = [char[]]::new(4096)
                @{ Reader = $reader; Buffer = $buffer; Pending = $reader.ReadAsync([Memory[char]]::new($buffer)).AsTask(); Done = $false; Text = [Text.StringBuilder]::new() }
            })
        $timedOut = $false
        $drained = $null
        while ($true) {
            Invoke-HarnessCheckpoint $Request
            if ($writing -and $writing.IsCompleted) {
                try {
                    $process.StandardInput.Close()
                }
                catch [IO.IOException] {
                    Write-Verbose 'The hook exited without reading its input.'
                }
                $writing = $null
            }
            foreach ($capture in @($captures | Where-Object { -not $_.Done -and $_.Pending.IsCompleted })) {
                $count = $capture.Pending.GetAwaiter().GetResult()
                if (-not $count) {
                    $capture.Done = $true
                    continue
                }
                $null = $capture.Text.Append($capture.Buffer, 0, [Math]::Min($count, [Math]::Max(0, 65536 - $capture.Text.Length)))
                $capture.Pending = $capture.Reader.ReadAsync([Memory[char]]::new($capture.Buffer)).AsTask()
            }
            if ($process.HasExited) {
                # A descendant may keep the pipes open after the hook exits; its output gets one more second.
                if (-not @($captures | Where-Object { -not $_.Done }).Count -or ($null -ne $drained -and $watch.Elapsed.TotalSeconds - $drained -ge 1)) {
                    break
                }
                $drained ??= $watch.Elapsed.TotalSeconds
            }
            elseif ($watch.Elapsed.TotalSeconds -ge $Timeout) {
                $timedOut = $true
                break
            }
            $null = $process.WaitForExit(10)
        }
        @{ ExitCode = ($timedOut ? $null : $process.ExitCode); TimedOut = $timedOut; Seconds = [Math]::Round($watch.Elapsed.TotalSeconds, 3)
            Stdout = $captures[0].Text.ToString(); Stderr = $captures[1].Text.ToString()
        }
    }
    finally {
        if ($started -and -not $process.HasExited) {
            $process.Kill($true)
        }
        $process.Dispose()
    }
}
function Invoke-HooksEvent {
    # Runs an event's hooks in order. Returns the redacted stdout of hooks that exit 0 and, when the event can block, the
    # stderr of the first hook that exits 2 (later hooks do not run). Other exits and timeouts are shown to the user.
    [CmdletBinding()]
    param($State, $Config, [string]$EventName, [Collections.IDictionary]$Data = @{}, $Request, [string]$Tool = '', [switch]$Blocking)
    $outcome = @{ Notes = [Collections.Generic.List[string]]::new(); Block = $null }
    $runLease = $Request -and $Request.PSObject.Properties['AgentLease'] ? $Request.AgentLease : $null
    $hooks = @(Get-HooksEntry -State $State -Config $Config -EventName $EventName -Tool $Tool -RunLease $runLease)
    if (-not $hooks.Count) {
        return $outcome
    }
    $control = $script:Harness.OperationControl
    $root = Get-HooksRoot $State
    $payload = [ordered]@{ event = $EventName; session_id = [string]$State.SessionId; cwd = $root }
    foreach ($name in $Data.Keys) {
        $payload[$name] = $Data[$name]
    }
    $json = $control.ProtectText($State, ($payload | ConvertTo-Json -Depth 20 -Compress))
    foreach ($hook in $hooks) {
        $label = "$EventName hook $($hook.Index) ($($hook.Source))"
        try {
            $run = Invoke-HooksProcess -Command $hook.Command -Json $json -Root $root -Timeout $hook.Timeout -Request $Request -Config $Config
        }
        catch [OperationCanceledException] {
            throw
        }
        catch {
            $run = @{ ExitCode = $null; TimedOut = $false; Seconds = 0; Stdout = ''; Stderr = $_.Exception.GetBaseException().Message }
        }
        $stdout = (Get-HarnessTextExcerpt -Text $control.ProtectText($State, $run.Stdout, $false, $false) -MaxBytes 8192).Text.Trim()
        $stderr = (Get-HarnessTextExcerpt -Text $control.ProtectText($State, $run.Stderr, $false, $false) -MaxBytes 8192).Text.Trim()
        $script:Harness.AddTranscript($State, 'hook', '', @{ Event = $EventName; Source = $hook.Source; Hook = $hook.Index; Tool = $Tool
                ExitCode = $run.ExitCode; TimedOut = $run.TimedOut; Seconds = $run.Seconds; Stdout = $stdout; Stderr = $stderr
            })
        if ($run.ExitCode -eq 0) {
            if ($stdout) {
                $outcome.Notes.Add($stdout)
            }
        }
        elseif ($run.ExitCode -eq 2 -and $Blocking) {
            $outcome.Block = $stderr ? $stderr : "$label gave no reason."
            $script:Harness.Events.Notify([string]$State.SessionId, 'Hook', "$label exited 2$($Tool ? " for $Tool" : ''): $($outcome.Block)")
            break
        }
        else {
            $what = $run.TimedOut ? "timed out after $($hook.Timeout) s and was stopped" : ($null -eq $run.ExitCode ? 'could not run' : "exited with code $($run.ExitCode)")
            $script:Harness.Events.Notify([string]$State.SessionId, 'Hook', "! $label $what; the run continues.$($stderr ? ' ' + ($stderr -split '\r?\n')[0] : '')")
        }
    }
    $outcome
}
function Get-HooksContext {
    # SessionStart runs once a session, at its first prompt; UserPromptSubmit runs once a prompt. Their stdout is a
    # context note: SessionStart's for the whole session, UserPromptSubmit's for that turn.
    [CmdletBinding()]
    param($Request)
    if (-not $Request.Query) {
        return
    }
    $state = $Request.State
    $session = Get-HooksSession $state
    if (-not $session.Started) {
        $session.Started = $true
        $session.SessionNote = (Invoke-HooksEvent -State $state -Config $Request.Config -EventName SessionStart -Request $Request).Notes -join "`n"
    }
    # A /context or /why rebuild of the same turn reuses the note instead of running the hook again.
    $key = "$($state.History.Count)|$($Request.Query)"
    if ($session.PromptKey -cne $key) {
        $session.PromptKey = $key
        $session.PromptNote = (Invoke-HooksEvent -State $state -Config $Request.Config -EventName UserPromptSubmit -Data @{ prompt = $Request.Query } -Request $Request).Notes -join "`n"
    }
    if ($session.SessionNote) {
        New-HarnessContextItem -Source hooks -Priority 0 -Title 'SessionStart hook output' -Text $session.SessionNote -Stability Stable
    }
    if ($session.PromptNote) {
        New-HarnessContextItem -Source hooks -Priority 0 -Title 'UserPromptSubmit hook output' -Text $session.PromptNote
    }
}
function Invoke-HooksPolicy {
    # The run-policy side: PreToolUse may refuse a call, PostToolUse exit 2 notes reach the model before its next request,
    # and Stop exit 2 continues a completing run once.
    [CmdletBinding()]
    param([string]$Moment, $View)
    if ($Moment -ceq 'BeforeTool') {
        $outcome = Invoke-HooksEvent -State $View.State -Config $View.Config -EventName PreToolUse -Data @{ tool_name = $View.Call.Name; tool_input = $View.Call.Arguments } -Request $View -Tool $View.Call.Name -Blocking
        if ($outcome.Block) {
            @{ Kind = 'HookRefusal'; Text = "A PreToolUse hook refused this call: $($outcome.Block)" }
        }
    }
    elseif ($Moment -ceq 'AfterTool' -and [string]$View.Result.Status -ceq 'ok') {
        $data = $View.Result.Data
        $text = $data -is [Collections.IDictionary] -and $null -ne $data['ModelContent'] ? [string]$data['ModelContent'] : ((Get-HarnessToolModelData -Data $data) | ConvertTo-Json -Depth 20 -Compress)
        $excerpt = Get-HarnessTextExcerpt -Text $text -MaxBytes 16384
        $result = @{ status = 'ok'; content = $excerpt.Text; truncated = $excerpt.Truncated }
        $outcome = Invoke-HooksEvent -State $View.State -Config $View.Config -EventName PostToolUse -Data @{ tool_name = $View.Call.Name; tool_input = $View.Call.Arguments; tool_result = $result } -Request $View -Tool $View.Call.Name -Blocking
        if ($outcome.Block) {
            # Policy memory holds scalars: the notes wait as one bounded string for the next request.
            $View.Memory.Notes = (Get-HarnessTextExcerpt -Text (($View.Memory.Notes ? "$($View.Memory.Notes)`n" : '') + "$($View.Call.Name): $($outcome.Block)") -MaxBytes 49152).Text
        }
    }
    elseif ($Moment -ceq 'BeforeRequest' -and $View.Memory.Notes) {
        $notes = $View.Memory.Notes
        $View.Memory.Notes = ''
        @{ Kind = 'HookNote'; Text = "<EPHEMERAL_MESSAGE>`nPostToolUse hook feedback:`n$notes`n</EPHEMERAL_MESSAGE>" }
    }
    elseif ($Moment -ceq 'Completing') {
        $active = [bool]$View.Memory.StopFed
        $outcome = Invoke-HooksEvent -State $View.State -Config $View.Config -EventName Stop -Data @{ stop_hook_active = $active } -Request $View -Blocking:(-not $active)
        if ($outcome.Block) {
            $View.Memory.StopFed = $true
            @{ Kind = 'HookStop'; Text = "<EPHEMERAL_MESSAGE>`nA Stop hook asks you to continue:`n$($outcome.Block)`n</EPHEMERAL_MESSAGE>" }
        }
    }
}
function Invoke-HooksCommand {
    # /hooks lists every hook and the project grant; trust and revoke change the grant on typed user input only.
    [CmdletBinding()]
    param($Context)
    $state = $Context.State
    $parts = @($Context.Arguments -split '\s+' | Where-Object { $_ })
    if ($parts.Count -and $Context.UserInitiated -cne $true) {
        throw 'Hook grants require explicit user input.'
    }
    $project = Get-HooksProject $state
    if ($parts.Count -eq 2 -and $parts[0] -ceq 'trust') {
        if (-not $project.Exists -or -not $project.Definition -or $parts[1] -cne $project.Hash) {
            throw "Nothing granted: /hooks trust needs the current SHA-256 of a valid $($project.Path); run /hooks to see it."
        }
        $grants = Read-HooksGrant
        if (-not $grants.ContainsKey($project.Path) -and $grants.Count -ge 256) {
            throw 'Hook grant limit reached; revoke one first.'
        }
        $grants[$project.Path] = $project.Hash
        Save-HooksGrant $grants
        (Get-HooksSession $state).Reported.Clear()
        return "Project hooks granted for these exact bytes of $($project.Path); any change revokes the grant."
    }
    if ($parts.Count -eq 1 -and $parts[0] -ceq 'revoke') {
        $grants = Read-HooksGrant
        $removed = $grants.Remove($project.Path)
        Save-HooksGrant $grants
        return $removed ? "Project hook grant revoked for $($project.Path)." : 'No project hook grant to revoke.'
    }
    if ($parts.Count) {
        throw 'Use /hooks, /hooks trust <sha256> or /hooks revoke.'
    }
    $list = {
        param($Definition)
        foreach ($name in $script:HooksEvents) {
            foreach ($hook in @($Definition -and $Definition.Contains($name) ? $Definition[$name] : @())) {
                "  $name$($hook['matcher'] ? " [$($hook['matcher'])]" : '') timeout $($hook.Contains('timeout') ? $hook['timeout'] : 30) s: $($hook['command'])"
            }
        }
    }
    $user = @(& $list $state.Config['Hooks'])
    $lines = @('User hooks (Hooks in config.json):') + ($user.Count ? $user : @('  none'))
    if (-not $project.Exists) {
        $lines += "Project hooks: none ($($project.Path))."
    }
    else {
        $status = $project.Error ? "invalid: $($project.Error)" : ($project.Granted ? 'granted' : ($project.Revoked ? 'changed since granted; grant revoked' : 'not granted'))
        $lines += "Project hooks ($($project.Path)), sha256 $($project.Hash): $status."
        $lines += @(& $list $project.Definition)
        if ($project.Definition -and -not $project.Granted) {
            $lines += "They run with your permissions. After reviewing them, type /hooks trust $($project.Hash) to let them run."
        }
    }
    $lines -join "`n"
}
