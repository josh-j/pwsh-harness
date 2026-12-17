#Requires -Version 7.6
# Server definitions, source-bound grants, the run-start tool source and /mcp. Server text is untrusted data throughout.
$script:McpLimits = @{ Servers = 32; Args = 64; Env = 64; Text = 4096; Tools = 128; Pages = 16; Description = 1024; SchemaChars = 16384; SchemaDepth = 10; Grants = 256 }

function ConvertTo-McpServer {
    [CmdletBinding()]
    param([string]$Name, $Definition, [ValidateSet('user', 'project')][string]$Source, [string]$Root)
    $normalized = $Name.ToLowerInvariant()
    if ($normalized -cnotmatch '^[a-z0-9][a-z0-9_-]{0,31}$') {
        throw "Refused MCP server name '$(ConvertTo-HarnessSafeText $Name -EscapeControls -MaxLength 64)': use 1-32 lowercase letters, digits, '_' or '-'."
    }
    if ($Definition -isnot [Collections.IDictionary]) {
        throw "MCP server '$normalized' needs an object definition."
    }
    # .mcp.json uses lowercase keys and config.json PascalCase; both spellings name the same fields.
    $field = {
        param($key)
        foreach ($candidate in $Definition.Keys) {
            if ($candidate -ieq $key) {
                return $Definition[$candidate]
            }
        }
    }
    $type = & $field 'type'
    if ((& $field 'url') -or ($type -and $type -cne 'stdio')) {
        throw "MCP server '$normalized' is not a stdio server; only stdio servers are supported."
    }
    $command = & $field 'command'
    $arguments = @(& $field 'args')
    $environment = & $field 'env'
    $cwd = & $field 'cwd'
    $limit = $script:McpLimits.Text
    if ($command -isnot [string] -or -not $command.Trim() -or $command.Length -gt $limit -or $arguments.Count -gt $script:McpLimits.Args -or
        @($arguments | Where-Object { $_ -isnot [string] -or $_.Length -gt $limit }).Count -or ($null -ne $cwd -and ($cwd -isnot [string] -or $cwd.Length -gt $limit)) -or
        ($null -ne $environment -and ($environment -isnot [Collections.IDictionary] -or $environment.Count -gt $script:McpLimits.Env))) {
        throw "MCP server '$normalized' needs a command string, string args, an env object and a string cwd within bounds."
    }
    $variables = [ordered]@{}
    foreach ($key in @($environment ? $environment.Keys : @()) | Sort-Object -CaseSensitive) {
        $value = $environment[$key]
        # Per-user config names a harness variable to pass through; only the project's own file may hold literals.
        if ($key -cnotmatch '^[A-Za-z_][A-Za-z0-9_]{0,127}$' -or $value -isnot [string] -or $value.Length -gt $limit -or
            ($Source -ceq 'user' -and $value -cnotmatch '^[A-Za-z_][A-Za-z0-9_]{0,127}$')) {
            throw "MCP server '$normalized' env must map variable names to $($Source -ceq 'user' ? 'harness environment variable names' : 'strings')."
        }
        $variables[$key] = $value
    }
    $directory = $cwd ? [IO.Path]::GetFullPath($cwd, $Root) : $Root
    # The grant identity is the exact definition; a project server's identity includes its project root.
    $canonical = [ordered]@{ Source = $Source; Root = ($Source -ceq 'project' ? $Root : ''); Command = $command; Args = [string[]]$arguments; Env = $variables; Cwd = [string]$cwd }
    @{
        Name = $normalized; Source = $Source; Command = $command; Args = [string[]]$arguments; Env = $variables; Cwd = [string]$cwd; Directory = $directory
        Root = $canonical.Root; Hash = (Get-HarnessSha256 -Text ($canonical | ConvertTo-Json -Depth 5 -Compress)); GrantKey = "$Source|$($canonical.Root)|$normalized"
    }
}
function Get-McpServerSet {
    [CmdletBinding()]
    param($State)
    $root = Get-HarnessOperationDirectory $State
    $servers = [ordered]@{}
    $notes = [Collections.Generic.List[string]]::new()
    $project = @{}
    $path = Join-Path $root '.mcp.json'
    if ([IO.File]::Exists($path) -or [IO.Directory]::Exists($path)) {
        try {
            $document = (Read-HarnessTextFile $path 65536 -NoHardLinks).Text | ConvertFrom-Json -AsHashtable -Depth 16 -ErrorAction Stop
            if ($document -isnot [Collections.IDictionary] -or $document['mcpServers'] -isnot [Collections.IDictionary]) {
                throw 'it needs an mcpServers object'
            }
            $project = $document['mcpServers']
        }
        catch {
            $notes.Add("Ignored .mcp.json: $($_.Exception.GetBaseException().Message)")
        }
    }
    $user = $State.Config.'Mcp.Servers'
    foreach ($entry in @(@($user.Keys | ForEach-Object { @{ Name = $_; Source = 'user'; Definition = $user[$_] } }) + @($project.Keys | ForEach-Object { @{ Name = $_; Source = 'project'; Definition = $project[$_] } }))) {
        try {
            if ($servers.Count -ge $script:McpLimits.Servers) {
                throw "Ignored MCP server '$($entry.Name)': at most $($script:McpLimits.Servers) servers are configured."
            }
            $server = ConvertTo-McpServer -Name $entry.Name -Definition $entry.Definition -Source $entry.Source -Root $root
            if ($servers.Contains($server.Name)) {
                throw "Ignored $($entry.Source) MCP server '$($server.Name)': the $($servers[$server.Name].Source) server of that name wins."
            }
            $servers[$server.Name] = $server
        }
        catch {
            $notes.Add($_.Exception.GetBaseException().Message)
        }
    }
    @{ Servers = $servers; Notes = $notes.ToArray() }
}
function Get-McpGrantStore {
    [CmdletBinding()]
    param()
    if ($null -ne $script:McpGrants) {
        return $script:McpGrants
    }
    $script:McpGrants = @{}
    $path = Get-McpGrantPath
    if ([IO.File]::Exists($path)) {
        try {
            $document = (Read-HarnessTextFile $path 1048576 -NoHardLinks).Text | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            if ($document.Version -ne 1 -or @($document.Grants).Count -gt $script:McpLimits.Grants) {
                throw 'Invalid MCP grants.'
            }
            foreach ($grant in $document.Grants) {
                if ($grant.Key -isnot [string] -or $grant.Hash -cnotmatch '^[0-9a-f]{64}$' -or @($grant.AutoTools | Where-Object { $_ -isnot [string] }).Count) {
                    throw 'Invalid MCP grant.'
                }
                $script:McpGrants[$grant.Key] = @{ Key = $grant.Key; Hash = $grant.Hash; AutoTools = [string[]]@($grant.AutoTools) }
            }
        }
        catch {
            # A damaged grant file refuses every grant; it never widens one.
            $script:McpGrants = @{}
        }
    }
    $script:McpGrants
}
function Get-McpGrantPath {
    [CmdletBinding()]
    param()
    Join-Path ([IO.Path]::GetDirectoryName($script:Harness.ConfigService.GetPath(''))) 'mcp-grants.json'
}
function Save-McpGrant {
    [CmdletBinding()]
    param([string]$Key, $Grant)
    $grants = Get-McpGrantStore
    $previous = $grants[$Key]
    if ($Grant) {
        if (-not $previous -and $grants.Count -ge $script:McpLimits.Grants) {
            throw 'MCP grant limit reached.'
        }
        $grants[$Key] = $Grant
    }
    else {
        $grants.Remove($Key)
    }
    try {
        $json = @{ Version = 1; Grants = @($grants.Values | Sort-Object Key) } | ConvertTo-Json -Depth 5
        Write-HarnessAtomicFile (Get-McpGrantPath) ([Text.Encoding]::UTF8.GetBytes($json)) -Private
    }
    catch {
        # A grant that could not be recorded privately does not take effect in memory either.
        if ($previous) {
            $grants[$Key] = $previous
        }
        else {
            $grants.Remove($Key)
        }
        throw
    }
}
function Test-McpGrant {
    [CmdletBinding()]
    param($Server, [string]$Tool = '', [bool]$Auto = $false)
    $grant = (Get-McpGrantStore)[$Server.GrantKey]
    if (-not $grant) {
        return $false
    }
    if ($grant.Hash -cne $Server.Hash) {
        # A changed definition revokes its grant and stops what the old definition started.
        Save-McpGrant -Key $Server.GrantKey -Grant $null
        Stop-McpServer -GrantKey $Server.GrantKey
        return $false
    }
    -not $Auto -or $Tool -cin $grant.AutoTools
}
function Test-McpToolAuthority {
    [CmdletBinding()]
    param($State, [string]$Name, [string]$Hash, [string]$Tool, [bool]$Auto)
    $server = (Get-McpServerSet $State).Servers[$Name]
    [bool]($server -and $server.Hash -ceq $Hash -and (Test-McpGrant -Server $server -Tool $Tool -Auto $Auto))
}
function Add-McpNote {
    [CmdletBinding()]
    param($State, [string]$Text, [string]$Role = 'notice', $Server = $null)
    $Text = $script:Harness.OperationControl.ProtectText($State, (Protect-McpText -Text $Text -Server $Server), $false, $false)
    try {
        $script:Harness.AddTranscript($State, $Role, $Text, $null)
    }
    catch {
        Write-Verbose "MCP note not recorded: $($_.Exception.Message)"
    }
}
function Get-McpAgentTool {
    [CmdletBinding()]
    param($State, [string]$Mode)
    # ReadOnly runs never offer MCP tools, so they start nothing; server annotations such as readOnlyHint are untrusted.
    if ($Mode -ceq 'ReadOnly') {
        return
    }
    $offered = [ordered]@{}
    $refused = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($server in (Get-McpServerSet $State).Servers.Values) {
        if (-not (Test-McpGrant -Server $server)) {
            continue
        }
        $script:McpRestarts.Remove($server.GrantKey)
        try {
            $record = Start-McpServer -Server $server -State $State
        }
        catch {
            Add-McpNote -State $State -Text "MCP server '$($server.Name)' did not start; its tools are unavailable for this run: $($_.Exception.GetBaseException().Message)" -Server $server
            continue
        }
        if (-not (Test-McpGrant -Server $server)) {
            continue
        }
        foreach ($tool in $record.Tools) {
            if ($offered.Contains($tool.Advertised) -or $refused.Contains($tool.Advertised)) {
                $offered.Remove($tool.Advertised)
                $null = $refused.Add($tool.Advertised)
                continue
            }
            $offered[$tool.Advertised] = @{ Server = $server; Tool = $tool }
        }
    }
    foreach ($name in $refused) {
        Add-McpNote -State $State -Text "MCP tool name '$name' is offered more than once after sanitizing; every tool with that name is refused."
    }
    $test = ${function:Test-McpToolAuthority}
    $invoke = ${function:Invoke-McpToolCall}
    foreach ($item in $offered.Values) {
        $server = $item.Server; $tool = $item.Tool
        $serverName = $server.Name; $hash = $server.Hash; $toolName = $tool.Name
        @{
            Schema           = @{ Name = $tool.Advertised; Description = $tool.Description; Parameters = $tool.Schema }
            Handler          = { param($Context, $Arguments) & $invoke -Context $Context -Arguments $Arguments -Server $server -Tool $toolName }.GetNewClosure()
            Attest           = { param([bool]$Auto) & $test -State $State -Name $serverName -Hash $hash -Tool $toolName -Auto $Auto }.GetNewClosure()
            AutoAuthorizable = $true
            AutoGranted      = $toolName -cin (Get-McpGrantStore)[$server.GrantKey].AutoTools
            Label            = "MCP server: $serverName ($($server.Source); definition sha256 $hash)`nMCP tool: $toolName (untrusted external server)"
        }
    }
}
function Format-McpServer {
    [CmdletBinding()]
    param($Server)
    $env = @($Server.Env.Keys | ForEach-Object { $Server.Source -ceq 'user' ? "$_<-`$env:$($Server.Env[$_])" : $_ })
    "  command: $($Server.Command) $($Server.Args -join ' ')`n  env: $($env.Count ? ($env -join ', ') : '(none)'); cwd: $($Server.Directory)`n  definition sha256: $($Server.Hash)"
}
function Invoke-McpCommand {
    [CmdletBinding()]
    param($Context)
    $parts = @(([string]$Context.Arguments).Trim() -split '\s+' | Where-Object { $_ })
    $set = Get-McpServerSet $Context.State
    if ($parts.Count) {
        # Only typed user input grants or changes MCP authority; a model, extension, config or restored session cannot.
        if ($Context.UserInitiated -cne $true) {
            throw 'MCP grants and server control require explicit user input.'
        }
        $verb = $parts[0].ToLowerInvariant()
        $server = $parts.Count -ge 2 ? $set.Servers[$parts[1].ToLowerInvariant()] : $null
        if ($verb -cnotin @('trust', 'revoke', 'restart', 'auto') -or -not $server -or $parts.Count -ne ($verb -ceq 'auto' ? 3 : 2)) {
            throw 'Use /mcp, /mcp trust|revoke|restart <server>, or /mcp auto <server> <tool>, naming a configured server.'
        }
        $grants = Get-McpGrantStore
        if ($verb -ceq 'trust') {
            Save-McpGrant -Key $server.GrantKey -Grant @{ Key = $server.GrantKey; Hash = $server.Hash; AutoTools = [string[]]@() }
            return "Trusted $($server.Source) MCP server '$($server.Name)' for this exact definition; its tools are offered from the next run (Auto needs /mcp auto per tool).`n$(Format-McpServer $server)"
        }
        if ($verb -ceq 'revoke') {
            Save-McpGrant -Key $server.GrantKey -Grant $null
            Stop-McpServer -GrantKey $server.GrantKey
            return "Revoked MCP server '$($server.Name)' and stopped its process."
        }
        if (-not (Test-McpGrant -Server $server)) {
            throw "MCP server '$($server.Name)' is not trusted for its current definition; use /mcp trust $($server.Name) first."
        }
        if ($verb -ceq 'auto') {
            $grant = @{} + $grants[$server.GrantKey]
            $grant.AutoTools = [string[]]@(@($grant.AutoTools) + $parts[2] | Sort-Object -Unique -CaseSensitive)
            Save-McpGrant -Key $server.GrantKey -Grant $grant
            return "Separate Auto grant recorded for MCP tool '$($parts[2])' on server '$($server.Name)'; Auto still needs explicit conversation Auto selection."
        }
        Stop-McpServer -GrantKey $server.GrantKey
        $record = Start-McpServer -Server $server -State $Context.State
        return "Restarted MCP server '$($server.Name)' (pid $($record.Process.Id)); tools: $(@($record.Tools.Name) -join ', ')"
    }
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add('MCP servers (stdio only):')
    if (-not $set.Servers.Count) {
        $lines.Add('  none configured (Mcp.Servers in config.json, or .mcp.json in the project root).')
    }
    foreach ($server in $set.Servers.Values) {
        $grant = (Get-McpGrantStore)[$server.GrantKey]
        $trusted = Test-McpGrant -Server $server
        $record = $script:McpProcesses[$server.GrantKey]
        $running = (Test-McpRunning $record) -and $record.Server.Hash -ceq $server.Hash ? "running (pid $($record.Process.Id))" : 'not running'
        $lines.Add("- $($server.Name) [$($server.Source)] $($trusted ? 'trusted' : "not trusted: /mcp trust $($server.Name)"); $running")
        $lines.Add((Format-McpServer $server))
        if ($record -and $record.Tools) {
            $lines.Add('  tools: ' + (@($record.Tools | ForEach-Object { "$($_.Name) ($($_.Advertised)$($trusted -and $_.Name -cin $grant.AutoTools ? ', Auto' : ''))" }) -join ', '))
        }
    }
    foreach ($note in $set.Notes) {
        $lines.Add("! $note")
    }
    $script:Harness.OperationControl.ProtectText($Context.State, ($lines -join "`n"), $false, $false)
}
