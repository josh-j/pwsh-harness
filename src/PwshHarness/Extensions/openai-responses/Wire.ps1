#Requires -Version 7.6
$script:OpenAIResponsesTurns = [Runtime.CompilerServices.ConditionalWeakTable[object, object]]::new()
function Get-OpenAIResponsesEndpoint {
    [CmdletBinding()]
    param($Config, [string]$Model)
    $base = $Config.BaseUrl ? [string]$Config.BaseUrl : 'https://api.openai.com'
    $uri = $null
    if (-not [uri]::TryCreate($base, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -cnotin @('https', 'http') -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or
        $Model -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._:/-]{0,127}\z') {
        throw 'Invalid OpenAI Responses BaseUrl or model.'
    }
    $root = $base.TrimEnd('/')
    [uri]($root + ($root -cmatch '/v1$' ? '' : '/v1') + '/responses')
}
function Initialize-OpenAIResponsesConnection {
    [CmdletBinding()]
    param($Context)
    if (-not $Context.Config.BaseUrl) {
        $Context.Config.BaseUrl = 'https://api.openai.com'
    }
    $environment = $Context.Config['OpenAIResponses.ApiKeyEnvironment'] ? $Context.Config['OpenAIResponses.ApiKeyEnvironment'] : 'OPENAI_API_KEY'
    $Context.Config.ApiKeyEnvironment = $environment
    $null = Get-OpenAIResponsesEndpoint -Config $Context.Config -Model $Context.Config.Model
    if (-not [Environment]::GetEnvironmentVariable($environment) -and -not (& $Context.HasCredential)) {
        if ($Context.Interactive) {
            & $Context.PromptCredential
        }
        if (-not (& $Context.HasCredential)) {
            throw "Supply -ApiKey, $environment (or OpenAIResponses.ApiKeyEnvironment), SecretName, or a saved origin-bound credential."
        }
    }
    [pscustomobject]@{ Prompted = $false }
}
function Get-OpenAIResponsesReplayCache {
    [CmdletBinding()]
    param($Context)
    $key = $Context.PSObject.Properties['ProviderCacheKey'] -and $Context.ProviderCacheKey ? $Context.ProviderCacheKey : $Context.State
    if (-not $key) {
        throw 'OpenAI Responses requests require a session replay identity.'
    }
    $scope = (Get-OpenAIResponsesEndpoint -Config $Context.Config -Model ($Context.Model ? $Context.Model : $Context.Config.Model)).AbsoluteUri
    $cache = $null
    if (-not $script:OpenAIResponsesTurns.TryGetValue($key, [ref]$cache) -or $cache.Scope -cne $scope) {
        $null = $script:OpenAIResponsesTurns.Remove($key)
        $cache = @{ Scope = $scope; Turns = @{} }
        $script:OpenAIResponsesTurns.Add($key, $cache)
    }
    return $cache
}
function Test-OpenAIResponsesReplayItem {
    [CmdletBinding()]
    param($Item)
    $Item -is [Collections.IDictionary] -and $Item.type -is [string] -and $(switch -CaseSensitive ($Item.type) {
            'message' {
                $Item.role -ceq 'assistant' -and $Item.content -is [Collections.IList] -and $Item.content.Count -eq 1 -and $Item.content[0] -is [Collections.IDictionary] -and
                $Item.content[0].type -ceq 'output_text' -and $Item.content[0].text -is [string] -and $Item.content[0].text.Length
            }
            'function_call' {
                $Item.call_id -is [string] -and $Item.name -is [string] -and $Item.arguments -is [string]
            }
            'reasoning' {
                ($Item.id -is [string] -or -not $Item.ContainsKey('id')) -and ($Item.encrypted_content -is [string] -or -not $Item.ContainsKey('encrypted_content'))
            }
            default {
                $false
            }
        })
}
function Invoke-OpenAIResponsesReplayHandoff {
    [CmdletBinding()]
    param([string]$Action, $State, $Data)
    $cache = $null
    if ($Action -ceq 'Export') {
        return $script:OpenAIResponsesTurns.TryGetValue($State, [ref]$cache) ? $cache : $null
    }
    if ($Action -cne 'Import' -or $Data -isnot [Collections.IDictionary] -or $Data.Scope -isnot [string] -or $Data.Turns -isnot [Collections.IDictionary]) {
        return
    }
    $json = ConvertTo-OpenAIWireJson $Data
    if ([Text.Encoding]::UTF8.GetByteCount($json) -gt 16777216 -or $Data.Turns.psbase.Count -gt 256) {
        throw 'OpenAI Responses replay handoff exceeds its bound.'
    }
    $copy = $json | ConvertFrom-Json -DateKind String -AsHashtable -Depth 30
    foreach ($turn in $copy.Turns.psbase.Values) {
        if ($turn -isnot [Collections.IDictionary] -or $turn.Items -isnot [Collections.IList] -or $turn.Text -isnot [string] -or @($turn.Items | Where-Object { -not (Test-OpenAIResponsesReplayItem -Item $_) }).Count) {
            throw 'Invalid OpenAI Responses replay handoff.'
        }
    }
    $null = $script:OpenAIResponsesTurns.Remove($State)
    $script:OpenAIResponsesTurns.Add($State, $copy)
}
function New-OpenAIResponsesRequestBody {
    [CmdletBinding()]
    param($Context, $Cache)
    $agent = [bool]($Context.PSObject.Properties['AgentTools'] -and $Context.AgentTools)
    $native = $agent -and $Context.Config.UseToolsApi
    # Reuse the host's closed tool declarations and neutral message projection; never send this compatible envelope.
    $canonical = New-OpenAIRequestBody -Context $Context -DisableTools:(-not $native) | ConvertFrom-Json -DateKind String -AsHashtable -Depth 30
    $assistant = @($canonical.messages | Where-Object role -CEQ 'assistant')
    $source = $Context.PSObject.Properties['AgentMessages'] ? @($Context.AgentMessages | Where-Object role -CEQ 'assistant') : @($Context.Messages | Where-Object { $_.Role -ceq 'assistant' -or $_.PSObject.Properties['NativeBatch'] -or ($_ -is [Collections.IDictionary] -and $_.ContainsKey('NativeBatch')) })
    if ($native -and $assistant.Count -ne $source.Count) {
        throw 'OpenAI Responses assistant replay projection changed.'
    }
    for ($a = 0; $native -and $a -lt $source.Count; $a++) {
        $message = $source[$a]
        if ($message.PSObject.Properties['NativeBatch'] -or ($message -is [Collections.IDictionary] -and $message.ContainsKey('NativeBatch'))) {
            $assistant[$a].provider_turn = $message.NativeBatch.ProviderData.Turn
        }
        elseif ($message -is [Collections.IDictionary] -and $message.ContainsKey('provider_turn')) {
            $assistant[$a].provider_turn = $message.provider_turn
        }
    }
    $items = [Collections.Generic.List[object]]::new()
    $instructions = [Collections.Generic.List[string]]::new()
    $calls = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $retained = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($message in $canonical.messages) {
        $text = [string]$message.content
        switch -CaseSensitive ($message.role) {
            'system' {
                $instructions.Add($text)
            }
            'tool' {
                if (-not $calls.Contains([string]$message.tool_call_id)) {
                    throw 'OpenAI Responses tool result has no matching call.'
                }
                $items.Add(@{ type = 'function_call_output'; call_id = [string]$message.tool_call_id; output = $text })
            }
            'assistant' {
                $turn = $native -and $message.provider_turn ? $Cache.Turns[$message.provider_turn] : $null
                $toolCalls = @($message.tool_calls | Where-Object { $_ })
                if ($turn -and $turn.Text -ceq $text) {
                    $null = $retained.Add([string]$message.provider_turn)
                    $replayCalls = @($turn.Items | Where-Object { $_.type -ceq 'function_call' })
                    if ($replayCalls.Count -ne $toolCalls.Count -or @(for ($i = 0; $i -lt $toolCalls.Count; $i++) {
                                if ($replayCalls[$i].call_id -cne $toolCalls[$i].id -or $replayCalls[$i].name -cne $toolCalls[$i].function.name) {
                                    $i
                                }
                            }).Count) {
                        throw 'OpenAI Responses replay call identity changed.'
                    }
                    $items.AddRange($turn.Items)
                    foreach ($call in $toolCalls) {
                        $null = $calls.Add([string]$call.id)
                    }
                    continue
                }
                # A resumed process has no private reasoning: keep the exchange as ordinary messages and calls.
                if ($text) {
                    $items.Add(@{ type = 'message'; role = 'assistant'; content = @(@{ type = 'output_text'; text = $text }) })
                }
                foreach ($call in $toolCalls) {
                    $items.Add(@{ type = 'function_call'; call_id = [string]$call.id; name = [string]$call.function.name; arguments = [string]$call.function.arguments })
                    $null = $calls.Add([string]$call.id)
                }
            }
            default {
                if ($message.content -is [Collections.IList]) {
                    # A user message with images: input_image parts with data URLs, then its text.
                    $parts = foreach ($part in $message.content) {
                        $part.type -ceq 'image_url' ? @{ type = 'input_image'; image_url = [string]$part.image_url.url } : @{ type = 'input_text'; text = [string]$part.text }
                    }
                    $items.Add(@{ type = 'message'; role = 'user'; content = @($parts) })
                }
                elseif ($text) {
                    $items.Add(@{ type = 'message'; role = 'user'; content = @(@{ type = 'input_text'; text = $text }) })
                }
            }
        }
    }
    foreach ($key in @($Cache.Turns.psbase.Keys)) {
        if (-not $retained.Contains($key)) {
            $Cache.Turns.Remove($key)
        }
    }
    $body = @{
        model = $Context.Model ? $Context.Model : $Context.Config.Model; input = $items.ToArray(); stream = $true; store = $false
        include = @('reasoning.encrypted_content'); max_output_tokens = $Context.Config.MaxTokens
    }
    $session = $Context.State.PSObject.Properties['SessionId'] ? [string]$Context.State.SessionId : ''
    if ($session) {
        # A one-way digest routes the prompt cache without revealing the local session id.
        $body.prompt_cache_key = 'pwsh-harness-' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($session))).Substring(0, 32).ToLowerInvariant()
    }
    if ($instructions.Count) {
        $body.instructions = $instructions -join "`n`n"
    }
    if ($canonical.reasoning_effort) {
        $body.reasoning = @{ effort = $canonical.reasoning_effort }
    }
    if ($canonical.tools) {
        $body.tools = @($canonical.tools | ForEach-Object { @{ type = 'function'; name = $_.function.name; description = $_.function.description; parameters = $_.function.parameters; strict = $false } })
        $body.tool_choice = $canonical.tool_choice -ceq 'none' ? 'none' : 'auto'
    }
    ConvertTo-OpenAIWireJson $body
}
function New-OpenAIResponsesResponseState {
    [CmdletBinding()]
    param()
    @{ Items = [Collections.Generic.List[object]]::new(); Open = @{}; Calls = @{}; Text = [Text.StringBuilder]::new(); Finish = ''; Repair = ''; RepairKind = ''; Usage = $null; Bytes = 0L; Chunks = 0; Progress = 0; Thinking = $false; ItemBytes = 0L }
}
function New-OpenAIResponsesWireFailure {
    [CmdletBinding()]
    param([string]$Message, [string]$Kind = 'InvalidNativeBatch')
    $failure = [IO.InvalidDataException]::new($Message)
    $failure.Data['ToolCallRepair'] = $true
    $failure.Data['ToolCallRepairKind'] = (Get-OpenAIToolRepair -Kind $Kind).Kind
    if ($failure.Data['ToolCallRepairKind'] -ceq 'ProtectedCredential') {
        $failure.Data['ProtectedCredential'] = $true
    }
    $failure
}
function ConvertFrom-OpenAIResponsesEvent {
    [CmdletBinding()]
    param([string]$Json, [hashtable]$State, [string[]]$Redact)
    $incoming = [Text.Encoding]::UTF8.GetByteCount($Json)
    if ($incoming -gt 8388608 - $State.Bytes) {
        throw 'OpenAI Responses response exceeds its bound.'
    }
    $document = $null
    try {
        $document = [Text.Json.JsonDocument]::Parse($Json)
        Assert-OpenAIToolJson -Value $document.RootElement
    }
    catch {
        $kind = $_.Exception.GetBaseException() -is [Text.Json.JsonException] ? 'InvalidNativeBatch' : (Get-OpenAIToolRepair -Exception $_.Exception.GetBaseException()).Kind
        throw (New-OpenAIResponsesWireFailure -Message 'Invalid OpenAI Responses event JSON.' -Kind $kind)
    }
    finally {
        if ($document) {
            $document.Dispose()
        }
    }
    $wire = $Json | ConvertFrom-Json -DateKind String -AsHashtable -Depth 30
    if ($wire -isnot [Collections.IDictionary] -or $wire.type -isnot [string]) {
        throw (New-OpenAIResponsesWireFailure -Message 'Invalid OpenAI Responses event envelope.')
    }
    $State.Bytes += $incoming; $State.Chunks++
    $visible = ''
    $index = $wire.ContainsKey('output_index') -and ($wire.output_index -is [int] -or $wire.output_index -is [long]) ? [int]$wire.output_index : -1
    if ($wire.type -cin @('response.output_item.added', 'response.output_item.done', 'response.function_call_arguments.delta', 'response.function_call_arguments.done') -and ($index -lt 0 -or $index -ge 256)) {
        throw (New-OpenAIResponsesWireFailure -Message 'Invalid OpenAI Responses output index.' -Kind InvalidToolIndex)
    }
    switch -CaseSensitive ($wire.type) {
        { $_ -cin @('response.output_text.delta', 'response.refusal.delta') } {
            if ($wire.delta -isnot [string]) {
                throw (New-OpenAIResponsesWireFailure -Message 'Invalid OpenAI Responses text delta.')
            }
            $visible = $wire.delta; $null = $State.Text.Append($visible)
            $State.Progress++; $State.Thinking = $false
        }
        { $_ -clike 'response.reasoning*' } {
            $State.Progress++; $State.Thinking = $true
        }
        'response.output_item.added' {
            if ($wire.item -isnot [Collections.IDictionary] -or $wire.item.type -isnot [string]) {
                throw (New-OpenAIResponsesWireFailure -Message 'Invalid OpenAI Responses output item.' -Kind UnsupportedToolField)
            }
            $State.Open[$index] = @{ Args = [Text.StringBuilder]::new(); Final = $null; Streamed = [Text.StringBuilder]::new() }
            $State.Progress++; $State.Thinking = $wire.item.type -ceq 'reasoning'
        }
        'response.function_call_arguments.delta' {
            $entry = $State.Open[$index]
            if (-not $entry -or $wire.delta -isnot [string] -or $entry.Args.Length + $wire.delta.Length -gt 2097152) {
                throw (New-OpenAIResponsesWireFailure -Message 'Invalid OpenAI Responses function arguments.' -Kind ($entry ? 'ToolBatchLimit' : 'InvalidToolIndex'))
            }
            $null = $entry.Args.Append($wire.delta)
            $State.Progress++; $State.Thinking = $false
        }
        'response.function_call_arguments.done' {
            if (-not $State.Open[$index] -or $wire.arguments -isnot [string]) {
                throw (New-OpenAIResponsesWireFailure -Message 'Invalid OpenAI Responses function arguments.' -Kind InvalidToolArguments)
            }
            $State.Open[$index].Final = $wire.arguments
        }
        'response.output_item.done' {
            $item = $wire.item
            if ($item -isnot [Collections.IDictionary] -or $item.type -isnot [string] -or $State.Items.Count -ge 256) {
                throw (New-OpenAIResponsesWireFailure -Message 'Invalid OpenAI Responses output item.' -Kind UnsupportedToolField)
            }
            $entry = $State.Open[$index] ?? @{ Args = [Text.StringBuilder]::new(); Final = $null; Streamed = [Text.StringBuilder]::new() }
            $State.Open.Remove($index)
            $replay = switch -CaseSensitive ($item.type) {
                'reasoning' {
                    $item
                }
                'message' {
                    $parts = @($item.content | Where-Object { $_ -is [Collections.IDictionary] })
                    if ($item.role -cne 'assistant' -or $item.content -isnot [Collections.IList] -or @($parts | Where-Object { $_.type -cnotin @('output_text', 'refusal') -or ($_.text ?? $_.refusal) -isnot [string] }).Count) {
                        throw (New-OpenAIResponsesWireFailure -Message 'Unsupported OpenAI Responses message.' -Kind UnsupportedToolField)
                    }
                    $text = ($parts | ForEach-Object { $_.text ?? $_.refusal }) -join ''
                    # Text normally arrived as deltas; a gateway that sent only the final item still shows it.
                    $shown = $State.Text.ToString()
                    if ($text -and -not $shown.EndsWith($text, [StringComparison]::Ordinal)) {
                        $visible = $text; $null = $State.Text.Append($text)
                    }
                    if ($text) {
                        @{ type = 'message'; role = 'assistant'; content = @(@{ type = 'output_text'; text = $text }) }
                    }
                }
                'function_call' {
                    $arguments = $item.arguments -is [string] -and $item.arguments.Length ? $item.arguments : ($entry.Final ?? $entry.Args.ToString())
                    if ($item.name -isnot [string] -or $item.call_id -isnot [string] -or -not $item.call_id.Length) {
                        throw (New-OpenAIResponsesWireFailure -Message 'Invalid OpenAI Responses function call identity.' -Kind InvalidToolIdentity)
                    }
                    $delta = @{ Raw = @{ choices = @(@{ delta = @{ tool_calls = @(@{ index = $State.Calls.Count; id = $item.call_id; type = 'function'; function = @{ name = $item.name; arguments = $arguments } }) } }) } }
                    try {
                        Add-OpenAIToolDelta -Calls $State.Calls -StreamEvent $delta -Enabled $true -Agent
                    }
                    catch {
                        throw (New-OpenAIResponsesWireFailure -Message 'Invalid OpenAI Responses function call.' -Kind (Get-OpenAIToolRepair -Exception $_.Exception.GetBaseException()).Kind)
                    }
                    @{ type = 'function_call'; call_id = $item.call_id; name = $item.name; arguments = $arguments }
                }
                default {
                    throw (New-OpenAIResponsesWireFailure -Message 'Unsupported OpenAI Responses output item.' -Kind UnsupportedToolField)
                }
            }
            $State.Progress++; $State.Thinking = $false
            if ($replay) {
                $encoded = ConvertTo-OpenAIWireJson $replay
                if (-not (Test-OpenAIResponsesReplayItem -Item $replay)) {
                    throw (New-OpenAIResponsesWireFailure -Message 'Invalid OpenAI Responses output item.' -Kind UnsupportedToolField)
                }
                if ((Protect-HarnessText $encoded $Redact) -cne $encoded) {
                    throw (New-OpenAIResponsesWireFailure -Message 'OpenAI Responses output contains a protected credential.' -Kind ProtectedCredential)
                }
                $State.ItemBytes += [Text.Encoding]::UTF8.GetByteCount($encoded)
                if ($State.ItemBytes -gt 8388608) {
                    throw (New-OpenAIResponsesWireFailure -Message 'OpenAI Responses items exceed their bound.' -Kind ToolBatchLimit)
                }
                $State.Items.Add($replay)
            }
        }
        { $_ -cin @('response.completed', 'response.incomplete') } {
            $response = $wire.response
            if ($response -isnot [Collections.IDictionary]) {
                throw (New-OpenAIResponsesWireFailure -Message 'Invalid OpenAI Responses completion.')
            }
            if ($wire.type -ceq 'response.completed') {
                $State.Finish = $State.Calls.Count ? 'tool_calls' : 'stop'
            }
            elseif ($response.incomplete_details.reason -ceq 'max_output_tokens') {
                $State.Finish = 'length'
            }
            else {
                throw 'OpenAI Responses stopped without a complete supported response.'
            }
            $State.Progress++; $State.Thinking = $false
            if ($response.usage -is [Collections.IDictionary]) {
                $u = $response.usage
                $count = { param($container, $name) $value = Get-HarnessUsageCounter -Usage $container -Name $name -MissingValue -1; $value -ge 0 ? $value : $null }
                $State.Usage = @{
                    prompt_tokens             = & $count $u 'input_tokens'; completion_tokens = & $count $u 'output_tokens'; total_tokens = & $count $u 'total_tokens'
                    prompt_tokens_details     = @{ cached_tokens = & $count $u.input_tokens_details 'cached_tokens' }
                    completion_tokens_details = @{ reasoning_tokens = & $count $u.output_tokens_details 'reasoning_tokens' }
                }
            }
        }
        { $_ -cin @('response.failed', 'error') } {
            $detail = $wire.type -ceq 'error' ? $wire : $wire.response.error
            $code = $detail -is [Collections.IDictionary] -and $detail.code -is [string] -and $detail.code -cmatch '\A[a-z0-9_.-]{1,64}\z' ? $detail.code : 'unknown'
            $failure = [InvalidOperationException]::new("OpenAI Responses reported a failure: $code.")
            $status = @{ rate_limit_exceeded = 429; server_error = 500; overloaded = 503; service_unavailable = 503 }[$code]
            if ($status) {
                $failure.Data['ProviderStatusCode'] = $status
            }
            throw $failure
        }
        default {
            # Unknown event types are ignored.
        }
    }
    $visible
}
