#Requires -Version 7.6
function Get-EngineContext {
    [CmdletBinding()]
    param($Store, $State, [string]$Query = '', [scriptblock]$Pump = $null, [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None)
    $agent = [bool](Get-EngineAgentState $Store $State).Loop
    $request = [pscustomobject]@{
        State                 = $State
        Path                  = $State.Context.Path
        Config                = $State.Config
        Query                 = $Query
        Agent                 = $agent
        # An agent run's resolved input budget: 0 in Agent.InputTokenBudget means automatic, so sources size from this.
        AgentInputTokenBudget = $agent ? (Get-EngineAgentInputBudget -Config $State.Config -ModelProfile (Get-EngineProfile $Store $State.Config)) : 0
        Pump                  = $Pump
        CancellationToken     = $CancellationToken
        TokenBudget           = $State.Config.ContextTokenBudget
        RemainingTokenBudget  = $State.Config.ContextTokenBudget
        IncludeFiles          = $State.Context.IncludeFiles.ToArray()
        ExcludeFiles          = $State.Context.ExcludeFiles.ToArray()
        IncludeDiff           = $State.Context.IncludeDiff
        DiffMode              = $State.Context.DiffMode
        AutoFiles             = ($State.Config.ContextAutoFiles -and -not $State.Context.SuppressAutoFiles)
    }
    $State.Context.Project = $null
    $items = [Collections.Generic.List[object]]::new()
    $images = [Collections.Generic.List[string]]::new()
    foreach ($source in @($Store.Points.ContextSources.Values | Sort-Object Order, Name)) {
        Initialize-EngineContextProject $State.Context
        $CancellationToken.ThrowIfCancellationRequested()
        $reservedBuilder = [Text.StringBuilder]::new()
        foreach ($existing in $items) {
            $null = $reservedBuilder.Append("`n--- $($existing.Kind): $($existing.Title) ---`n$($existing.Text)`n")
        }
        $reservedTokens = $reservedBuilder.Length ? (Get-EngineTokenEstimate -Store $Store -Text $reservedBuilder.ToString() -Config $State.Config) : 0
        $request.RemainingTokenBudget = [Math]::Max(0, $request.TokenBudget - $reservedTokens)
        $project = $State.Context.Project
        $itemCount = $items.Count; $imageCount = $images.Count
        $serial = $Store.FaultSerials[$source.Extension]
        foreach ($item in @(Invoke-EnginePoint -Store $Store -Entry $source -Arguments @($request) -DeferSuccess)) {
            try {
                Assert-HarnessContextItem $item
                if ($item.Kind -ceq 'Image') {
                    # An image @path mention of the typed prompt (Text is its full path); only builtin sources attach images.
                    if (-not (Test-EngineExternalExtension $Store $source.Extension) -and $Query.Contains([IO.Path]::GetFileName($item.Text))) {
                        $images.Add($item.Text)
                    }
                    continue
                }
                if (-not $item.PSObject.Properties['Stability']) {
                    $item | Add-Member NoteProperty Stability Volatile
                }
                $items.Add($item)
            }
            catch {
                Write-EngineFault -Store $Store -Extension $source.Extension -Point $source.Name -Failure $_
            }
        }
        if ($Store.FaultSerials[$source.Extension] -ne $serial) {
            $State.Context.Project = $project
            $items.RemoveRange($itemCount, $items.Count - $itemCount); $images.RemoveRange($imageCount, $images.Count - $imageCount)
        }
        if ($Store.FaultSerials[$source.Extension] -eq $serial) {
            $Store.FaultCounts[$source.Extension] = 0
        }
    }
    Initialize-EngineContextProject $State.Context
    $CancellationToken.ThrowIfCancellationRequested()
    $builder = [Text.StringBuilder]::new()
    $stable = [Text.StringBuilder]::new()
    $rules = [Text.StringBuilder]::new()
    $volatile = [Text.StringBuilder]::new()
    $sections = [Collections.Generic.List[string]]::new()
    $files = [Collections.Generic.List[string]]::new()
    $project = $State.Context.Project
    $truncated = $project -and [bool]$project.DiscoveryTruncated
    $tokenBudget = [int]$State.Config.ContextTokenBudget
    $budgetedText = [Text.StringBuilder]::new()
    # Agent rules have their own bound so a full AGENTS.md is never squeezed out by volatile context.
    # Rules at or above the workspace arrive now; nested ones are listed and delivered with the first file they govern.
    $nested = [Collections.Generic.List[string]]::new()
    $workspace = $request.Agent ? [IO.Path]::GetFullPath(($State.Config.ContextPath ? $State.Config.ContextPath : $request.Path)) : ''
    if ($workspace -and [IO.File]::Exists($workspace)) {
        $workspace = [IO.Path]::GetDirectoryName($workspace)
    }
    $comparison = Get-HarnessPathComparison
    foreach ($item in @($items | Sort-Object @{ Expression = { if ($_.Stability -eq 'Stable') {
                        0
                    }
                    else {
                        1
                    } }
            }, @{ Expression = { $_.Score }; Descending = $true }, Priority, Title)) {
        $section = "`n--- $($item.Kind): $($item.Title) ---`n$($item.Text)`n"
        if ($request.Agent -and $item.Kind -eq 'File' -and [IO.Path]::GetFileName($item.Title) -ieq 'AGENTS.md') {
            $base = $project -and $project.Root ? [string]$project.Root : $workspace
            $directory = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($item.Title, $base)).TrimEnd([IO.Path]::DirectorySeparatorChar)
            $ancestor = $workspace.Equals($directory, $comparison) -or $workspace.StartsWith($directory + [IO.Path]::DirectorySeparatorChar, $comparison)
            if (-not $ancestor) {
                if ($directory.StartsWith($workspace.TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar, $comparison)) {
                    $nested.Add((ConvertTo-HarnessSlashPath ([IO.Path]::GetRelativePath($workspace, (Join-Path $directory 'AGENTS.md')))))
                }
                continue
            }
            $marker = "`n[TRUNCATED: rules budget]`n"
            $room = 32768 - $rules.Length
            if ($section.Length -gt $room) {
                $truncated = $true
                if ($room -le $marker.Length) {
                    continue
                }
                $section = $section.Substring(0, $room - $marker.Length) + $marker
            }
            $null = $builder.Append($section)
            $null = $rules.Append($section)
            $sections.Add("$($item.Kind): $($item.Title)")
            $files.Add($item.Title)
            continue
        }
        $destination = $item.Stability -eq 'Stable' ? $stable : $volatile
        $prefix = $budgetedText.ToString()
        $candidateTokens = Get-EngineTokenEstimate -Store $Store -Text ($prefix + $section) -Config $State.Config
        if ($candidateTokens -le $tokenBudget) {
            $null = $budgetedText.Append($section)
            $null = $builder.Append($section)
            $null = $destination.Append($section)
            $sections.Add("$($item.Kind): $($item.Title)")
            if ($item.Kind -eq 'File') {
                $files.Add($item.Title)
            }
        }
        else {
            $truncated = $true
            if ($item.Score -gt 0) {
                continue
            }
            $marker = "`n[TRUNCATED: context token budget]`n"
            if ((Get-EngineTokenEstimate -Store $Store -Text ($prefix + $marker) -Config $State.Config) -le $tokenBudget) {
                $low = 0
                $high = $section.Length
                while ($low -lt $high) {
                    $mid = [int][Math]::Ceiling(($low + $high) / 2.0)
                    $probe = $prefix + $section.Substring(0, $mid) + $marker
                    if ((Get-EngineTokenEstimate -Store $Store -Text $probe -Config $State.Config) -le $tokenBudget) {
                        $low = $mid
                    }
                    else {
                        $high = $mid - 1
                    }
                }
                $partial = $section.Substring(0, $low) + $marker
                $null = $budgetedText.Append($partial)
                $null = $builder.Append($partial)
                $null = $destination.Append($partial)
                $sections.Add("$($item.Kind): $($item.Title) [partial]")
                if ($item.Kind -eq 'File') {
                    $files.Add($item.Title + ' [partial]')
                }
            }
            break
        }
    }
    if ($request.Agent) {
        # Precedence runs from general to specific: user rules, project AGENTS.md, then AGENTS.local.md.
        $paths = Get-EngineRulePath $Store $State
        $user = Get-EngineRuleFileText $paths.User 'User rules (every project; project rules below take precedence)'
        $local = Get-EngineRuleFileText $paths.Local 'AGENTS.local.md (personal rules for this project; take precedence over the rules above)'
        if ($user -or $local) {
            $shared = $rules.ToString()
            $null = $rules.Clear().Append($user).Append($shared).Append($local)
            $null = $builder.Append($user).Append($local)
        }
    }
    if ($nested.Count) {
        $null = $rules.Append("`n--- Directory rules ---`nThese AGENTS.md files apply to files under their directory; each is shown with the first file you read or change there: $(@($nested | Sort-Object | Select-Object -First 20) -join ', ')$($nested.Count -gt 20 ? ', ...' : '')`n")
    }
    $State.Context | Add-Member NoteProperty MentionImages $images.ToArray() -Force
    $State.Context.StableText = $stable.ToString()
    $State.Context | Add-Member NoteProperty RulesText $rules.ToString() -Force
    $State.Context.VolatileText = $volatile.ToString()
    $State.Context.Text = $builder.ToString()
    $State.Context.Sections = $sections.ToArray()
    $State.Context.Truncated = $truncated
    $State.Context.EstimatedTokens = $State.Context.Text.Length ? (Get-EngineTokenEstimate -Store $Store -Text $State.Context.Text -Config $State.Config) : 0
    if ($State.Context.Project) {
        $State.Context.Project | Add-Member NoteProperty Selected $State.Context.Project.Included -Force
        $State.Context.Project.Included = $files.ToArray()
    }
    $State.Context
}

