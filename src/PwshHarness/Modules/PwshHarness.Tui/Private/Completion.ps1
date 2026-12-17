#Requires -Version 7.6
function Get-TuiCommandMatch {
    [CmdletBinding()]
    param($View)
    if ($View.Editor.Paste -or $View.SessionView.Busy -or $View.Editor.Text.Trim() -notmatch '^/([^\s]*)$') {
        return
    }
    $prefix = $Matches[1]
    $View.Commands | Where-Object { $_.Name.IndexOf($prefix, [StringComparison]::OrdinalIgnoreCase) -ge 0 } |
        Sort-Object @{ Expression = { -not $_.Name.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) } }, Name
}
function Update-TuiCommandCompletion {
    [CmdletBinding()]
    param($View, [ConsoleKeyInfo]$Key, [bool]$MoreKeys = $false)
    $completion = $View.Completion
    if ($completion.Text -cne $View.Editor.Text) {
        $completion.Text = $View.Editor.Text; $completion.Selected = 0; $completion.Closed = $false
    }
    $items = @(Get-TuiCommandMatch $View)
    if ($completion.Closed -or -not $items.Count -or $Key.Modifiers -ne 0) {
        return $false
    }
    if ($Key.Key -eq 'Escape') {
        $completion.Closed = $true; $View.Dirty = $true; return $true
    }
    if ($Key.Key -in @('UpArrow', 'DownArrow')) {
        $completion.Selected = ($completion.Selected + $(if ($Key.Key -eq 'UpArrow') {
                    $items.Count - 1
                }
                else {
                    1
                })) % $items.Count
        $View.Dirty = $true; return $true
    }
    if ($Key.Key -eq 'Tab') {
        $text = '/' + $items[$completion.Selected % $items.Count].Name
        $View.Editor.Text = $text; $View.Editor.Cursor = $text.Length
        $completion.Text = $text; $completion.Closed = $true; $View.Dirty = $true
        return $true
    }
    if ($Key.Key -eq 'Enter' -and -not $MoreKeys) {
        $selected = '/' + $items[$completion.Selected % $items.Count].Name
        if ($View.Editor.Text.Trim() -cne $selected) {
            $View.Editor.Text = $selected; $View.Editor.Cursor = $selected.Length
            $completion.Text = $selected; $completion.Closed = $true; $View.Dirty = $true
            return $true
        }
    }
    $false
}
function Get-TuiCommandRow {
    [CmdletBinding()]
    param($View, [int]$Width, [int]$Limit)
    if ($View.Completion.Paths.Count -and $View.Completion.PathText -ceq $View.Editor.Text) {
        return Get-TuiPathRow -View $View -Width $Width -Limit $Limit
    }
    if ($View.Completion.Args.Count -and $View.Completion.ArgText -ceq $View.Editor.Text) {
        return Get-TuiCommandArgRow -View $View -Width $Width -Limit $Limit
    }
    if ($View.Completion.Closed -and $View.Completion.Text -ceq $View.Editor.Text) {
        return
    }
    $items = @(Get-TuiCommandMatch $View)
    if (-not $items.Count) {
        return
    }
    $selected = if ($View.Completion.Text -ceq $View.Editor.Text) {
        $View.Completion.Selected % $items.Count
    }
    else {
        0
    }
    $start = [Math]::Max(0, $selected - $Limit + 1)
    for ($i = $start; $i -lt [Math]::Min($items.Count, $start + $Limit); $i++) {
        $text = $(if ($i -eq $selected) {
                '> '
            }
            else {
                '  '
            }) + '/' + $items[$i].Name + '  ' + $items[$i].Description
        $line = Get-TuiSingleLine -Text $text -Width $Width -Ascii $View.StatusBar.Ascii
        New-TuiFrameRow $line -Color $(if ($i -eq $selected) {
                'Yellow'
            }
            else {
                'BrightBlack'
            })
    }
}
function Get-TuiCommandHint {
    [CmdletBinding()]
    param($View)
    if ($View.Editor.Paste -or $View.Editor.Text.Trim() -notmatch '^/(\S+)(?:\s|$)') {
        return ''
    }
    $name = $Matches[1]
    $command = $View.Commands | Where-Object Name -EQ $name | Select-Object -First 1
    if ($command) {
        return ConvertTo-HarnessSafeText $command.Usage
    }
    ''
}
function Get-TuiPathToken {
    [CmdletBinding()]
    param([string]$Text, [int]$Cursor)
    $before = $Text.Substring(0, $Cursor)
    if ($before -match '(?:^|\s)(@?)"([^"\r\n]*)$') {
        $at = $Matches[1] -eq '@'
        $prefix = $Matches[2]
        if ($at -or $prefix -match '[/\\]|\.\w') {
            return [pscustomobject]@{ Start = $Cursor - $prefix.Length - ($at ? 2 : 1); Prefix = $prefix; At = $at; Quoted = $true }
        }
    }
    if ($before -match '(?:^|\s)(\S+)$') {
        $token = $Matches[1]
        $at = $token.StartsWith('@')
        $prefix = $at ? $token.Substring(1) : $token
        if ($at -or $prefix -match '[/\\]|\.\w') {
            return [pscustomobject]@{ Start = $Cursor - $token.Length; Prefix = $prefix; At = $at; Quoted = $false }
        }
    }
}
function Get-TuiCommandArgToken {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text, [int]$Cursor)
    $pos = [Math]::Min([Math]::Max(0, $Cursor), $Text.Length)
    $before = $Text.Substring(0, $pos)
    if ($before -notmatch '^\s*/(\S+)\s+([\s\S]*)$') {
        return $null
    }
    $cmdName = $Matches[1]
    $argTail = $Matches[2]
    $prefix = ''
    $start = $pos
    if ($before -match '\s(\S+)$') {
        $prefix = $Matches[1]
        $start = $pos - $prefix.Length
    }
    [pscustomobject]@{ Command = $cmdName; Arguments = $argTail; Start = $start; Prefix = $prefix }
}
function Set-TuiCommandArgCompletion {
    [CmdletBinding()]
    param($View, [int]$Start, [int]$End, [string]$Value)
    $editor = $View.Editor
    $insert = ($Value -match '\s' -and -not ($Value.StartsWith('"') -and $Value.EndsWith('"'))) ? ('"' + $Value + '"') : $Value
    Save-TuiEditorUndo -View $View -Kind 'Complete' -Force
    $editor.Text = $editor.Text.Substring(0, $Start) + $insert + $editor.Text.Substring($End)
    $editor.Cursor = $Start + $insert.Length
    $View.Completion.Args = @()
}
function Update-TuiCommandArgCompletion {
    [CmdletBinding()]
    param($View, [ConsoleKeyInfo]$Key)
    $editor = $View.Editor; $completion = $View.Completion
    if ($editor.Paste -or $View.SessionView.Busy -or $Key.Modifiers -ne 0) {
        return $false
    }
    $open = $completion.Args.Count -and $completion.ArgText -ceq $editor.Text -and $completion.ArgEnd -eq $editor.Cursor
    if (-not $open) {
        $completion.Args = @()
    }
    if ($open -and $Key.Key -in @('UpArrow', 'DownArrow')) {
        $count = $completion.Args.Count
        $completion.ArgSelected = ($completion.ArgSelected + ($Key.Key -eq 'UpArrow' ? $count - 1 : 1)) % $count
        $View.Dirty = $true; return $true
    }
    if ($open -and $Key.Key -eq 'Escape') {
        $completion.Args = @(); $View.Dirty = $true; return $true
    }
    if ($open -and $Key.Key -in @('Tab', 'Enter')) {
        Set-TuiCommandArgCompletion -View $View -Start $completion.ArgStart -End $completion.ArgEnd -Value $completion.Args[$completion.ArgSelected]
        $View.Dirty = $true; return $true
    }
    if ($Key.Key -ne 'Tab' -or -not $View.CommandCompleter) {
        return $false
    }
    $token = Get-TuiCommandArgToken -Text $editor.Text -Cursor $editor.Cursor
    if (-not $token) {
        return $false
    }
    try {
        $raw = @(& $View.CommandCompleter $token.Command $token.Arguments)
    }
    catch {
        return $false
    }
    $unique = [Collections.Generic.List[string]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($candidate in $raw) {
        $s = [string]$candidate
        if ($s -and $seen.Add($s)) {
            $unique.Add($s)
        }
    }
    if (-not $unique.Count) {
        return $false
    }
    $ordinal = [StringComparison]::OrdinalIgnoreCase
    $items = if ($token.Prefix) {
        $prefixed = @($unique | Where-Object { $_.StartsWith($token.Prefix, $ordinal) } | Select-Object -First 50)
        if ($prefixed.Count) {
            $prefixed
        }
        else {
            @($unique | Where-Object { $_.IndexOf($token.Prefix, $ordinal) -ge 0 } | Select-Object -First 50)
        }
    }
    else {
        @($unique | Select-Object -First 50)
    }
    $items = @($items)
    if (-not $items.Count) {
        return $false
    }
    if ($items.Count -eq 1) {
        Set-TuiCommandArgCompletion -View $View -Start $token.Start -End $editor.Cursor -Value $items[0]
    }
    else {
        $completion.Args = $items; $completion.ArgSelected = 0; $completion.ArgStart = $token.Start
        $completion.ArgEnd = $editor.Cursor; $completion.ArgText = $editor.Text
    }
    $View.Dirty = $true; $true
}
function Get-TuiCommandArgRow {
    [CmdletBinding()]
    param($View, [int]$Width, [int]$Limit)
    $completion = $View.Completion
    if (-not $completion.Args.Count -or $completion.ArgText -cne $View.Editor.Text) {
        return
    }
    $start = [Math]::Max(0, $completion.ArgSelected - $Limit + 1)
    for ($i = $start; $i -lt [Math]::Min($completion.Args.Count, $start + $Limit); $i++) {
        $line = Get-TuiSingleLine -Text ((($i -eq $completion.ArgSelected) ? '> ' : '  ') + $completion.Args[$i]) -Width $Width -Ascii $View.StatusBar.Ascii
        New-TuiFrameRow $line -Color ($i -eq $completion.ArgSelected ? 'Yellow' : 'BrightBlack')
    }
}
function Get-TuiFuzzyScore {
    [CmdletBinding()]
    param([string]$Candidate, [string]$Query)
    if (-not $Query -or -not $Candidate) {
        return -1
    }
    $q = $Query.ToLowerInvariant()
    $c = $Candidate.ToLowerInvariant()
    $qi = 0; $score = 0; $prev = -2
    $slash = $c.LastIndexOf('/')
    for ($ci = 0; $ci -lt $c.Length -and $qi -lt $q.Length; $ci++) {
        if ($c[$ci] -eq $q[$qi]) {
            $score += 10
            if ($ci -eq $prev + 1) {
                $score += 15
            }
            if ($ci -eq 0 -or $c[$ci - 1] -in @('/', '_', '-', '.', ' ')) {
                $score += 12
            }
            if ($ci -gt $slash) {
                $score += 8
            }
            $prev = $ci
            $qi++
        }
    }
    if ($qi -lt $q.Length) {
        return -1
    }
    $score - [Math]::Min(50, $c.Length)
}
function Get-TuiPathMatch {
    [CmdletBinding()]
    param($View, $Token)
    if (-not $View.PathCandidates) {
        return @()
    }
    try {
        $all = @(& $View.PathCandidates)
    }
    catch {
        return @()
    }
    $prefix = $Token.Prefix.Replace('\', '/')
    $ordinal = [StringComparison]::OrdinalIgnoreCase
    $tiers = @(
        { param($p) $p.StartsWith($prefix, $ordinal) },
        { param($p) $p.Substring($p.LastIndexOf('/') + 1).StartsWith($prefix, $ordinal) },
        { param($p) $Token.At -and $p.Contains($prefix, $ordinal) })
    foreach ($tier in $tiers) {
        $found = @($all | Where-Object { & $tier $_ } | Select-Object -First 50)
        if ($found.Count) {
            return $found
        }
    }
    if ($Token.At -and $prefix.Length -gt 0) {
        $scored = @(foreach ($candidate in $all) {
                $score = Get-TuiFuzzyScore -Candidate ([string]$candidate) -Query $prefix
                if ($score -ge 0) {
                    [pscustomobject]@{ Path = [string]$candidate; Score = $score }
                }
            })
        if ($scored.Count) {
            return @($scored | Sort-Object @{ Expression = 'Score'; Descending = $true }, Path | Select-Object -First 50 | ForEach-Object Path)
        }
    }
    @()
}
function Update-TuiLivePathFilter {
    [CmdletBinding()]
    param($View)
    $editor = $View.Editor; $completion = $View.Completion
    $token = Get-TuiPathToken -Text $editor.Text -Cursor $editor.Cursor
    if ($token -and $token.Start -eq $completion.PathStart) {
        $items = @(Get-TuiPathMatch -View $View -Token $token)
        if ($items.Count) {
            $completion.Paths = $items
            $completion.PathSelected = 0
            $completion.PathEnd = $editor.Cursor
            $completion.PathText = $editor.Text
            return
        }
    }
    $completion.Paths = @()
    $completion.PathLive = $false
}
function Set-TuiPathCompletion {
    [CmdletBinding()]
    param($View, [int]$Start, [int]$End, [string]$Path, [bool]$At)
    $editor = $View.Editor
    $prefix = $At ? '@' : ''
    $insert = if ($Path -match '\s') {
        $prefix + '"' + $Path + '"'
    }
    else {
        $prefix + $Path
    }
    if ($insert.EndsWith('"') -and $End -lt $editor.Text.Length -and $editor.Text[$End] -eq '"') {
        $End++
    }
    Save-TuiEditorUndo -View $View -Kind 'Complete' -Force
    $editor.Text = $editor.Text.Substring(0, $Start) + $insert + $editor.Text.Substring($End)
    $editor.Cursor = $Start + $insert.Length
    $View.Completion.Paths = @()
    $View.Completion.PathLive = $false
}
function Update-TuiPathCompletion {
    [CmdletBinding()]
    param($View, [ConsoleKeyInfo]$Key)
    $editor = $View.Editor; $completion = $View.Completion
    if ($editor.Paste -or $View.SessionView.Busy -or $Key.Modifiers -ne 0) {
        return $false
    }
    $open = $completion.Paths.Count -and $completion.PathText -ceq $editor.Text -and $completion.PathEnd -eq $editor.Cursor
    if (-not $open) {
        $completion.Paths = @()
        $completion.PathLive = $false
    }
    if ($open -and $Key.Key -in @('UpArrow', 'DownArrow')) {
        $count = $completion.Paths.Count
        $completion.PathSelected = ($completion.PathSelected + ($Key.Key -eq 'UpArrow' ? $count - 1 : 1)) % $count
        $View.Dirty = $true; return $true
    }
    if ($open -and $Key.Key -eq 'Escape') {
        $completion.Paths = @(); $completion.PathLive = $false; $View.Dirty = $true; return $true
    }
    if ($Key.Key -ne 'Tab') {
        return $false
    }
    if ($open) {
        Set-TuiPathCompletion -View $View -Start $completion.PathStart -End $completion.PathEnd -Path $completion.Paths[$completion.PathSelected] -At ($editor.Text[$completion.PathStart] -eq '@')
        $View.Dirty = $true; return $true
    }
    $token = Get-TuiPathToken -Text $editor.Text -Cursor $editor.Cursor
    $items = @($token ? (Get-TuiPathMatch -View $View -Token $token) : @())
    if ($items.Count -eq 1) {
        Set-TuiPathCompletion -View $View -Start $token.Start -End $editor.Cursor -Path $items[0] -At $token.At
    }
    elseif ($items.Count) {
        $completion.Paths = $items; $completion.PathSelected = 0; $completion.PathStart = $token.Start
        $completion.PathEnd = $editor.Cursor; $completion.PathText = $editor.Text; $completion.PathLive = $true
    }
    else {
        return $false
    }
    $View.Dirty = $true; $true
}
function Get-TuiPathRow {
    [CmdletBinding()]
    param($View, [int]$Width, [int]$Limit)
    $completion = $View.Completion
    if (-not $completion.Paths.Count -or $completion.PathText -cne $View.Editor.Text) {
        return
    }
    $start = [Math]::Max(0, $completion.PathSelected - $Limit + 1)
    for ($i = $start; $i -lt [Math]::Min($completion.Paths.Count, $start + $Limit); $i++) {
        $line = Get-TuiSingleLine -Text ((($i -eq $completion.PathSelected) ? '> ' : '  ') + $completion.Paths[$i]) -Width $Width -Ascii $View.StatusBar.Ascii
        New-TuiFrameRow $line -Color ($i -eq $completion.PathSelected ? 'Yellow' : 'BrightBlack')
    }
}
