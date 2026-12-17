#Requires -Version 7.6
Import-Module (Join-Path $PSScriptRoot '../../Modules/PwshHarness.ProviderWire/PwshHarness.ProviderWire.psd1') -Scope Local
foreach ($block in Get-ProviderWireScriptBlock) {
    . $block
}
function Set-OpenAIStreamActivity {
    # Tells the frontend what a silent stream is producing (tool arguments or reasoning), at most four times a second.
    [CmdletBinding()]
    param($Context, [hashtable]$Activity, $ToolCalls, [bool]$Tool, [switch]$Clear)
    if (-not $Context.State -or -not (Get-Variable Events -Scope Script -ErrorAction Ignore)) {
        return
    }
    $text = ''
    if (-not $Clear) {
        $call = $Tool -and $ToolCalls -and $ToolCalls.Count ? @($ToolCalls.Values)[-1] : $null
        $text = if ($call) {
            $name = $call.Name -cin @($Context.AgentTools.Name) ? $call.Name : 'tool call'
            'writing {0} {1:0.0} KB' -f $name, ($call.Arguments.Length / 1KB)
        }
        else {
            'reasoning'
        }
    }
    $now = [Environment]::TickCount64
    if ($text -ceq $Activity.Text -or (-not $Clear -and $Activity.Text -and $now - $Activity.At -lt 250)) {
        return
    }
    $Activity.Text = $text; $Activity.At = $now
    try {
        $script:Events.Status($Context.State, 'activity', $text)
    }
    catch {
        Write-Verbose "Stream activity status was not shown: $($_.Exception.Message)"
    }
}
function Invoke-OpenAIHttpProvider {
    [CmdletBinding()]
    param([object]$Context, [scriptblock]$OnToken, [System.Threading.CancellationToken]$CancellationToken)
    $config = $Context.Config
    $agent = [bool]($Context.PSObject.Properties['AgentTools'] -and $Context.AgentTools)
    $managedRetry = $Context.PSObject.Properties['AgentRetryManaged'] -and $Context.AgentRetryManaged
    $reasoningCache = $null
    $model = $Context.Model ? $Context.Model : $config.Model
    $cacheKey = $Context.PSObject.Properties['ProviderCacheKey'] -and $Context.ProviderCacheKey ? $Context.ProviderCacheKey : $Context.State
    if ($Context.State) {
        $scope = $config.BaseUrl + '|' + $model
        if (-not $script:ReasoningTurns.TryGetValue($cacheKey, [ref]$reasoningCache) -or -not (Test-OpenAIReasoningScope -Scope $reasoningCache.Scope -BaseUrl $config.BaseUrl -Model $model)) {
            $null = $script:ReasoningTurns.Remove($cacheKey)
            $reasoningCache = @{ Scope = $scope; Turns = @{} }
            $script:ReasoningTurns.Add($cacheKey, $reasoningCache)
        }
    }
    $modelProfile = $Context.PSObject.Properties['Profile'] ? $Context.Profile : $null
    $requireReasoning = $false
    if ($agent -and $modelProfile) {
        $matchesProfileModel = -not ($modelProfile.PSObject.Properties['Model'] -and $modelProfile.Model) -or ($model -imatch ('(^|/)' + [regex]::Escape([string]$modelProfile.Model) + '(?:$|-)'))
        if ($modelProfile.PSObject.Properties['RequireReasoning']) {
            $requireReasoning = [bool]$modelProfile.RequireReasoning -and $matchesProfileModel
        }
        elseif ($modelProfile.PSObject.Properties['Model'] -and $modelProfile.Model -and $modelProfile.ReasoningEffort) {
            $requireReasoning = $matchesProfileModel -and $modelProfile.Presentation -ceq 'flash'
        }
    }
    $uri = Get-OpenAIGatewayUri $config.BaseUrl '/v1/chat/completions'
    $toolScope = $uri.AbsoluteUri + '|' + $model
    $reasoningScopes = $Context.State -and $Context.State.PSObject.Properties['ReasoningEffortUnsupportedScopes'] ? $Context.State.ReasoningEffortUnsupportedScopes : $null
    $reasoningDisabled = -not $requireReasoning -and $reasoningScopes -and $reasoningScopes.Contains($toolScope)
    $toolScopes = $Context.State -and $Context.State.PSObject.Properties['ToolsApiUnsupportedScopes'] ? $Context.State.ToolsApiUnsupportedScopes : $null
    $toolsDisabled = -not $config.UseToolsApi -or ($Context.State -and
        $Context.State.PSObject.Properties['ToolsApiUnsupportedFor'] -and
        $Context.State.ToolsApiUnsupportedFor -ceq $toolScope) -or ($toolScopes -and $toolScopes.Contains($toolScope))
    $key = Get-OpenAIRequestApiKey -Config $config -Uri $uri -SecureKey $(if (Get-Variable Credentials -Scope Script -ErrorAction Ignore) {
            $script:Credentials.Get($Context.State, $config)
        }) -SavedKeyReader { if (Get-Variable Credentials -Scope Script -ErrorAction Ignore) {
            $script:Credentials.GetSaved($Context.State, $config)
        } }
    $redact = $key ? (Get-HarnessSecretPattern $key) : [string[]]@()
    $privatePatterns = @(Get-OpenAIPrivatePattern -Cache $reasoningCache)
    $client = Get-OpenAIHttpClient
    $linked = [Threading.CancellationTokenSource]::CreateLinkedTokenSource($CancellationToken)
    $requestTimeout = $agent ? ($config.'Agent.RequestTimeoutSeconds' ? $config.'Agent.RequestTimeoutSeconds' : 600) : $config.TimeoutSeconds
    $script:Clock.CancelAfter($linked, $requestTimeout * 1000)
    $token = $linked.Token
    $request = $null
    $response = $null
    $reader = $null
    $stream = $null
    $observations = [Collections.Generic.List[object]]::new()
    $attemptBodies = [Collections.Generic.List[string]]::new()
    $usage = $null
    $generationIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $activity = @{ Text = ''; At = 0L }
    $progress = $agent ? @{ Clock = $script:Clock.Elapsed(); Last = 0.0; First = $true; FirstByteLimit = $config.TimeoutSeconds; Limit = $config.'Agent.StreamIdleSeconds' ? $config.'Agent.StreamIdleSeconds' : 60 } : $null
    $toolCalls = @{}
    $googleParts = @()
    $reasoning = @{}
    try {
        for ($attempt = 0; ; $attempt++) {
            $output = $null
            $attemptCancellation = [Threading.CancellationTokenSource]::CreateLinkedTokenSource($token)
            $attemptToken = $attemptCancellation.Token
            try {
                $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, $uri)
                # HTTP/2 over TLS when the gateway offers it; HTTP/1.1 otherwise (always for plain-HTTP local gateways).
                $request.Version = [Net.HttpVersion]::Version20
                $request.VersionPolicy = [Net.Http.HttpVersionPolicy]::RequestVersionOrLower
                if (-not [string]::IsNullOrEmpty($key)) {
                    $authorization = $null
                    if (-not [Net.Http.Headers.AuthenticationHeaderValue]::TryParse("Bearer $key", [ref]$authorization)) {
                        throw 'API key is not a valid HTTP Bearer credential.'
                    }
                    $request.Headers.Authorization = $authorization
                }
                if ($Context.State -and $uri.Host -eq 'openrouter.ai' -and [string]$Context.State.SessionId -cmatch '^[0-9a-f]{32}$') {
                    # OpenRouter keeps a session on the upstream provider that holds its prompt cache.
                    $null = $request.Headers.TryAddWithoutValidation('x-session-id', [string]$Context.State.SessionId)
                }
                $request.Headers.Accept.ParseAdd('text/event-stream')
                $wireBody = New-OpenAIRequestBody $Context -DisableReasoning:$reasoningDisabled -DisableTools:$toolsDisabled
                $outputLimit = $config.MaxTokens
                if ($Context.PSObject.Properties['BeforeRequest'] -and $Context.BeforeRequest) {
                    $previousUsage = $observations.Count ? (ConvertFrom-OpenAIWireUsage $observations[-1].Usage) : $null
                    $null = & $Context.BeforeRequest $wireBody $previousUsage
                }
                if ($config.MaxTokens -ne $outputLimit) {
                    $wireBody = New-OpenAIRequestBody $Context -DisableReasoning:$reasoningDisabled -DisableTools:$toolsDisabled
                }
                $request.Content = [Net.Http.StringContent]::new($wireBody, [Text.Encoding]::UTF8, 'application/json')
                $estimate = $Context.PSObject.Properties['EstimateWireTokens'] ? $Context.EstimateWireTokens : { param([string]$Text) [Math]::Ceiling($Text.Length / 4) }
                $rateWait = Get-OpenAIRateWait -Origin $uri.Authority -Tokens ([long](& $estimate $wireBody))
                if ($rateWait -gt 0) {
                    $activity.Text = 'rate limit: gateway token window refills in {0:0}s' -f $rateWait; $activity.At = [Environment]::TickCount64
                    if ($Context.State -and (Get-Variable Events -Scope Script -ErrorAction Ignore)) {
                        try {
                            $script:Events.Status($Context.State, 'activity', $activity.Text)
                        }
                        catch {
                            Write-Verbose "Rate limit status was not shown: $($_.Exception.Message)"
                        }
                    }
                    Wait-OpenAIBackoff -Seconds $rateWait -CancellationToken $attemptToken -Context $Context
                    Set-OpenAIStreamActivity -Context $Context -Activity $activity -Clear
                }
                $usage = $null
                $generationIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
                $attemptBodies.Add($wireBody)
                $observations.Add(@{ OutputBytes = 0L; OutputChunks = 0; Usage = $null; GenerationIds = $generationIds; ReservedTokens = ($Context.PSObject.Properties['LastReservation'] ? $Context.LastReservation : 0) })
                if ($progress) {
                    $progress.Clock.Restart(); $progress.Last = 0.0; $progress.First = $true; $progress.Thinking = $false
                }
                $response = Wait-OpenAITask -Task ($client.SendAsync($request,
                        [Net.Http.HttpCompletionOption]::ResponseHeadersRead,
                        $attemptToken)) -CancellationToken $attemptToken -Context $Context -Progress $progress
                $statusCode = [int]$response.StatusCode
                $observations[-1].HttpStatusCode = $statusCode
                Update-OpenAIRateWindow -Origin $uri.Authority -Response $response
                $observations[-1].HeadersMs = $progress ? $progress.Clock.ElapsedMilliseconds : $null
                if (-not $response.IsSuccessStatusCode) {
                    $body = Read-OpenAIErrorBody -Response $response -Context $Context -CancellationToken $attemptToken -Redact $redact -Progress $progress
                    try {
                        $observed = ConvertFrom-OpenAISseEvent @($body) -Redact $redact -PrivatePatterns $privatePatterns
                        $usage = $observed.Usage
                        if ($observed.Raw.id) {
                            $null = $generationIds.Add([string]$observed.Raw.id)
                        }
                    }
                    catch {
                        $cause = $_.Exception.GetBaseException()
                        $usage = $cause.Data['Usage']
                        foreach ($id in $cause.Data['GenerationIds']) {
                            $null = $generationIds.Add([string]$id)
                        }
                    }
                    $observations[-1].Usage = $usage
                }
                if (-not $response.IsSuccessStatusCode) {
                    $message = Protect-OpenAIPrivateText -Text (Protect-HarnessText $body $redact) -PrivatePatterns $privatePatterns
                    $upstreamDetail = ''
                    try {
                        $errorBody = Protect-OpenAIProviderData ($body | ConvertFrom-Json -AsHashtable) $redact -PrivatePatterns $privatePatterns
                        $message = Protect-OpenAIProviderData $errorBody $redact -PropertyNames -PrivatePatterns $privatePatterns | ConvertTo-Json -Depth 30 -Compress
                        if ($errorBody.ContainsKey('error')) {
                            $message = if ($errorBody.error -is [System.Collections.IDictionary]) {
                                $errorBody.error.message
                            }
                            else {
                                $errorBody.error
                            }
                            $upstream = $null
                            $details = [ordered]@{}
                            if ($errorBody.error -is [Collections.IDictionary] -and $errorBody.error.metadata -is [Collections.IDictionary]) {
                                $upstream = $errorBody.error.metadata.raw
                                if ($errorBody.error.metadata.provider_name -is [string]) {
                                    $details.provider = $errorBody.error.metadata.provider_name
                                }
                            }
                            if ($upstream -is [string] -and $upstream.Length -le 65536) {
                                try {
                                    $upstream = $upstream | ConvertFrom-Json -AsHashtable -ErrorAction Stop
                                }
                                catch {
                                    $upstream = $null
                                }
                            }
                            if ($upstream -is [Collections.IDictionary]) {
                                $upstream = $upstream.error -is [Collections.IDictionary] ? $upstream.error : $upstream
                                foreach ($name in @('code', 'status', 'message')) {
                                    if ($upstream[$name] -is [string] -or $upstream[$name] -is [ValueType]) {
                                        $details[$name] = $upstream[$name]
                                    }
                                }
                            }
                            if ($details.Count) {
                                $detail = Protect-OpenAIPrivateText -Text (Protect-HarnessText ($details | ConvertTo-Json -Depth 3 -Compress) $redact) -PrivatePatterns $privatePatterns
                                $upstreamDetail = ' | Upstream: ' + $detail.Substring(0, [Math]::Min(1024, $detail.Length))
                            }
                        }
                    }
                    catch {
                        # Never expose a partial JSON envelope's private metadata as free text.
                        $message = $body -match '^[\s\uFEFF]*(\{|\[|data:)' ? 'Gateway returned incomplete or invalid JSON.' : (Protect-OpenAIPrivateText -Text (Protect-HarnessText $body $redact) -PrivatePatterns $privatePatterns)
                    }
                    if ($statusCode -in @(400, 404, 422) -and -not $toolsDisabled -and
                        [string]$message -match '(?i)\b(tools?|tool_choice|function calling)\b' -and
                        [string]$message -match '(?i)(unsupported|not supported|not support|disabled|not enabled|unknown|not allowed|unrecognized|unexpected)') {
                        $toolsDisabled = $true
                        if ($Context.State) {
                            if ($null -eq $toolScopes) {
                                $toolScopes = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
                                $Context.State | Add-Member -MemberType NoteProperty -Name ToolsApiUnsupportedScopes -Value $toolScopes
                            }
                            $null = $toolScopes.Add($toolScope)
                            $Context.State | Add-Member NoteProperty ToolsApiUnsupportedFor $toolScope -Force
                        }
                        Write-Warning 'Gateway rejected native tools; using the text workflow for this endpoint/model in this session.'
                        $attempt--
                        continue
                    }
                    if ($statusCode -in @(400, 422) -and -not $requireReasoning -and -not $reasoningDisabled -and
                        $Context.PSObject.Properties['Profile'] -and $Context.Profile -and $Context.Profile.ReasoningEffort -and
                        [string]$message -match 'reasoning_effort') {
                        $reasoningDisabled = $true
                        if ($Context.State) {
                            if ($null -eq $reasoningScopes) {
                                $reasoningScopes = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
                                $Context.State | Add-Member -MemberType NoteProperty -Name ReasoningEffortUnsupportedScopes -Value $reasoningScopes
                            }
                            $null = $reasoningScopes.Add($toolScope)
                            $Context.State.ReasoningEffortUnsupported = $true
                            if (-not $Context.State.ReasoningWarningShown) {
                                Write-Warning 'Gateway rejected reasoning_effort; disabled for this endpoint/model in this session (OpenAI-compatible endpoint support is unverified).'
                                $Context.State.ReasoningWarningShown = $true
                            }
                        }
                        $attempt--
                        continue
                    }
                    # Replace the secret even when a faulty gateway reflects it.
                    $message = Protect-HarnessText ([string]$message + $upstreamDetail) $redact
                    $httpFailure = [InvalidOperationException]::new("HTTP $statusCode`: $message")
                    $httpFailure.Data['ProviderStatusCode'] = $statusCode
                    $httpFailure.Data['FailureOrigin'] = 'ProviderResponse'
                    $delayAttempt = $managedRetry -and $Context.PSObject.Properties['AgentRetryAttempt'] ? $Context.AgentRetryAttempt : $attempt
                    $httpFailure.Data['RetryDelaySeconds'] = Get-OpenAIRetryDelay -Response $response -Attempt $delayAttempt -Config $config
                    $httpFailure.Data['RetryAfterProvided'] = $null -ne $response.Headers.RetryAfter
                    if ($agent -and (Test-OpenAITransientFailure $httpFailure)) {
                        $httpFailure.Data['AgentStopReason'] = 'ProviderStall'
                    }
                    throw $httpFailure
                }
                $mediaType = if ($response.Content.Headers.ContentType) {
                    $response.Content.Headers.ContentType.MediaType
                }
                else {
                    ''
                }
                if ($mediaType -eq 'application/json') {
                    $body = Wait-OpenAITask -Task ($response.Content.ReadAsStringAsync($attemptToken)) -CancellationToken $attemptToken -Context $Context -Progress $progress
                    if (-not $agent) {
                        $null = ConvertFrom-OpenAISseEvent @($body) -Redact $redact
                        throw 'Expected an SSE stream; gateway returned JSON.'
                    }
                    if ([Text.Encoding]::UTF8.GetByteCount($body) -gt 8388608) {
                        $limitFailure = [IO.InvalidDataException]::new('Agent response exceeds 8 MiB.')
                        $limitFailure.Data['AgentStopReason'] = 'InvalidToolCall'
                        throw $limitFailure
                    }
                    try {
                        $complete = ConvertFrom-OpenAISseEvent @($body) -Redact $redact -Agent -PrivateWire
                    }
                    catch {
                        if (-not $_.Exception.GetBaseException().Data['ToolCallRepair']) {
                            throw
                        }
                        $complete = $null
                    }
                    if ($complete) {
                        $usage = $complete.Usage
                        $observations[-1].Usage = $usage
                        if ($complete.Raw.id) {
                            $null = $generationIds.Add((Protect-HarnessText ([string]$complete.Raw.id) $redact))
                        }
                        Set-OpenAIAttemptUpstream -Attempt $observations[-1] -Raw $complete.Raw
                        foreach ($choice in $complete.Raw.choices) {
                            if ($choice.message) {
                                $choice.delta = $choice.message
                                $choice.Remove('message')
                                $index = 0
                                foreach ($call in $choice.delta.tool_calls) {
                                    if ($call -is [Collections.IDictionary]) {
                                        $call.index = $index++
                                    }
                                }
                            }
                        }
                        $reader = [IO.StringReader]::new("data: $($complete.Raw | ConvertTo-Json -Depth 30 -Compress)`n`ndata: [DONE]`n`n")
                    }
                    else {
                        # Keep duplicate-key JSON intact for the same safe repair path as SSE.
                        $framed = [regex]::Replace($body, '\r\n|\r|\n', "`ndata: ")
                        $reader = [IO.StringReader]::new("data: $framed`n`ndata: [DONE]`n`n")
                    }
                }
                else {
                    $stream = Wait-OpenAITask -Task ($response.Content.ReadAsStreamAsync($attemptToken)) -CancellationToken $attemptToken -Context $Context -Progress $progress
                    # StreamReader holds its UTF-8 decoder across arbitrary network chunk boundaries.
                    $reader = [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($false, $true), $true, 4096, $true)
                }
                $data = [Collections.Generic.List[string]]::new()
                $output = New-OpenAIStreamOutput -Context $Context -Callback $OnToken -Token $token
                $text = $output.Text
                $redaction = @{ Pending = ''; Patterns = @($redact | Where-Object { $_ }) }
                $done = $false
                $finishReason = ''
                $toolCalls = @{}
                $messageSignature = ''
                $googleParts = [Collections.Generic.List[object]]::new()
                $googleState = @{ Thought = $false; Tracked = $false; Protected = $false; Bytes = 0 }
                $toolRepair = ''
                $toolRepairKind = ''
                $toolRepairMessage = 'Native tools are unavailable. Return a complete text proposal using the current workflow.'
                $reasoning = [Collections.Specialized.OrderedDictionary]::new()
                $lines = New-OpenAIStreamLineState
                while (-not $done) {
                    $line = Read-OpenAIBoundedStreamLine -Reader $reader -State $lines -CancellationToken $attemptToken -Context $Context -Progress $progress -Output $output -Agent:$agent
                    if ($null -eq $line -or $line -eq '') {
                        if ($data.Count) {
                            try {
                                if ($data -match '"error"\s*:') {
                                    $privatePatterns = @(Get-OpenAIPrivatePattern -Cache $reasoningCache -Calls $toolCalls -Parts $googleParts -Details $reasoning)
                                }
                                $eventName = ConvertFrom-OpenAISseEvent $data.ToArray() -Redact $redact -Agent:$agent -PrivatePatterns $privatePatterns -PrivateWire
                            }
                            catch {
                                if (-not $agent -or -not $_.Exception.GetBaseException().Data['ToolCallRepair']) {
                                    throw
                                }
                                if (-not $toolRepair) {
                                    $repair = Get-OpenAIToolRepair -Exception $_.Exception
                                    $toolRepairKind = $repair.Kind
                                    $toolRepair = $toolsDisabled -and $repair.Kind -cne 'ProtectedCredential' ? $toolRepairMessage : $repair.Message
                                }
                                $data.Clear()
                                continue
                            }
                            $data.Clear()
                            if ($eventName.Usage) {
                                $usage = $eventName.Usage
                                $observations[-1].Usage = $usage
                            }
                            if ($eventName.Raw.id) {
                                $null = $generationIds.Add((Protect-HarnessText ([string]$eventName.Raw.id) $redact))
                            }
                            Set-OpenAIAttemptUpstream -Attempt $observations[-1] -Raw $eventName.Raw
                            if (-not $toolRepair) {
                                try {
                                    Add-OpenAIToolDelta -Calls $toolCalls -StreamEvent $eventName -Enabled (-not $toolsDisabled) -Agent:$agent
                                    Add-OpenAIGooglePart -Parts $googleParts -State $googleState -StreamEvent $eventName -Calls $toolCalls -Redact $redact
                                }
                                catch {
                                    if (-not $agent) {
                                        throw
                                    }
                                    $eventName.Text = ''
                                    $repair = Get-OpenAIToolRepair -Exception $_.Exception
                                    $toolRepairKind = $repair.Kind
                                    $toolRepair = $toolsDisabled -and $repair.Kind -cne 'ProtectedCredential' ? $toolRepairMessage : $repair.Message
                                }
                            }
                            if ($agent -and $eventName.Raw) {
                                Add-OpenAIReasoningDetail $reasoning $eventName
                            }
                            $toolProgress = @($eventName.Raw.choices.delta.tool_calls | Where-Object { $_ -and ($_.id -or $_.function.name -or $_.function.arguments) }).Count
                            $reasoningProgress = @($eventName.Raw.choices.delta.reasoning_details | Where-Object { $_ -and ($_.text -or $_.summary -or $_.data -or $_.signature) }).Count
                            # Accepted hidden thought content is model output even though public Text is empty.
                            # Signature-only metadata, usage and empty chunks do not renew the idle allowance.
                            $thoughtProgress = -not $toolRepair -and $googleState.Thought -and $eventName.Raw -and @($eventName.Raw.choices | Where-Object {
                                    $_ -is [Collections.IDictionary] -and (-not $_.ContainsKey('index') -or $_.index -eq 0) -and $_['delta'] -is [Collections.IDictionary] -and
                                    $_['delta']['content'] -is [string] -and $_['delta']['content'].Length
                                }).Count
                            if ($eventName.Text -or $toolProgress -or $reasoningProgress -or $thoughtProgress -or $eventName.Raw.choices.delta.reasoning) {
                                $observations[-1].OutputBytes += [Text.Encoding]::UTF8.GetByteCount(($eventName.Raw.choices.delta | ConvertTo-Json -Depth 30 -Compress))
                                $observations[-1].OutputChunks++
                                if ($progress) {
                                    if ($observations[-1].OutputChunks -eq 1) {
                                        $observations[-1].FirstChunkMs = $progress.Clock.ElapsedMilliseconds
                                    }
                                    $observations[-1].LastChunkMs = $progress.Clock.ElapsedMilliseconds
                                }
                            }
                            if ($progress -and ($eventName.Text -or $eventName.FinishReason -or $toolProgress -or $reasoningProgress -or $thoughtProgress -or $eventName.Raw.choices.delta.reasoning)) {
                                $progress.Last = $progress.Clock.Elapsed.TotalSeconds
                                $progress.First = $false
                                $progress.Thinking = -not ($eventName.Text -or $eventName.FinishReason -or $toolProgress)
                            }
                            if ($agent -and ($toolProgress -or $reasoningProgress -or $thoughtProgress -or $eventName.Raw.choices.delta.reasoning)) {
                                Set-OpenAIStreamActivity -Context $Context -Activity $activity -ToolCalls $toolCalls -Tool ([bool]$toolProgress)
                            }
                            if ($agent -and $OnToken -and $toolProgress) {
                                Publish-OpenAIStreamText $output -Force
                                $null = Invoke-OpenAIClientCallback -Callback $OnToken -Arguments @('', $Context.State) -CancellationToken $token
                            }
                            if ($eventName.FinishReason) {
                                $finishReason = $eventName.FinishReason
                            }
                            if ($eventName.Text) {
                                $fragment = Protect-OpenAIStreamingText $redaction $eventName.Text
                                Publish-OpenAIStreamText $output $fragment
                            }
                            $done = $eventName.Done
                        }
                        if ($null -eq $line) {
                            break
                        }
                    }
                    elseif ($progress -and $progress.Thinking -and $line.StartsWith(':')) {
                        # Gemini sends a function call whole once its arguments are generated, and can think without
                        # summaries: after reasoning, gateway keepalives show the generation is still open. The request
                        # deadline still bounds it; keepalives before any model output or after text do not count.
                        $progress.Last = $progress.Clock.Elapsed.TotalSeconds
                    }
                    elseif ($line.StartsWith('data:')) {
                        $value = $line.Substring(5)
                        if ($value.StartsWith(' ')) {
                            $value = $value.Substring(1)
                        }
                        $data.Add($value)
                    }
                }
                $fragment = Protect-OpenAIStreamingText $redaction '' -Final
                Publish-OpenAIStreamText $output $fragment -Force
                if (-not $done -and -not $finishReason) {
                    $failure = [IO.EndOfStreamException]::new('Provider stream ended before completion.')
                    $failure.Data['FailureOrigin'] = 'ProviderStream'; $failure.Data['AgentStopReason'] = 'ProviderStall'
                    throw $failure
                }
                $wireFinishReason = $finishReason
                if ($finishReason -ceq 'error') {
                    $streamFailure = [InvalidOperationException]::new('Provider stream ended with an error finish reason.')
                    $streamFailure.Data['ProviderStatusCode'] = 503
                    throw $streamFailure
                }
                $agentCalls = @()
                $proposal = ''
                if ($agent) {
                    if (-not $toolRepair) {
                        try {
                            $agentCalls = @(ConvertFrom-OpenAIAgentCall -Calls $toolCalls -FinishReason $finishReason -Redact $redact -Names @($Context.AgentTools.Name))
                        }
                        catch {
                            $repair = Get-OpenAIToolRepair -Exception $_.Exception
                            $toolRepairKind = $repair.Kind
                            $toolRepair = $toolsDisabled -and $repair.Kind -cne 'ProtectedCredential' ? $toolRepairMessage : $repair.Message
                        }
                    }
                }
                else {
                    $proposal = ConvertFrom-OpenAIToolProposal -Calls $toolCalls -FinishReason $finishReason -Redact $redact
                }
                $reasoningDetails = @($reasoning.Values)
                $parts = @($googleState.Tracked -and -not $toolRepair ? @(foreach ($part in $googleParts) {
                            @{ Thought = $part.Thought; Text = $part.Text.ToString(); Signature = $part.Signature }
                        }) : @())
                $messageSignature = -not $parts.Count -and -not $toolRepair -and $googleParts.Count ? $googleParts[0].Signature : ''
                $reasoningJson = ConvertTo-Json -InputObject $reasoningDetails -Depth 10 -Compress
                if ($reasoningJson -cne (Protect-HarnessText $reasoningJson $redact)) {
                    throw 'Reasoning details contain a known credential.'
                }
                # The exact call arguments also travel in ProviderData, so a restored session replays them byte for byte.
                $arguments = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
                $signatures = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
                $proposals = @()
                $proposalReplay = -not $agent -and $proposal -and -not @($toolCalls.Values | Where-Object {
                        -not $_.Id -or (Protect-HarnessText ($_.Id + $_.Arguments.ToString()) $redact) -cne ($_.Id + $_.Arguments.ToString())
                    }).Count -and @($toolCalls.Values.Id | Select-Object -Unique).Count -eq $toolCalls.Count
                if (-not $toolRepair -and ($agent -or $proposalReplay)) {
                    foreach ($call in $toolCalls.Values) {
                        $arguments[$call.Id] = $call.Arguments.ToString()
                        if ($call.Signature) {
                            $signatures[$call.Id] = $call.Signature
                        }
                    }
                }
                if ($proposalReplay -and ($signatures.Count -or $reasoningDetails.Count -or $messageSignature -or $parts.Count)) {
                    $proposals = @(foreach ($index in @($toolCalls.Keys | Sort-Object)) {
                            $call = $toolCalls[$index]
                            @{ Id = $call.Id; Proposal = (ConvertFrom-OpenAIToolProposal -Calls @{ 0 = $call } -FinishReason stop -Redact $redact) }
                        })
                }
                $providerTurn = (($reasoningDetails.Count -or $agentCalls.Count -or $messageSignature -or $parts.Count -or $proposals.Count) -and -not $toolRepair) ? [guid]::NewGuid().ToString('N') : ''
                if ($reasoningCache -and $providerTurn) {
                    $reasoningCache.Turns[$providerTurn] = @{ Details = $reasoningDetails; Text = $text.ToString(); Arguments = $arguments; Signatures = $signatures; MessageSignature = $messageSignature; GoogleParts = $parts; Proposals = $proposals }
                }
                $opaqueJson = $reasoningJson
                if ($signatures.Count) {
                    $opaqueJson += ConvertTo-Json -InputObject @($signatures.Values | ForEach-Object { @{ extra_content = @{ google = @{ thought_signature = $_ } } } }) -Depth 5 -Compress
                }
                if ($messageSignature -and -not $toolRepair) {
                    $opaqueJson += ConvertTo-Json -InputObject @{ extra_content = @{ google = @{ thought_signature = $messageSignature } } } -Depth 4 -Compress
                }
                if ($parts.Count) {
                    # Visible text is already budgeted by NativeBatch.Text; add hidden text and all part metadata.
                    $opaqueJson += ConvertTo-Json -InputObject @($parts | ForEach-Object { @{ Text = ($_.Thought ? $_.Text : ''); Thought = $_.Thought; Signature = $_.Signature } }) -Depth 5 -Compress
                }
                if ($proposals.Count) {
                    # Proposal history replays a native call and review receipt, not only its rendered answer.
                    $opaqueJson += ConvertTo-OpenAIWireJson @($proposals | ForEach-Object {
                            @{ id = $_.Id; name = 'prepare_powershell'; arguments = $arguments[$_.Id]
                                response = @{ status = 'proposal_returned_for_review'; proposal = $_.Proposal }
                            }
                        })
                }
                if ($proposal) {
                    Publish-OpenAIStreamText $output ("`n`n" + $proposal) -Force
                    $finishReason = 'stop'
                }
                if ($progress) {
                    $observations[-1].ElapsedMs = $progress.Clock.ElapsedMilliseconds; $observations[-1].LastChunkAgeMs = [int](1000 * ($progress.Clock.Elapsed.TotalSeconds - $progress.Last))
                }
                Complete-OpenAIGenerationUsage -Client $client -BaseUrl $config.BaseUrl -Key $key -Observations $observations -Context $Context
                Complete-OpenAIEstimatedUsage -Observations $observations -Bodies $attemptBodies -Context $Context
                return [pscustomobject]@{
                    Text               = $text.ToString()
                    Usage              = (ConvertFrom-OpenAIWireUsage (Get-OpenAIAttemptUsage $observations))
                    FinishReason       = $finishReason
                    # Numeric wire observations for opt-in diagnostics; no arguments or secrets.
                    WireFinishReason   = $wireFinishReason
                    NativeToolCalls    = $toolCalls.Count
                    ToolArgumentDeltas = [int](($toolCalls.Values | Measure-Object ArgumentDeltas -Sum).Sum)
                    Metadata           = New-HarnessFrozen @{ ProviderUsage = $usage; ProviderAttempts = @(ConvertTo-OpenAIUsageAttempt $observations); GenerationIds = @($observations | ForEach-Object { $_.GenerationIds } | Select-Object -Unique); Upstream = @($observations | ForEach-Object { $_['Upstream'] } | Where-Object { $_ } | Select-Object -Unique) -join ','; ToolCalls = $agentCalls; FinishReason = $wireFinishReason; ToolFallback = [bool]($agent -and $toolsDisabled)
                        ToolCallRepair = $toolRepair; ToolCallRepairKind = $toolRepairKind; ProviderData = ($providerTurn ? @{ Turn = $providerTurn; Arguments = ($proposals.Count ? @{} : $arguments); HadSignature = [bool]($signatures.Count -or $messageSignature -or @($parts | Where-Object Signature).Count) } : $null); ReasoningDetailCount = $reasoningDetails.Count; ReasoningDetailBytes = $reasoningDetails.Count ? [Text.Encoding]::UTF8.GetByteCount($reasoningJson) : 0
                        WireTokenOverhead = (($reasoningDetails.Count -or $signatures.Count -or $messageSignature -or $parts.Count) -and $Context.PSObject.Properties['EstimateWireTokens']) ? (& $Context.EstimateWireTokens $opaqueJson) : 0
                    }
                }
            }
            catch {
                $cause = $_.Exception.GetBaseException()
                if ($output -and -not $token.IsCancellationRequested -and $cause.Data['FailureOrigin'] -cne 'ClientCallback') {
                    try {
                        Publish-OpenAIStreamText $output -Force
                    }
                    catch {
                        $cause.Data['OutputCallbackFailure'] = $true
                    }
                }
                if ($managedRetry -or $token.IsCancellationRequested -or $attempt -ge $config.RetryCount -or -not (Test-OpenAITransientFailure $cause)) {
                    throw $cause
                }
                if ($cause.Data['Usage']) {
                    $usage = $cause.Data['Usage']
                }
                foreach ($id in $cause.Data['GenerationIds']) {
                    $null = $generationIds.Add([string]$id)
                }
                if ($observations.Count) {
                    $observations[-1].Usage = $usage
                    $observations[-1].FailureOrigin = $cause.Data['FailureOrigin'] ? $cause.Data['FailureOrigin'] : 'ProviderConnection'
                    $observations[-1].ProviderStatusCode = $cause.Data['ProviderStatusCode']
                }
                $delay = $cause.Data.Contains('RetryDelaySeconds') ? [double]$cause.Data['RetryDelaySeconds'] : (Get-OpenAIRetryDelay -Response $response -Attempt $attempt -Config $config)
            }
            finally {
                $attemptCancellation.Cancel()
                foreach ($resource in @($reader, $stream, $response, $request)) {
                    if ($resource) {
                        $resource.Dispose()
                    }
                }
                $reader = $stream = $response = $request = $null
                $attemptCancellation.Dispose()
            }
            Wait-OpenAIBackoff -Seconds ([Math]::Min($delay, $requestTimeout)) -CancellationToken $token -Context $Context
        }
    }
    catch {
        $cause = $_.Exception.GetBaseException()
        $privatePatterns = @(Get-OpenAIPrivatePattern -Cache $reasoningCache -Calls $toolCalls -Parts $googleParts -Details $reasoning)
        $failure = if ($CancellationToken.IsCancellationRequested) {
            [OperationCanceledException]::new('Request cancelled.', $CancellationToken)
        }
        elseif ($cause.Data['AgentStopReason'] -ceq 'CallbackFailure') {
            $localFailure = [InvalidOperationException]::new((Protect-OpenAIPrivateText -Text (Protect-HarnessText $cause.Message $redact) -PrivatePatterns $privatePatterns))
            $localFailure.Data['AgentStopReason'] = 'CallbackFailure'
            $localFailure
        }
        elseif ($cause.Data['AgentStopReason'] -in @('StreamStalled', 'ProviderStall')) {
            $safeMessage = Protect-OpenAIPrivateText -Text (Protect-HarnessText $cause.Message $redact) -PrivatePatterns $privatePatterns
            if ($safeMessage -cne $cause.Message) {
                $safeCause = [InvalidOperationException]::new($safeMessage)
                foreach ($name in @('AgentStopReason', 'FailureOrigin', 'TimeoutKind', 'ProviderStatusCode')) {
                    $safeCause.Data[$name] = $cause.Data[$name]
                }
                $safeCause
            }
            else {
                $cause
            }
        }
        elseif ($linked.IsCancellationRequested) {
            $timeout = [TimeoutException]::new($agent ? "Provider exceeded its absolute request limit of $requestTimeout seconds." : "Provider timed out after $requestTimeout seconds.")
            if ($agent) {
                $timeout.Data['AgentStopReason'] = 'ProviderStall'; $timeout.Data['TimeoutKind'] = 'Absolute'
            }
            $timeout
        }
        else {
            $errorCause = [InvalidOperationException]::new((Get-OpenAIProviderFailureMessage -Exception $_.Exception -Redact $redact -PrivatePatterns $privatePatterns))
            if ($cause.Data['AgentStopReason'] -in @('CostLimit', 'InvalidToolCall', 'RateLimit', 'Deadline')) {
                $errorCause.Data['AgentStopReason'] = $cause.Data['AgentStopReason']
            }
            elseif ($agent -and (Test-OpenAITransientFailure $cause)) {
                $errorCause.Data['AgentStopReason'] = 'ProviderStall'
            }
            if ($_.Exception.GetBaseException().Data.Contains('ProviderStatusCode')) {
                $errorCause.Data['ProviderStatusCode'] = $_.Exception.GetBaseException().Data['ProviderStatusCode']
            }
            foreach ($key in @('RetryDelaySeconds', 'RetryAfterProvided')) {
                if ($cause.Data.Contains($key)) {
                    $errorCause.Data[$key] = $cause.Data[$key]
                }
            }
            $errorCause
        }
        if ($cause.Data['Usage']) {
            $usage = $cause.Data['Usage']
        }
        foreach ($id in $cause.Data['GenerationIds']) {
            $null = $generationIds.Add([string]$id)
        }
        if ($observations.Count) {
            $observations[-1].Usage = $usage
        }
        $origin = if ($CancellationToken.IsCancellationRequested) {
            'CallerCancellation'
        }
        elseif ($cause.Data['FailureOrigin']) {
            $cause.Data['FailureOrigin']
        }
        elseif ($linked.IsCancellationRequested) {
            'RequestTimeout'
        }
        else {
            'Transport'
        }
        $failure.Data['FailureOrigin'] = $origin
        if ($cause.Data['OutputCallbackFailure'] -is [bool]) {
            $failure.Data['OutputCallbackFailure'] = $cause.Data['OutputCallbackFailure']
        }
        if ($cause.Data['ResponseLimitBytes'] -is [int]) {
            $failure.Data['ResponseLimitBytes'] = $cause.Data['ResponseLimitBytes']
        }
        if ($observations.Count) {
            $observations[-1].FailureOrigin = $origin
            $observations[-1].ProviderStatusCode = $failure.Data['ProviderStatusCode']
            $observations[-1].TimeoutKind = $failure.Data['TimeoutKind']
            if ($progress) {
                $observations[-1].ElapsedMs = $progress.Clock.ElapsedMilliseconds; $observations[-1].LastChunkAgeMs = [int](1000 * ($progress.Clock.Elapsed.TotalSeconds - $progress.Last))
            }
        }
        if (-not $CancellationToken.IsCancellationRequested) {
            Complete-OpenAIGenerationUsage -Client $client -BaseUrl $config.BaseUrl -Key $key -Observations $observations -Context $Context
            Complete-OpenAIEstimatedUsage -Observations $observations -Bodies $attemptBodies -Context $Context
        }
        $failure.Data['ProviderAttempts'] = New-HarnessFrozen @(ConvertTo-OpenAIUsageAttempt $observations)
        $failure.Data['GenerationIds'] = @($observations | ForEach-Object { $_.GenerationIds } | Select-Object -Unique)
        $usage = Get-OpenAIAttemptUsage $observations
        if ($usage) {
            $failure.Data['Usage'] = New-HarnessFrozen (ConvertFrom-OpenAIWireUsage $usage)
        }
        Set-OpenAIProviderUserError -Failure $failure -Config $config -Model ($Context.PSObject.Properties['Model'] -and $Context.Model ? [string]$Context.Model : [string]$config.Model)
        throw $failure
    }
    finally {
        Set-OpenAIStreamActivity -Context $Context -Activity $activity -ToolCalls $null -Tool $false -Clear
        $linked.Dispose()
        $key = $null
        $redact = $null
    }
}
