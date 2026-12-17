#Requires -Version 7.6
function New-EngineAgentToolEntry {
    [CmdletBinding()]
    param([string]$Extension, $Schema, [scriptblock]$Handler, [string]$Policy, [bool]$AutoAuthorizable, [bool]$Builtin)
    $null = New-HarnessToolCall -Id schema -Name $Schema.Name
    $json = $Schema.Parameters | ConvertTo-Json -Depth 30 -Compress
    if ($Schema.Description -isnot [string] -or $Schema.Description.Length -gt 8192 -or $json.Length -gt 65536 -or
        $Schema.Parameters.type -cne 'object' -or $json -match '"\$(ref|dynamicRef)"\s*:' -or $Policy -cnotin @('ReadOnly', 'Effect') -or -not $Handler) {
        throw 'A tool requires a bounded object schema without references, a handler and an explicit ReadOnly/Effect policy.'
    }
    @{ Name = [string]$Schema.Name; Description = [string]$Schema.Description; Schema = (New-HarnessFrozen $Schema)
        Handler = $Handler; Extension = $Extension; Policy = $Policy; AutoAuthorizable = $AutoAuthorizable; Builtin = $Builtin; Runtime = $false
    }
}
function Get-EngineAgentToolSnapshot {
    [CmdletBinding()]
    param($Store, $State = $null, [string]$Mode = '')
    $snapshot = @{}
    foreach ($group in $Store.Points.AgentTools.Values | Group-Object Extension -CaseSensitive) {
        if ($group.Name -in $Store.Config.Extensions.Disabled) {
            continue
        }
        $hash = $group.Group[0].Builtin ? '' : (Get-EngineExtensionSourceHash $Store $group.Name)
        foreach ($entry in $group.Group) {
            if (-not $entry.Builtin -and -not (Test-EngineExtensionGrant -Store $Store -Extension $entry.Extension -Kind Tool -Name $entry.Name -SourceHash $hash)) {
                continue
            }
            $copy = @{} + $entry
            $copy.SourceHash = $Store.Loaded.ContainsKey($entry.Extension) ? $Store.Loaded[$entry.Extension].SourceHash : ''
            $copy.AutoGranted = $entry.Builtin -or $Store.Grants["$($entry.Extension)|Tool|$($entry.Name)"].Auto
            $snapshot[$entry.Name] = $copy
        }
    }
    # Built-in tool sources (services named agent.tool-source.*) offer tools whose source identity they attest themselves,
    # such as granted MCP servers. They enter this closed set as nonbuiltin Effect tools and never replace a registered name.
    foreach ($source in @($State ? $Store.Points.Services.Values : @()) | Where-Object { $_.Name -clike 'agent.tool-source.*' } | Sort-Object Name) {
        try {
            $tools = @(Invoke-EnginePoint -Store $Store -Entry $source -Arguments @($State, $Mode) -Rethrow)
        }
        catch {
            continue
        }
        foreach ($tool in $tools) {
            try {
                $entry = New-EngineAgentToolEntry -Extension $source.Extension -Schema $tool.Schema -Handler $tool.Handler -Policy Effect -AutoAuthorizable ([bool]$tool.AutoAuthorizable) -Builtin $false
                if ($snapshot.ContainsKey($entry.Name) -or $Store.Points.AgentTools.ContainsKey($entry.Name) -or $tool.Attest -isnot [scriptblock]) {
                    throw "Tool source $($source.Name) offered a duplicate or unattested tool."
                }
                $entry.External = $true; $entry.Attest = $tool.Attest; $entry.Label = [string]$tool.Label; $entry.AutoGranted = [bool]$tool.AutoGranted; $entry.SourceHash = ''
                $snapshot[$entry.Name] = $entry
            }
            catch {
                Write-EngineFault -Store $Store -Extension $source.Extension -Point $source.Name -Failure $_
            }
        }
    }
    $snapshot
}
function Assert-EngineAgentToolAuthority {
    [CmdletBinding()]
    param($Store, $Entry, [bool]$Auto, $SourceHash = $null)
    if ($Entry['External']) {
        if ($Auto -and -not ($Entry.AutoAuthorizable -and $Entry.AutoGranted)) {
            throw 'This tool requires a separate Auto grant; use Approve mode or grant the tool Auto explicitly.'
        }
        # The source re-attests its live grant (and the Auto grant in Auto) against the identity it captured at run start.
        if ($Entry.Extension -in $Store.Config.Extensions.Disabled -or -not $Store.Loaded.ContainsKey($Entry.Extension) -or (& $Entry.Attest $Auto) -ne $true) {
            throw 'Tool source approval is unavailable or revoked.'
        }
        return
    }
    $current = $Store.Points.AgentTools[$Entry.Name]
    if (-not $current -or $current.Extension -cne $Entry.Extension -or $Entry.Extension -in $Store.Config.Extensions.Disabled -or
        (-not $Entry.Builtin -and ($Store.Loaded[$Entry.Extension].SourceHash -cne $Entry.SourceHash -or
            -not (Test-EngineExtensionGrant -Store $Store -Extension $Entry.Extension -Kind Tool -Name $Entry.Name -SourceHash $SourceHash)))) {
        throw 'Tool source approval is unavailable or revoked.'
    }
    if ($Auto -and (-not $Entry.AutoAuthorizable -or -not $Entry.AutoGranted -or
            (-not $Entry.Builtin -and -not $Store.Grants["$($Entry.Extension)|Tool|$($Entry.Name)"].Auto))) {
        throw 'This tool requires a separate Auto grant; use Approve mode or grant the tool Auto explicitly.'
    }
}
function Invoke-EngineAgentTool {
    [CmdletBinding()]
    param($Store, $Loop, $Context, $Call)
    $entry = $Loop.Tools[$Call.Name]
    try {
        if ($Loop.Run.Mode -ceq 'ReadOnly' -and $entry.Policy -cne 'ReadOnly') {
            throw 'ReadOnly mode does not permit commands or file changes. Select Approve or Auto explicitly to implement the plan.'
        }
        # Host policy (such as a user's PreToolUse hook) may refuse a call before preparation or approval, never allow one.
        $verdict = Invoke-EngineRunPolicy -Store $Store -State $Context.State -Loop $Loop -Moment BeforeTool -Call $Call
        if ($verdict -and $verdict.Messages.Count) {
            return New-HarnessToolResult -CallId $Call.Id -Tool $Call.Name -Status error -Error @{ code = 'RefusedByPolicy'; message = $Store.Host.OperationControl.ProtectText($Context.State, $verdict.Messages[0].Text) }
        }
        $auto = $Loop.Run.Mode -ceq 'Auto'
        $initialHash = ($entry.Builtin -or $entry['External']) ? '' : (Get-EngineExtensionSourceHash $Store $entry.Extension)
        Assert-EngineAgentToolAuthority -Store $Store -Entry $entry -Auto $auto -SourceHash $initialHash
        if ($entry.Runtime) {
            return & $Store.AgentTools.Invoke $Context $Call
        }
        if ($entry['External']) {
            $Context | Add-Member NoteProperty RunDeadlineUtc $Loop.Run.DeadlineUtc -Force
            if (-not $auto) {
                return Request-EngineAgentToolApproval -Store $Store -Entry $entry -Context $Context -Call $Call
            }
            Add-EngineTranscript -State $Context.State -Role approval -Text "AUTO: $($Call.Name) runs under the captured run authority." -Metadata @{
                Tool = $Call.Name; CallId = $Call.Id; Authorization = @{ Kind = 'ExplicitAuto'; RunId = $Loop.Run.Id; Mode = 'Auto'; Epoch = $Loop.Run.Epoch }
            }
        }
        Invoke-EngineAgentToolHandler -Store $Store -Loop $Loop -Entry $entry -Context $Context -Call $Call -SourceHash $initialHash
    }
    catch {
        $cause = $_.Exception.GetBaseException()
        $code = $cause.Data['Refusal'] ? [string]$cause.Data['Refusal'] : 'ToolAuthorityOrExecution'
        New-HarnessToolResult -CallId $Call.Id -Tool $Call.Name -Status error -Error @{ code = $code; message = $Store.Host.OperationControl.ProtectText($Context.State, $cause.Message) }
    }
}
function Invoke-EngineAgentToolHandler {
    [CmdletBinding()]
    param($Store, $Loop, $Entry, $Context, $Call, [string]$SourceHash)
    $auto = $Loop.Run.Mode -ceq 'Auto'
    $guard = ${function:Assert-EngineAgentToolAuthority}
    $hashSource = ${function:Get-EngineExtensionSourceHash}
    $Context | Add-Member NoteProperty ToolCall $Call -Force
    # An external tool's failure is its result, not an extension fault.
    $value = Invoke-EnginePoint -Store $Store -Entry $Entry -Arguments @($Context, $Call.Arguments) -Rethrow -DeferFault:([bool]$Entry['External'])
    $proof = @{ Final = $false; Hash = $SourceHash }
    $check = {
        param([bool]$Final = $false)
        if ($Final -and -not $proof.Final -and -not $Entry.Builtin -and -not $Entry['External']) {
            $proof.Hash = & $hashSource $Store $Entry.Extension
            $proof.Final = $true
        }
        & $guard $Store $Entry $auto $proof.Hash
    }.GetNewClosure()
    $Context | Add-Member NoteProperty ToolAuthority $check -Force
    if (-not $Entry['External']) {
        & $check
    }
    if ($Entry.Policy -ceq 'Effect' -and -not $Entry['External']) {
        Assert-HarnessToolCall $value
        if ($value.Id -cne $Call.Id -or -not $Loop.Tools[$value.Name].Runtime -or $Loop.Tools[$value.Name].Policy -cne 'Effect') {
            throw 'Effect handlers must prepare a declared builtin effect call with the original call ID.'
        }
        $Context | Add-Member NoteProperty RegisteredToolName $Call.Name
        $prepared = & $Store.AgentTools.Decode $value
        return & $Store.AgentTools.Invoke $Context $prepared
    }
    $data = (Protect-EngineProviderValue $Store $value) | ConvertTo-Json -Depth 30 -Compress
    if ([Text.Encoding]::UTF8.GetByteCount($data) -gt $Context.State.Config.'Agent.MaxReadBytes') {
        throw 'Tool result exceeds the read-byte budget.'
    }
    $data = $Store.Host.OperationControl.ProtectText($Context.State, $data)
    $id = [guid]::NewGuid().ToString('N')
    $value = $data | ConvertFrom-Json -AsHashtable
    & $check $true
    Add-EngineTranscript -State $Context.State -Role tool-result -Text '' -Metadata @{ Id = $id; CallId = $Call.Id; Tool = $Call.Name; Data = $value }
    New-HarnessToolResult -CallId $Call.Id -Tool $Call.Name -Data $value -TranscriptRecordId $id
}
function Request-EngineAgentToolApproval {
    [CmdletBinding()]
    param($Store, $Entry, $Context, $Call)
    # Approve mode: the host renders the exact call, holds it as the pending operation and runs it only on /approve.
    $control = $Store.Host.OperationControl
    $state = $Context.State
    $review = $control.ProtectText($state, "Tool: $($Call.Name); call: $($Call.Id)`n$($Entry.Label)`nExact arguments:`n$($Call.Arguments | ConvertTo-Json -Depth 20)`nUse /approve to run this exact call, or /cancel.")
    $view = [pscustomobject]@{ Id = $Call.Id; Flow = $control.Prepare($state, $null); Completed = $false }
    if (-not $Store['ExternalApprovals']) {
        $Store.ExternalApprovals = [Runtime.CompilerServices.ConditionalWeakTable[object, object]]::new()
    }
    $Store.ExternalApprovals.Add($view, @{ Entry = $Entry; Context = $Context; Call = $Call; Review = $review })
    $control.SetPending($state, $view.Flow, $view)
    $presentation = @{ Status = 'Ready'; Label = "Tool: $($Call.Name)"; Review = $review; Id = $Call.Id }
    $state.LastResult | Add-Member NoteProperty OperationReview $review -Force
    $state.LastResult | Add-Member NoteProperty Operation $presentation -Force
    $control.PublishReview($state, $review, $presentation)
    [pscustomobject]@{ Status = 'AwaitingApproval'; CallId = $Call.Id; Review = $review }
}
function Invoke-EngineAgentToolApproval {
    [CmdletBinding()]
    param($Store, $State, $Context)
    $control = $Store.Host.OperationControl
    $view = $control.GetPending($State)
    $pending = $null
    if (-not $view -or -not $Store['ExternalApprovals'] -or -not $Store.ExternalApprovals.TryGetValue($view, [ref]$pending)) {
        return $null
    }
    $null = $Store.ExternalApprovals.Remove($view)
    $call = $pending.Call
    $loop = (Get-EngineAgentState $Store $State).Loop
    $entered = $false
    try {
        if (-not $loop -or $view.Completed) {
            throw 'The pending tool call is no longer part of an active run.'
        }
        $control.Transition($view.Flow, 'EnterReview', $Context.CancellationToken)
        $entered = $true
        if ($Context.Confirm) {
            $null = & $Context.Confirm $pending.Review ''
        }
        Assert-EngineAgentToolAuthority -Store $Store -Entry $pending.Entry -Auto $false
        $control.Transition($view.Flow, 'Approve', $Context.CancellationToken)
        Add-EngineTranscript -State $State -Role approval -Text $pending.Review -Metadata @{ Tool = $call.Name; CallId = $call.Id; Authorization = $control.Transition($view.Flow, 'Inspect').Authorization }
        $control.Transition($view.Flow, 'Start', $Context.CancellationToken)
        $toolContext = [pscustomobject]@{ State = $State; Confirm = $null; Pump = $Context.Pump; CancellationToken = $Context.CancellationToken
            AgentLease = $pending.Context.AgentLease; AgentStep = $pending.Context.AgentStep; RunDeadlineUtc = $loop.Run.DeadlineUtc
        }
        $result = Invoke-EngineAgentToolHandler -Store $Store -Loop $loop -Entry $pending.Entry -Context $toolContext -Call $call -SourceHash ''
        $control.Transition($view.Flow, 'Complete')
    }
    catch {
        $failure = $_.Exception.GetBaseException()
        if ($entered -and $control.Transition($view.Flow, 'Inspect').State -in @('Prepared', 'Approved', 'Running')) {
            $control.Transition($view.Flow, ($failure -is [OperationCanceledException] ? 'Cancel' : 'Fail'))
        }
        $result = New-HarnessToolResult -CallId $call.Id -Tool $call.Name -Status error -Error @{ code = 'ToolAuthorityOrExecution'; message = $control.ProtectText($State, $failure.Message) }
    }
    finally {
        $view.Completed = $true
        if ($entered) {
            $control.Transition($view.Flow, 'LeaveReview')
        }
        if ([object]::ReferenceEquals($control.GetPending($State), $view)) {
            $control.ClearPending($State)
        }
    }
    $result
}
function Test-EnginePointLanguage {
    [CmdletBinding()]
    param($Store, $Entry, [string]$Language)
    if (-not $Entry['Language'] -or $Entry['Language'] -ceq '*') {
        return $true
    }
    $canonical = $Language ? $Language : $Store.SelectedLanguage
    foreach ($item in $Store.Points.Languages.Values) {
        if ($canonical -eq $item.Name -or $canonical -in @($item.Value)) {
            $canonical = $item.Name; break
        }
    }
    $Entry['Language'] -eq $canonical
}