function Get-EngineRulePath {
    # Personal rule files beside the shared AGENTS.md: per-user rules for every project (next to config.json)
    # and AGENTS.local.md, one person's git-ignored rules for one project.
    [CmdletBinding()]
    param($Store, $State)
    $root = $State.Context.Project -and $State.Context.Project.Root ? [string]$State.Context.Project.Root : [string]$State.Config.ContextPath
    if (-not $root) {
        $root = (Get-Location).ProviderPath
    }
    $root = [IO.Path]::GetFullPath($root)
    if ([IO.File]::Exists($root)) {
        $root = [IO.Path]::GetDirectoryName($root)
    }
    [pscustomobject]@{ User = Join-Path ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Store.ConfigPath))) 'AGENTS.md'; Local = Join-Path $root 'AGENTS.local.md' }
}
function Get-EngineRuleFileText {
    # A bounded personal rules section, or '' when the file is absent, a link, special file or empty.
    [CmdletBinding()]
    param([string]$Path, [string]$Title)
    try {
        $file = Read-HarnessTextFile -Path $Path -MaximumBytes 65536 -AllowMissing -NoHardLinks
    }
    catch {
        return ''
    }
    if (-not $file.Exists -or -not $file.Text.Length) {
        return ''
    }
    $text = $file.Text
    if ($text.Length -gt 8192) {
        $text = $text.Substring(0, 8192) + "`n[TRUNCATED: personal rules budget]"
    }
    "`n--- $Title ---`n$($text.TrimEnd())`n"
}
function Initialize-EngineContextProject {
    [CmdletBinding()]
    param($Context)
    $project = $Context.Project
    if ($project -and $project -isnot [pscustomobject] -and $project -isnot [Collections.IDictionary]) {
        $Context.Project = $null
        return
    }
    if ($project) {
        $defaults = @{ Root = $Context.Path; Branch = ''; Head = ''; IsRepository = $false; AutoIndexAllowed = $false
            DiscoveryTruncated = $false; DiscoveryReason = ''; DiscoveryEntries = 0; DiscoveryMilliseconds = 0
            Files = @(); Included = @(); Selected = @(); Items = @()
        }
        foreach ($name in $defaults.Keys) {
            if (-not $project.PSObject.Properties[$name] -or $null -eq $project.$name) {
                $project | Add-Member NoteProperty $name $defaults[$name] -Force
            }
        }
    }
}
