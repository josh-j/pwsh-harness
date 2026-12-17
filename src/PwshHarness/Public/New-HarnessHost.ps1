#Requires -Version 7.6
function New-HarnessHost {
    <#
    .SYNOPSIS
    Construct a validated Host data record.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$ConfigPath, [hashtable]$Options = @{}, [string[]]$ExtensionPaths, [string]$ProfileDirectory, [string]$ConfigDirectory, [string]$DataDirectory)
    $project = Split-Path $PSScriptRoot -Parent
    if (-not $ProfileDirectory) {
        $ProfileDirectory = Join-Path $project 'Data/Profiles'
    }
    if ($ConfigPath) {
        $ConfigPath = Resolve-HarnessFileSystemPath -Path $ConfigPath -Purpose 'configuration file'
    }
    $ProfileDirectory = Resolve-HarnessFileSystemPath -Path $ProfileDirectory -Purpose 'profile directory'
    if ($IsWindows) {
        $configDir = Join-Path $env:APPDATA 'PwshHarness'
        $dataDir = Join-Path $env:LOCALAPPDATA 'PwshHarness'
    }
    else {
        $configBase = if ($env:XDG_CONFIG_HOME) {
            $env:XDG_CONFIG_HOME
        }
        else {
            Join-Path $HOME '.config'
        }
        $dataBase = if ($env:XDG_DATA_HOME) {
            $env:XDG_DATA_HOME
        }
        else {
            Join-Path $HOME '.local/share'
        }
        $configDir = Join-Path $configBase 'pwsh-harness'
        $dataDir = Join-Path $dataBase 'pwsh-harness'
    }
    if ($ConfigDirectory) {
        $configDir = $ConfigDirectory
    }
    elseif ($ConfigPath) {
        $configDir = Split-Path ([IO.Path]::GetFullPath($ConfigPath)) -Parent
    }
    if ($DataDirectory) {
        $dataDir = $DataDirectory
    }
    $configDir = Resolve-HarnessFileSystemPath -Path $configDir -Purpose 'configuration directory'
    $dataDir = Resolve-HarnessFileSystemPath -Path $dataDir -Purpose 'data directory'
    $builtinDirectory = Join-Path $project 'Extensions'
    if ($null -eq $ExtensionPaths) {
        $ExtensionPaths = if ($Options.ContainsKey('ExtensionPaths')) {
            $Options.ExtensionPaths
        }
        else {
            @(Join-Path $configDir 'extensions')
        }
    }
    $dataFileReader = { param($p) Import-HarnessDataFile -Path $p }
    $hostInstance = PwshHarness.Engine\New-HarnessHost -ConfigDirectory $configDir -DataDirectory $dataDir `
        -ConfigPath $ConfigPath -Options $Options -ExtensionPaths @() `
        -ManifestReader $dataFileReader -EnvironmentPrefix 'PWSH_HARNESS_' -ProfileDirectory $ProfileDirectory -BuiltinDirectory $builtinDirectory `
        -TrustedReaderDirectory @((Join-Path $builtinDirectory 'openai-compatible'), (Join-Path $builtinDirectory 'google-gemini'), (Join-Path $builtinDirectory 'openai-responses')) -PreferredProvider OpenAICompatible `
        -SavedCredentialFactory { param($service) New-HarnessCredentialStore $service }
    # One host-provided location for shipped prompts and skills, so extensions never walk relative paths to the data directory.
    $dataRoot = Join-Path $project 'Data'
    $hostInstance.Services.Add('host.data-root', { $dataRoot }.GetNewClosure())
    $hostInstance.ExtensionLoader.Initialize(@(Join-Path $project 'Extensions'))
    if ($hostInstance.Services.Contains('extension.authoring')) {
        $authoring = $hostInstance.Services.Invoke('extension.authoring', @($hostInstance, $configDir, $dataDir, (Join-Path $project 'PwshHarness.psd1'), $dataFileReader))
        if ($authoring.Error) {
            throw $authoring.Error
        }
        $hostInstance | Add-Member NoteProperty ExtensionAuthoring $authoring.Value[0]
    }
    # Agent settings belong to the host; web_fetch is advertised only after the user turns this on.
    $hostInstance.Settings.Declare('Agent.WebFetch', [bool], $false)
    $hostInstance.Settings.Declare('Tui.Ascii', [bool], $false)
    $hostInstance.Settings.Declare('Tui.Inline', [bool], $true)
    $hostInstance.Settings.Declare('Tui.ContinueAfterAction', [bool], $true)
    $hostInstance.Settings.Declare('Tui.ToolOutputExpanded', [bool], $false)
    $hostInstance.Settings.Declare('Tui.ToolPreviewLines', [int], 4, { param($v) $v -ge 1 -and $v -le 100 })
    $hostInstance.Settings.Declare('Tui.ReviewOnEmptyEnter', [bool], $true)
    $hostInstance.Renderers.Add('Default', (Get-Command PwshHarness.Tui\Get-HarnessRenderModel).ScriptBlock, 100)
    $trust = $hostInstance.ExtensionTrust
    $hostInstance.Commands.Add('trust', {
            param($context)
            if ($context.UserInitiated -cne $true) {
                throw 'Extension grants require explicit user input.'
            }
            $parts = @($context.Arguments -split '\s+' | Where-Object { $_ })
            if ($parts.Count -eq 2 -and $parts[0] -ceq 'inspect') {
                return $trust.Inspect($parts[1]) | ConvertTo-Json -Depth 8
            }
            if ($parts.Count -eq 2 -and $parts[0] -ceq 'revoke') {
                $trust.Revoke($parts[1]); return 'Extension grants revoked.'
            }
            if ($parts.Count -eq 5 -and $parts[0] -ceq 'approve') {
                $trust.Approve($parts[2], $parts[1], $parts[3], $parts[4], "APPROVE $($parts[1]) $($parts[2]) $($parts[3]) $($parts[4])")
                return 'Source-bound extension grant recorded.'
            }
            if ($parts.Count -eq 4 -and $parts[0] -ceq 'auto') {
                $trust.ApproveAuto($parts[1], $parts[2], $parts[3], "APPROVE AUTO $($parts[1]) $($parts[2]) $($parts[3])")
                return 'Separate source-bound tool Auto grant recorded.'
            }
            throw 'Use /trust inspect|revoke <extension>, /trust approve Tool|Credential <extension> <name-or-origin> <source-sha256>, or /trust auto <extension> <tool> <source-sha256>.'
        }.GetNewClosure(), 'Review and grant extension tool or credential capabilities; explicit user input only.')
    $agentControl = $hostInstance.AgentControl
    foreach ($name in @('mode', 'agent', 'permissions')) {
        $command = $name
        $hostInstance.Commands.Add($name, {
                param($context)
                if ($context.UserInitiated -cne $true) {
                    throw 'Mode and agent commands require explicit user input.'
                }
                if ($command -ceq 'agent') {
                    if ($context.Arguments) {
                        if ($context.Arguments -cnotin @('on', 'off')) {
                            throw 'Use /agent on or /agent off.'
                        }
                        $null = $agentControl.SetEnabled($context.State, $context.Arguments -ceq 'on', 'Command')
                    }
                    return 'Agent: ' + $(if ($context.State.Config.'Agent.Enabled') {
                            'on'
                        }
                        else {
                            'off'
                        })
                }
                if ($context.Arguments) {
                    # Typed mode names are case-insensitive; the engine accepts only the canonical names.
                    $inputMode = $context.Arguments.Trim().Replace('-', '')
                    $selected = @('Approve', 'Auto', 'ReadOnly') | Where-Object { $_ -eq $inputMode }
                    if (-not $selected) {
                        throw 'Use /permissions readonly, /permissions approve or /permissions auto.'
                    }
                    $null = $agentControl.SelectMode($context.State, $selected, 'Command')
                }
                $mode = $agentControl.GetState($context.State)
                'Mode: ' + $mode.Mode.ToUpperInvariant() + $(if ($mode.ActivationSource) {
                        ' (' + $mode.ActivationSource + '). Auto runs commands with your user permissions.'
                    }
                    else {
                        ''
                    }) + $(if ($mode.Mode -ceq 'ReadOnly') {
                        '. Inspection and planning only; commands and file changes are blocked.'
                    })
            }.GetNewClosure(), ('Show or change /' + $name + ' for this conversation.'), $(if ($name -in @('mode', 'permissions')) {
                    '/' + $name + ' ReadOnly|Approve|Auto'
                }
                else {
                    '/agent on|off'
                }))
    }
    foreach ($name in @('plan', 'review')) {
        $command = $name
        $hostInstance.Commands.Add($name, {
                param($context)
                if ($context.UserInitiated -cne $true) {
                    throw 'Planning and review commands require explicit user input.'
                }
                if ($context.State.Busy) {
                    throw 'Cancel active work and wait for it to finish before starting a plan or review.'
                }
                if ($command -ceq 'plan' -and $context.Arguments -ieq 'off') {
                    $null = $agentControl.SelectMode($context.State, 'Approve', 'Command')
                    return 'Planning ended. Mode: APPROVE. Use /permissions auto for autonomous implementation.'
                }
                $null = $agentControl.SelectMode($context.State, 'ReadOnly', 'Command')
                if ($command -ceq 'plan' -and -not $context.Arguments) {
                    return 'Mode: READONLY. Describe the task to investigate and plan; commands and file changes are blocked. /plan off selects Approve.'
                }
                $prompt = $command -ceq 'review' ? ('Review ' + ($context.Arguments ? $context.Arguments : 'the working tree changes') + '. Report concrete findings and evidence without changing files or running commands.') : ('Investigate and plan this task without changing files or running commands: ' + $context.Arguments)
                [pscustomobject]@{ Action = 'Send'; Prompt = $prompt; DisplayPrompt = ('/' + $command + ' ' + $context.Arguments).TrimEnd() }
            }.GetNewClosure(), ('Inspect and ' + $name + ' in host-enforced ReadOnly mode.'), ('/' + $name + ' [task or scope]'))
    }
    $hostInstance.Commands.Add('compact', {
            param($context)
            if ($context.UserInitiated -cne $true) {
                throw 'Compaction requires explicit user input.'
            }
            $hostInstance.CompactConversation($context.State)
        }.GetNewClosure(), 'Compact into a continuation session while preserving the saved source journal; pending approvals must be cancelled first.')
    $hostInstance.Commands.Add('archives', {
            param($context)
            $hostInstance.GetConversationArchive($context.State, $context.Arguments) | ConvertTo-Json -Depth 12
        }.GetNewClosure(), 'List retained session evidence, or read a retained session: /archives [session-id].')
    $hostInstance.Commands.Add('remember', {
            param($context)
            # Only the user writes standing rules: a model or extension cannot make itself persistent instructions.
            if ($context.UserInitiated -cne $true) {
                throw 'Remember requires explicit user input.'
            }
            $text = [string]$context.Arguments
            $project = $text -match '^--project(?:\s|$)'
            $text = ($project ? $text.Substring(9) : $text).Trim()
            if (-not $text -or $text.Length -gt 2000) {
                throw 'Use /remember <rule> (every project) or /remember --project <rule> (AGENTS.local.md here); at most 2000 characters.'
            }
            $paths = $hostInstance.GetRulePaths($context.State)
            $path = $project ? $paths.Local : $paths.User
            $file = [IO.FileInfo]::new($path)
            if ($file.Exists -and $file.LinkTarget) {
                throw "Refused: $path is a link."
            }
            $null = [IO.Directory]::CreateDirectory($file.DirectoryName)
            $prefix = $file.Exists -and $file.Length -and -not [IO.File]::ReadAllText($path).EndsWith("`n") ? "`n" : ''
            [IO.File]::AppendAllText($path, $prefix + '- ' + ($text -replace '\r?\n', ' ') + "`n")
            "Remembered in $path; the agent follows it from the next request."
        }.GetNewClosure(), 'Add a standing rule for the agent: /remember <rule> for every project, /remember --project <rule> for AGENTS.local.md here.', '/remember [--project] <rule>')
    $hostInstance.Commands.Add('init', {
            param($context)
            if ($context.UserInitiated -cne $true) {
                throw 'Init requires explicit user input.'
            }
            if (-not $context.State.Config.'Agent.Enabled') {
                throw 'Init asks the agent to write AGENTS.md; turn it on with /agent on.'
            }
            # The project AGENTS.md sits beside AGENTS.local.md; the agent writes it through its normal file tools and mode.
            $path = Join-Path ([IO.Path]::GetDirectoryName($hostInstance.GetRulePaths($context.State).Local)) 'AGENTS.md'
            $guidance = ([string]$context.Arguments).Trim()
            $task = [IO.File]::Exists($path) ? 'Review and improve' : 'Create'
            $prompt = [IO.File]::ReadAllText((Join-Path $dataRoot 'Prompts/init.md')).Replace('{{TASK}}', $task).Replace('{{PATH}}', $path)
            $prompt = $prompt.Replace('{{GUIDANCE}}', $($guidance ? "`nThe user adds: $guidance" : ''))
            [pscustomobject]@{ Action = 'Send'; Prompt = $prompt; DisplayPrompt = ('/init ' + $guidance).TrimEnd() }
        }.GetNewClosure(), 'Ask the agent to explore this project and write or improve its AGENTS.md; text after /init adds guidance.', '/init [guidance]')
    $hostInstance.ExtensionLoader.Load($ExtensionPaths)
    Register-HarnessCustomCommand -HarnessHost $hostInstance -ProjectPath ($Options.ContainsKey('ContextPath') ? [string]$Options.ContextPath : (Get-Location).ProviderPath)
    foreach ($eventName in @('ext.core-commands.ConversationReset', 'ext.core-commands.ConversationRestored')) {
        $hostInstance.Events.Subscribe($eventName, 'root-agent-authority-' + $eventName, {
                param($payload) $agentControl.RevokeConversation($payload.SessionId)
            }.GetNewClosure())
    }
    $references = $script:Hosts
    $cache = $script:ImplicitHosts
    $dispose = $hostInstance.PSObject.Methods['Dispose']
    $hostInstance | Add-Member ScriptMethod Dispose {
        if ($this.IsDisposed) {
            return
        }
        try {
            $null = $dispose.Invoke()
        }
        finally {
            $references.Remove($this.Id)
            foreach ($key in @($cache.Keys)) {
                if ($cache[$key].Host.Id -eq $this.Id) {
                    $cache.Remove($key)
                }
            }
            $this.PSObject.Properties.Remove('ExtensionAuthoring')
        }
    }.GetNewClosure() -Force
    $script:Hosts[$hostInstance.Id] = [WeakReference]::new($hostInstance)
    $hostInstance
}

