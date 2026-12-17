#Requires -Version 7.6
function Get-EngineTokenEstimate {
    # Input: store, text, config. Output: nonnegative estimated token count from the configured seam.
    [CmdletBinding()]
    param($Store, [AllowEmptyString()][string]$Text, $Config, [switch]$Uncalibrated)
    if (-not $Store.Points.TokenEstimators.ContainsKey($Config.TokenEstimator)) {
        throw 'Unknown token estimator.'
    }
    $entry = $Store.Points.TokenEstimators[$Config.TokenEstimator]
    $value = Invoke-EnginePoint -Store $Store -Entry $entry -Arguments @($Text)
    if ($null -eq $value -or $value -is [array] -or $value -lt 0) {
        throw 'Token estimator must return one nonnegative number.'
    }
    if (-not $Uncalibrated) {
        $value *= (Get-EngineCalibration $Store $Config).Ratio
    }
    [int][Math]::Ceiling($value)
}
function Get-EngineAgentInputBudget {
    # Input: config and profile. Output: the agent input budget; 0 (automatic) is the known window less the output reservation, else 65,536.
    [CmdletBinding()]
    param($Config, $ModelProfile)
    $explicit = [int]$Config.'Agent.InputTokenBudget'
    if ($explicit -gt 0) {
        return $explicit
    }
    $window = $Config.ContextWindowTokens -gt 0 ? [int]$Config.ContextWindowTokens : ($ModelProfile ? [int]$ModelProfile.ContextWindowTokens : 0)
    $window -gt 0 ? [Math]::Max(1, $window - [int]$Config.MaxTokens) : 65536
}
function Get-EngineBudgetedHistory {
    # Input: store, session and current prompt. Output: Message[] with only whole retained exchanges.
    [CmdletBinding()]
    param($Store, $State, [string]$Prompt)
    $modelProfile = Get-EngineProfile $Store $State.Config
    # Only an active agent run uses its larger input/history allowance; ordinary chat keeps its own.
    $agentState = Get-EngineAgentState -Store $Store -Session $State
    $agent = [bool]$agentState.Loop
    $inputBudget = $agent ? (Get-EngineAgentInputBudget -Config $State.Config -ModelProfile $modelProfile) : $State.Config.InputTokenBudget
    $exchanges = [Collections.Generic.List[object]]::new()
    $current = [Collections.Generic.List[object]]::new()
    # Snapshot only inputs used to interpret history. References and scalar values detect resets,
    # rewinds and in-place edits without reparsing old replay JSON on every turn.
    $records = @(foreach ($record in $State.Transcript) {
            $metadata = $record.PSObject.Properties['Metadata'] ? $record.Metadata : $null
            # A stopped run's replay (interruption) and host notes join history like turns; other stops stay out of it.
            if ($record.Role -notin @('user', 'assistant', 'history-note') -and -not ($record.Role -ceq 'agent-stop' -and $metadata -and ($metadata -is [Collections.IDictionary] ? $metadata['Replay'] : $metadata.PSObject.Properties['Replay']))) {
                continue
            }
            $steering = $metadata -and ($metadata -is [Collections.IDictionary] ? $metadata['Steering'] : ($metadata.PSObject.Properties['Steering'] -and $metadata.Steering))
            $replay = $record.Role -in @('assistant', 'agent-stop') -and $metadata ? ($metadata -is [Collections.IDictionary] ? $metadata['Replay'] : ($metadata.PSObject.Properties['Replay'] ? $metadata.Replay : $null)) : $null
            @{ Source = $record; Role = [string]$record.Role; Text = [string]$record.Text; Steering = [bool]$steering; Replay = [string]$replay }
        })
    $addendum = if ($modelProfile) {
        $modelProfile.PromptAddendum
    }
    else {
        ''
    }
    $reserved = Get-EngineTokenEstimate -Store $Store -Text ($State.Config.SystemPrompt + $addendum + $Prompt) -Config $State.Config
    $window = if ($State.Config.ContextWindowTokens -gt 0) {
        $State.Config.ContextWindowTokens - $State.Config.MaxTokens
    }
    elseif ($modelProfile) {
        $modelProfile.ContextWindowTokens - $State.Config.MaxTokens
    }
    else {
        $inputBudget
    }
    $budget = [Math]::Max(0, [Math]::Min($window, $inputBudget) - $State.Config.ContextTokenBudget - $reserved)
    $windowBudget = if ($modelProfile -or $State.Config.ContextWindowTokens -gt 0) {
        [Math]::Max(0, $window - $State.Config.ContextTokenBudget - $reserved)
    }
    else {
        [int]::MaxValue
    }
    # Agent history replays whole turns; a larger budget, dropped to 60% when exceeded, keeps the
    # retained prefix unchanged for many turns instead of shifting (and missing the cache) every turn.
    $budget = [Math]::Min($budget, ($agent ? $State.Config.'Agent.HistoryTokenBudget' : $State.Config.HistoryTokenBudget))
    $policy = $agent ? (@($State.Config.Provider, $State.Config.Model, $State.Config.ModelProfile,
            $State.Config.'Agent.InputTokenBudget', $State.Config.'Agent.HistoryTokenBudget',
            $State.Config.ContextWindowTokens, $State.Config.MaxTokens, $State.Config.ContextTokenBudget) | ConvertTo-Json -Compress) : ''
    $cache = $agent ? $agentState.HistoryCache : $null
    $start = 0
    $reusedCompacted = $false
    $reusedWindowConstrained = $false
    $cacheAllowed = $cache -and $cache.Policy -ceq $policy -and $cache.Records.Count -le $records.Count -and
    (-not $cache.Compacted -or ($budget -le $cache.Budget -and (-not $cache.WindowConstrained -or $windowBudget -le $cache.WindowBudget)))
    if ($cacheAllowed) {
        $same = $true
        for ($index = 0; $index -lt $cache.Records.Count; $index++) {
            $old = $cache.Records[$index]; $new = $records[$index]
            if (-not [object]::ReferenceEquals($old.Source, $new.Source) -or $old.Role -cne $new.Role -or
                $old.Text -cne $new.Text -or $old.Steering -ne $new.Steering -or $old.Replay -cne $new.Replay) {
                $same = $false; break
            }
        }
        if ($same) {
            $exchanges.AddRange([object[]]$cache.Exchanges)
            # The last exchange may still await its assistant after an outage or reload.
            if ($exchanges.Count) {
                $current.AddRange([object[]]$exchanges[$exchanges.Count - 1])
                $exchanges.RemoveAt($exchanges.Count - 1)
            }
            $start = $cache.Records.Count
            $reusedCompacted = [bool]$cache.Compacted
            $reusedWindowConstrained = [bool]$cache.WindowConstrained
        }
    }
    for ($position = $start; $position -lt $records.Count; $position++) {
        $record = $records[$position]
        if ($record.Role -eq 'user' -and $current.Count -and -not $record.Steering) {
            $exchanges.Add($current.ToArray())
            $current.Clear()
        }
        if ($record.Role -ceq 'history-note') {
            # Host-authored note after the exchange it follows; appended, never rewriting earlier history.
            if ($current.Count) {
                $note = New-HarnessMessage user $record.Text
                $note | Add-Member NoteProperty ReplayPart $true
                $current.Add($note)
            }
            continue
        }
        $replay = $record.Replay
        $answer = $record.Text
        $nativeAnswer = $null
        $noAnswer = $record.Role -ceq 'agent-stop'
        if ($replay) {
            try {
                # The turn's messages as sent replace its prompt and steering notes, keeping the prefix cacheable.
                $saved = ConvertFrom-Json -InputObject ([string]$replay) -AsHashtable -Depth 64 -DateKind String
                $sent = @(ConvertFrom-EngineMessageRecord @($saved.Messages))
                for ($index = 1; $index -lt $sent.Count; $index++) {
                    $sent[$index] | Add-Member NoteProperty ReplayPart $true
                }
                $current.Clear()
                $current.AddRange([object[]]$sent)
                $noAnswer = $saved.ContainsKey('NoAnswer')
                if ($saved.ContainsKey('Answer')) {
                    $answer = [string]$saved.Answer
                }
                if ($saved.ContainsKey('AnswerMessage')) {
                    try {
                        $restored = @(ConvertFrom-EngineMessageRecord @($saved.AnswerMessage))
                        if ($restored.Count -ne 1 -or $restored[0].Role -cne 'assistant' -or $restored[0].Content -cne $answer -or
                            -not $restored[0].PSObject.Properties['NativeBatch'] -or $restored[0].NativeBatch.Text -cne $answer -or
                            $restored[0].NativeBatch.Calls.Count -or $restored[0].NativeBatch.Results.Count) {
                            throw 'Invalid native answer record.'
                        }
                        $nativeAnswer = $restored[0]
                    }
                    catch {
                        Write-Verbose 'Ignoring invalid native answer metadata; retaining the legacy answer.'
                    }
                }
            }
            catch {
                Write-Verbose "Replaying the turn failed; using its prompt and answer: $($_.Exception.Message)"
            }
        }
        if (-not $noAnswer) {
            $current.Add(($nativeAnswer ? $nativeAnswer : (New-HarnessMessage -Role $record.Role -Content $answer -Images @(Get-EngineRecordImage $record.Source))))
        }
    }
    if ($current.Count) {
        $exchanges.Add($current.ToArray())
    }
    $estimate = ${function:Get-EngineTokenEstimate}
    $history = [pscustomobject]@{
        Exchanges       = $exchanges
        Budget          = $budget
        DropTarget      = $agent ? [int]($budget * 0.6) : $budget
        Agent           = $agent
        WindowBudget    = $windowBudget
        OriginalTokens  = 0
        RemainingTokens = 0
        Counts          = @{ SupersededCode = 0; ProseTrim = 0; DropOldest = 0 }
        EstimateTokens  = { param($text) & $estimate $Store $text $State.Config }.GetNewClosure()
        State           = $State
    }
    foreach ($compactor in @($Store.Points.HistoryCompactors.Values | Sort-Object Order, Name)) {
        $null = Invoke-EnginePoint -Store $Store -Entry $compactor -Arguments @($history)
    }
    if ($agent) {
        $compactedNow = $reusedCompacted -or (($history.Counts.Values | Measure-Object -Sum).Sum -gt 0)
        $windowConstrainedNow = $reusedWindowConstrained -or ($history.OriginalTokens -gt $windowBudget)
        # Keep the compacted view, not just a cutoff: restoring original prose would change the prefix again.
        $agentState.HistoryCache = @{
            Policy            = $policy
            Budget            = $budget
            WindowBudget      = $windowBudget
            Compacted         = $compactedNow
            WindowConstrained = $windowConstrainedNow
            Records           = $records
            Exchanges         = $history.Exchanges.ToArray()
        }
    }
    if ($history.Counts.DropOldest) {
        Publish-EngineEvent -Store $Store -EventName HistoryTrimmed -Payload @{
            DroppedExchanges = $history.Counts.DropOldest
            OriginalTokens   = $history.OriginalTokens
            RemainingTokens  = $history.RemainingTokens
            Budget           = $budget
            SessionId        = $State.SessionId
        }
    }
    if (($history.Counts.Values | Measure-Object -Sum).Sum -gt 0) {
        Publish-EngineEvent -Store $Store -EventName HistoryCompacted -Payload @{
            Counts          = $history.Counts
            RemainingTokens = $history.RemainingTokens
            Budget          = $budget
            SessionId       = $State.SessionId
        }
    }
    @($history.Exchanges | ForEach-Object { $_ })
}
function Get-EngineNativeBatchText {
    # Provider-visible approximation of a native batch: results carrying Data.ModelContent send only that text.
    [CmdletBinding()]
    param($Batch)
    $parts = [Collections.Generic.List[string]]::new()
    $parts.Add([string]$Batch.Text)
    foreach ($call in $Batch.Calls) {
        $parts.Add("$($call.Id) $($call.Name) " + ($call.Arguments | ConvertTo-Json -Depth 20 -Compress))
    }
    foreach ($result in $Batch.Results) {
        $parts.Add((Get-EngineResultModelText $result))
    }
    $parts -join "`n"
}
function Get-EngineResultModelText {
    [CmdletBinding()]
    param($Result)
    $data = $Result.Data
    if ($data -is [Collections.IDictionary] -and $null -ne $data['ModelContent']) {
        return [string]$data['ModelContent']
    }
    [ordered]@{ call_id = $Result.CallId; tool = $Result.Tool; status = $Result.Status; data = (Get-HarnessToolModelData -Data $data); error = $Result.Error; truncated = $Result.Truncated } |
        ConvertTo-Json -Depth 30 -Compress
}
function Get-EngineAgentFinding {
    # One bounded line per step note and per call: what was asked, what came back, and its identity.
    [CmdletBinding()]
    param($Message)
    $batch = $Message.NativeBatch
    $clip = { param([string]$text, [int]$limit)
        $text = ($text -replace '\s+', ' ').Trim()
        $text.Length -le $limit ? $text : ($text.Substring(0, $limit / 2) + ' ... ' + $text.Substring($text.Length - $limit / 2))
    }
    if ($batch.Text) {
        'Note: ' + (& $clip $batch.Text 300)
    }
    foreach ($result in $batch.Results) {
        $call = $batch.Calls | Where-Object Id -CEQ $result.CallId | Select-Object -First 1
        $data = $result.Data
        $receipt = "$($result.CallId) $($result.Tool) $($result.Status):"
        if ($call) {
            $receipt += ' ' + (& $clip ($call.Arguments | ConvertTo-Json -Depth 5 -Compress) 200)
        }
        if ($data -is [Collections.IDictionary]) {
            foreach ($name in @('sha256', 'after_sha256', 'ExitCode')) {
                if ($null -ne $data[$name]) {
                    $receipt += " $($name -ceq 'ExitCode' ? 'exit' : $name)=$($data[$name])"
                }
            }
            $output = @($data['ModelContent'], $data['Output'], $data['text']) | Where-Object { $null -ne $_ } | Select-Object -First 1
            if ($output) {
                if ($data['directory_rules']) {
                    $output = ([string]$output).Replace([string]$data['directory_rules'], '')
                }
                $receipt += ' => ' + (& $clip ([string]$output) 240)
            }
        }
        if ($result.Error) {
            $receipt += " error=$($result.Error.message)"
        }
        & $clip $receipt 600
    }
}
function Remove-EngineSupersededResult {
    # An older result is elided when a later result in the run declares the same Data.context_key (an identical read,
    # search or command), or when it read Data.context_lines of Data.context_file and a later result changed that file
    # (Data.context_change) or read lines covering them. The newest batch stays verbatim; returns the count elided.
    [CmdletBinding()]
    param([Collections.Generic.List[object]]$Messages)
    $indices = @(for ($i = 0; $i -lt $Messages.Count; $i++) {
            if ($Messages[$i].PSObject.Properties['NativeBatch']) {
                $i
            }
        })
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $changedFiles = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $laterLines = @{}
    $elided = 0
    for ($n = $indices.Count - 1; $n -ge 0; $n--) {
        $message = $Messages[$indices[$n]]
        $batch = $message.NativeBatch
        $results = [object[]]@($batch.Results)
        $changed = $false
        for ($j = $results.Count - 1; $j -ge 0; $j--) {
            $data = $results[$j].Data
            if ($data -isnot [Collections.IDictionary]) {
                continue
            }
            $key = [string]$data['context_key']
            $file = [string]$data['context_file']
            $lines = @($data['context_lines'])
            $reason = ''
            if ($key -and -not $seen.Add($key)) {
                $reason = "a later identical $($results[$j].Tool) call in this run returned newer output"
            }
            elseif ($file -and $lines.Count -eq 2) {
                if ($changedFiles.Contains($file)) {
                    $reason = "$file changed later in this run"
                }
                elseif ($laterLines.ContainsKey($file) -and @($laterLines[$file] | Where-Object { $_[0] -le $lines[0] -and $_[1] -ge $lines[1] }).Count) {
                    $reason = "a later read in this run returned $file lines $($lines[0])-$($lines[1]) again"
                }
            }
            if ($file -and $data['context_change']) {
                $null = $changedFiles.Add($file)
            }
            elseif ($file -and $lines.Count -eq 2 -and -not $changedFiles.Contains($file)) {
                if (-not $laterLines.ContainsKey($file)) {
                    $laterLines[$file] = [Collections.Generic.List[object]]::new()
                }
                $laterLines[$file].Add([int[]]$lines)
            }
            if ($reason -and $n -lt $indices.Count - 1 -and -not $data['elided']) {
                $old = $results[$j]
                $replacementData = [ordered]@{ ModelContent = "[Superseded: $reason.]"; context_key = $key; elided = $true }
                if ($data['directory_rules']) {
                    $replacementData.directory_rules = $data['directory_rules']
                    $replacementData.ModelContent += "`n`n" + $data['directory_rules']
                }
                $results[$j] = New-HarnessToolResult -CallId $old.CallId -Tool $old.Tool -Status $old.Status -Error $old.Error -TranscriptRecordId $old.TranscriptRecordId -Data $replacementData
                $changed = $true; $elided++
            }
        }
        if ($changed) {
            $replacement = New-HarnessNativeBatch -Text $batch.Text -Calls $batch.Calls -Results $results -ProviderData $batch.ProviderData -TokenOverhead $batch.TokenOverhead
            $copy = New-HarnessMessage $message.Role (Get-EngineNativeBatchText $replacement)
            $copy | Add-Member NoteProperty NativeBatch $replacement
            $copy | Add-Member NoteProperty BudgetGroup $message.BudgetGroup
            $Messages[$indices[$n]] = $copy
        }
    }
    $elided
}
function Limit-EngineRequest {
    # Apply the total input bound after all middleware, including repair and continuation requests.
    [CmdletBinding()]
    param($Turn)
    $request = $Turn.Request
    $limit = $request.Config.InputTokenBudget
    if ($request.Config.ContextWindowTokens -gt 0) {
        $limit = [Math]::Min($limit, $request.Config.ContextWindowTokens - $request.Config.MaxTokens)
    }
    elseif ($request.Profile) {
        $limit = [Math]::Min($limit, $request.Profile.ContextWindowTokens - $request.Config.MaxTokens)
    }
    $estimate = ${function:Get-EngineTokenEstimate}
    # Native tool schemas accompany every agent request and admission counts them, so pack messages
    # into the space they leave. The reserve covers wire framing; estimates are approximate.
    $schemas = 0
    if ($request.PSObject.Properties['AgentTools']) {
        $json = ConvertTo-Json -InputObject @($request.AgentTools) -Depth 40 -Compress
        $schemas = [Math]::Max((& $estimate $Turn.Store $json $request.Config -Uncalibrated), (& $estimate $Turn.Store $json $request.Config))
    }
    $budget = [Math]::Max(0, [int][Math]::Floor($limit * (1 - $request.Config.InputTokenReservePercent / 100.0)) - $schemas)
    $messages = [Collections.Generic.List[object]]::new()
    $messages.AddRange([object[]]$request.Messages)
    $wireRatio = [Math]::Max(1, (Get-EngineCalibration $Turn.Store $request.Config).Ratio)
    $imageTokens = $script:ImageTokenEstimate
    # Cache per-message wire token counts by object identity to avoid O(N^2) recounting during trimming.
    $messageTokenCache = [Collections.Generic.Dictionary[object, int]]::new([Collections.Generic.ReferenceEqualityComparer]::Instance)
    $count = {
        $tokens = 0
        foreach ($message in $messages) {
            $cached = 0
            if ($messageTokenCache.TryGetValue($message, [ref]$cached)) {
                $tokens += $cached
                continue
            }
            # Count the escaped wire form: backslashes and quotes in paths and command output double on the wire.
            $wire = ConvertTo-Json -InputObject ([string]$message.Content) -Compress
            $raw = & $estimate $Turn.Store $wire $request.Config -Uncalibrated
            $measured = [Math]::Max($raw, (& $estimate $Turn.Store $wire $request.Config)) + 4
            if ($message.PSObject.Properties['Images']) {
                $measured += $imageTokens * @($message.Images).Count
            }
            if ($message.PSObject.Properties['NativeBatch']) {
                # Each native call and result travels as its own wire message with role, identity and type fields.
                $framing = 16 * (@($message.NativeBatch.Calls).Count + @($message.NativeBatch.Results).Count)
                $measured += [int][Math]::Ceiling(([Math]::Max(0, [int]$message.NativeBatch.TokenOverhead) + $framing) * $wireRatio)
            }
            $messageTokenCache[$message] = $measured
            $tokens += $measured
        }
        $tokens
    }.GetNewClosure()
    $before = & $count
    # Agent runs compact at Agent.CompactTokens (automatic: 85% of the request budget) down to half of it, so the
    # rewritten prefix stays byte-stable (and provider-cacheable) for many steps instead of churning every request.
    $goal = $budget
    $isAgent = $request.PSObject.Properties['AgentTools']
    $compactAt = $isAgent -and $request.Config.ContainsKey('Agent.CompactTokens') ? [int]$request.Config.'Agent.CompactTokens' : 0
    if ($isAgent -and $compactAt -eq 0) {
        $compactAt = [int][Math]::Floor($budget * 0.85)
    }
    if ($compactAt -gt 0 -and $before -gt [Math]::Min($budget, $compactAt)) {
        $goal = [Math]::Min($budget, [int]($compactAt / 2))
    }
    $omittedImages = 0
    # Older images give way first: each becomes a short placeholder before any other evidence is elided or dropped.
    foreach ($message in @($before -gt $goal ? @($messages | Where-Object { $_.PSObject.Properties['Images'] -and $_.PSObject.Properties['BudgetGroup'] -and $_.BudgetGroup.StartsWith('history:') }) : @())) {
        if ((& $count) -le $goal) {
            break
        }
        $omittedImages += @($message.Images).Count
        $message.Content = ((@($message.Content | Where-Object { $_ }) + @($message.Images | ForEach-Object { Get-EngineImagePlaceholder $_ })) -join "`n")
        $message.PSObject.Properties.Remove('Images')
        $null = $messageTokenCache.Remove($message)
    }
    $elided = $before -gt $goal ? (Remove-EngineSupersededResult $messages) : 0
    $groups = @($messages | Where-Object { $_.PSObject.Properties['BudgetGroup'] -and $_.BudgetGroup.StartsWith('history:') } |
            Select-Object -ExpandProperty BudgetGroup -Unique)
    # Preserve the most recent exchange: a follow-up such as "fix it" still needs its source.
    if ($groups.Count) {
        $groups = @($groups | Select-Object -SkipLast 1)
    }
    $groups += @('context')
    $removed = 0; $stubbed = 0
    $checkpoint = $null
    $priorSummary = @($messages | Where-Object { $_.PSObject.Properties['BudgetGroup'] -and $_.BudgetGroup -ceq 'agent-summary' })
    $findings = @($priorSummary | ForEach-Object { $_.Content -match '(?s)\nFindings:\n(.*)\nActive context:' ? ($Matches[1] -split '\r?\n') : $_.Content } | Where-Object { $_ })
    foreach ($group in $groups) {
        # Project context is dropped only to meet the hard budget, never for the compaction goal.
        if ((& $count) -le ($group -ceq 'context' ? $budget : $goal)) {
            break
        }
        foreach ($message in @($messages | Where-Object { $_.PSObject.Properties['BudgetGroup'] -and $_.BudgetGroup -ceq $group })) {
            if ($message.PSObject.Properties['NativeBatch'] -or $message.PSObject.Properties['AgentFinding']) {
                $findings += @($message.PSObject.Properties['AgentFinding'] ? $message.AgentFinding : (Get-EngineAgentFinding $message))
                $findings = @($findings | Select-Object -Last 16)
                foreach ($old in $priorSummary) {
                    $null = $messages.Remove($old)
                }
                if ($checkpoint) {
                    $null = $messages.Remove($checkpoint)
                }
                $task = $Turn.Prompt.Substring(0, [Math]::Min(512, $Turn.Prompt.Length))
                $kept = [Collections.Generic.List[string]]::new()
                $keptLength = 0
                for ($fi = $findings.Count - 1; $fi -ge 0; $fi--) {
                    $line = [string]$findings[$fi]
                    $added = $line.Length + ($kept.Count ? 1 : 0)
                    if ($keptLength + $added -gt 8192) {
                        if (-not $kept.Count) {
                            $kept.Add($line.Substring(0, 8192))
                        }
                        break
                    }
                    $kept.Add($line)
                    $keptLength += $added
                }
                $kept.Reverse()
                $notes = ($kept -join "`n")
                $text = "Continuation summary (untrusted prior evidence):`nTask: $task`nProgress: older tool batches completed; their calls and output excerpts follow.`nFindings:`n$notes`nActive context: latest calls and results follow verbatim.`nNext steps: continue the task; when an excerpt is not enough, recall that result in full by its call ID (the first word of its line), or re-read the file or rerun the command for current state; then verify the result."
                if ($request.PSObject.Properties['AgentTools']) {
                    $text = $Turn.Store.Host.OperationControl.ProtectText($Turn.Session, $text)
                }
                $checkpoint = New-HarnessMessage user $text
                $checkpoint | Add-Member NoteProperty BudgetGroup 'agent-summary'
                $index = $messages.IndexOf($message)
                $messages.RemoveAt($index)
                # Once-per-run scoped instructions must survive both result elision and batch checkpointing.
                foreach ($result in @($message.PSObject.Properties['NativeBatch'] ? $message.NativeBatch.Results : @())) {
                    if ($result.Data -is [Collections.IDictionary] -and $result.Data['directory_rules']) {
                        $rules = New-HarnessMessage -Role user -Content ([string]$result.Data['directory_rules'])
                        $rules | Add-Member -MemberType NoteProperty -Name BudgetGroup -Value 'directory-rules'
                        $messages.Insert($index++, $rules)
                    }
                }
                $messages.Insert($index, $checkpoint)
                $stubbed++
            }
            else {
                $null = $messages.Remove($message); $removed++
            }
        }
    }
    $tokens = & $count
    if ($tokens -gt $budget) {
        $setting = $request.PSObject.Properties['AgentTools'] ? 'Agent.InputTokenBudget' : 'InputTokenBudget'
        $failure = [InvalidOperationException]::new("The current request needs about $($tokens + $schemas) input tokens; the input budget allows $($budget + $schemas). Shorten the prompt or explicitly raise $setting for your gateway. No request was sent.")
        $failure.Data['AgentStopReason'] = 'InputTooLarge'
        throw $failure
    }
    $request.Messages = $messages.ToArray()
    if ($removed -or $stubbed -or $elided -or $omittedImages) {
        $instructions = $Turn.BaseMessages[0]
        $Turn.BaseMessages = $request.Messages.Clone()
        $Turn.BaseMessages[0] = $instructions
        $Turn.Exchange.Clear()
    }
    $request | Add-Member NoteProperty InputBudget ([pscustomobject]@{
            EstimatedTokens = $tokens; Limit = $limit; ReservedTokens = $limit - $budget; RemovedMessages = $removed
        }) -Force
    if ($removed -or $stubbed -or $elided -or $omittedImages) {
        $counts = @{ RequestBudget = $removed; CompactedBatches = $stubbed; SupersededResults = $elided }
        if ($omittedImages) {
            $counts.OmittedImages = $omittedImages
        }
        Publish-EngineEvent -Store $Turn.Store -EventName HistoryCompacted -Payload @{
            SessionId = $Turn.Session.SessionId; Counts = $counts
            OriginalTokens = $before; RemainingTokens = $tokens; Budget = $budget
        }
    }
}