function Get-HarnessCustomCommandFile {
    # The project prompt file overrides the per-user one; a refused file (link, over 16 KiB, not UTF-8) throws.
    [CmdletBinding()]
    param([string[]]$Directory, [string]$Name)
    foreach ($candidate in $Directory) {
        $path = Join-Path $candidate "$Name.md"
        if ([IO.File]::Exists($path)) {
            $text = (Read-HarnessTextFile -Path $path -MaximumBytes 16384 -NoHardLinks).Text
            $header = [regex]::Match($text, '\A---\r?\n(?<header>[\s\S]{0,4096}?)\r?\n---(?:\r?\n|\z)')
            $description = [regex]::Match($header.Groups['header'].Value, '(?m)^description:[ \t]*(?<text>[^\r\n]*)').Groups['text'].Value.Trim().Trim('"', "'")
            return [pscustomobject]@{ Description = ($description -replace '[\s\p{Cc}\p{Cf}]+', ' ').Trim(); Body = $text.Substring($header.Length).Trim() }
        }
    }
}
function Register-HarnessCustomCommand {
    # Markdown prompt files become slash commands. Names are found when the host starts; the body is read when the
    # command runs, so an edit applies at once and a new file appears in /help after a restart.
    [CmdletBinding()]
    param($HarnessHost, [string]$ProjectPath)
    $user = Join-Path ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($HarnessHost.ConfigService.GetPath()))) 'commands'
    $project = [IO.Path]::GetFullPath($ProjectPath)
    $project = Join-Path ([IO.File]::Exists($project) ? [IO.Path]::GetDirectoryName($project) : $project) '.agents/commands'
    $names = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($directory in @($project, $user)) {
        if ([IO.Directory]::Exists($directory)) {
            foreach ($file in [IO.Directory]::EnumerateFiles($directory, '*.md') | Select-Object -First 64) {
                $name = [IO.Path]::GetFileNameWithoutExtension($file)
                if ($name.Length -le 64 -and $name -cmatch '^[a-z0-9]+(?:-[a-z0-9]+)*$') {
                    $null = $names.Add($name)
                }
            }
        }
    }
    # Command handlers run detached from this module, so they carry the reader with them.
    $read = ${function:Get-HarnessCustomCommandFile}
    foreach ($name in $names) {
        $description = $null
        try {
            $description = (& $read -Directory @($project, $user) -Name $name).Description
        }
        catch {
            continue
        }
        if ($HarnessHost.Commands.Contains($name)) {
            continue
        }
        $command = $name
        # A prompt file never blocks an extension: an extension command loaded later takes the name.
        $HarnessHost.Commands.AddYielding($name, {
                param($context)
                if ($context.UserInitiated -cne $true) {
                    throw 'Custom commands require explicit user input.'
                }
                $directories = @((Join-Path (Get-HarnessOperationDirectory -State $context.State) '.agents/commands'), $user)
                $file = & $read -Directory $directories -Name $command
                if (-not $file) {
                    throw "No /$command prompt file in .agents/commands or the user commands directory."
                }
                $arguments = [string]$context.Arguments
                $prompt = $file.Body.Contains('$ARGUMENTS') ? $file.Body.Replace('$ARGUMENTS', $arguments) : ($file.Body + ($arguments ? "`n`n$arguments" : '')).Trim()
                [pscustomobject]@{ Action = 'Send'; Prompt = $prompt; DisplayPrompt = "/$command $arguments".TrimEnd() }
            }.GetNewClosure(), ($description ? $description : "Custom prompt command $name."), "/$name [arguments]")
    }
}
