#Requires -Version 7.6
function Test-TuiControlShortcut {
    [CmdletBinding()]
    param([ConsoleKeyInfo]$Key)
    # Windows AltGr includes Control; printable text is never a Ctrl shortcut.
    ($Key.Modifiers -band [ConsoleModifiers]::Control) -and -not (
        ($Key.Modifiers -band [ConsoleModifiers]::Alt) -and
        [int]$Key.KeyChar -ge 32 -and -not [char]::IsControl($Key.KeyChar))
}
function Save-TuiEditorUndo {
    [CmdletBinding()]
    param($View, [string]$Kind = '', [switch]$Force)
    $editor = $View.Editor
    if (-not $Force -and $Kind -and $editor.LastEditKind -ceq $Kind) {
        return
    }
    $text = $editor.PSObject.Methods['SnapshotDraft'] ? $editor.SnapshotDraft() : $editor.Text
    $cursor = $editor.Cursor
    if (-not $editor.UndoStack.Count -or
        -not [string]::Equals($editor.UndoStack[$editor.UndoStack.Count - 1].Text, $text, [StringComparison]::Ordinal) -or
        $editor.UndoStack[$editor.UndoStack.Count - 1].Cursor -ne $cursor) {
        $editor.UndoStack.Add([pscustomobject]@{ Text = $text; Cursor = $cursor })
        while ($editor.UndoStack.Count -gt 64) {
            $editor.UndoStack.RemoveAt(0)
        }
    }
    $editor.RedoStack.Clear()
    $editor.LastEditKind = $Kind
}
function Invoke-TuiEditorUndo {
    [CmdletBinding()]
    param($View)
    $editor = $View.Editor
    if (-not $editor.UndoStack.Count) {
        return $false
    }
    $current = [pscustomobject]@{ Text = $editor.Text; Cursor = $editor.Cursor }
    $editor.RedoStack.Add($current)
    while ($editor.RedoStack.Count -gt 64) {
        $editor.RedoStack.RemoveAt(0)
    }
    $entry = $editor.UndoStack[$editor.UndoStack.Count - 1]
    $editor.UndoStack.RemoveAt($editor.UndoStack.Count - 1)
    $editor.Text = $entry.Text
    $editor.Cursor = [Math]::Min($entry.Cursor, $entry.Text.Length)
    $editor.LastEditKind = ''
    $View.Completion.Text = ''; $View.Completion.Selected = 0; $View.Completion.Closed = $false
    $View.Completion.Paths = @(); $View.Completion.PathLive = $false; $View.Completion.Args = @()
    $View.Dirty = $true
    $true
}
function Invoke-TuiEditorRedo {
    [CmdletBinding()]
    param($View)
    $editor = $View.Editor
    if (-not $editor.RedoStack.Count) {
        return $false
    }
    $current = [pscustomobject]@{ Text = $editor.Text; Cursor = $editor.Cursor }
    $editor.UndoStack.Add($current)
    while ($editor.UndoStack.Count -gt 64) {
        $editor.UndoStack.RemoveAt(0)
    }
    $entry = $editor.RedoStack[$editor.RedoStack.Count - 1]
    $editor.RedoStack.RemoveAt($editor.RedoStack.Count - 1)
    $editor.Text = $entry.Text
    $editor.Cursor = [Math]::Min($entry.Cursor, $entry.Text.Length)
    $editor.LastEditKind = ''
    $View.Completion.Text = ''; $View.Completion.Selected = 0; $View.Completion.Closed = $false
    $View.Completion.Paths = @(); $View.Completion.PathLive = $false; $View.Completion.Args = @()
    $View.Dirty = $true
    $true
}
function Add-TuiEditorKill {
    [CmdletBinding()]
    param($View, [AllowEmptyString()][string]$Text)
    if (-not $Text) {
        return
    }
    $View.Editor.KillRing.Add($Text)
    while ($View.Editor.KillRing.Count -gt 16) {
        $View.Editor.KillRing.RemoveAt(0)
    }
}
function Invoke-TuiEditorYank {
    [CmdletBinding()]
    param($View)
    $editor = $View.Editor
    if ($editor.KillRing.Count) {
        Save-TuiEditorUndo -View $View -Kind 'Yank' -Force
        $yanked = $editor.KillRing[$editor.KillRing.Count - 1]
        $editor.InsertText($yanked)
        $View.Completion.Text = ''; $View.Completion.Selected = 0; $View.Completion.Closed = $false
        $View.Completion.Paths = @(); $View.Completion.PathLive = $false; $View.Completion.Args = @()
        $editor.LastEditKind = 'Yank'
        $View.Dirty = $true
        return $true
    }
    if ($editor.RedoStack.Count) {
        return Invoke-TuiEditorRedo -View $View
    }
    $false
}
function Find-TuiHistoryMatch {
    [CmdletBinding()]
    param($History, [AllowEmptyString()][string]$Query, [int]$StartIndex)
    if (-not $History -or -not $History.Count) {
        return -1
    }
    $from = [Math]::Min($StartIndex, $History.Count - 1)
    for ($i = $from; $i -ge 0; $i--) {
        if (-not $Query -or $History[$i].IndexOf($Query, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
            return $i
        }
    }
    -1
}
function Update-TuiHistorySearch {
    [CmdletBinding()]
    param($View, [ConsoleKeyInfo]$Key)
    $editor = $View.Editor
    $search = $editor.Search
    if (-not $search) {
        return $false
    }
    $control = Test-TuiControlShortcut $Key
    $alt = [bool]($Key.Modifiers -band [ConsoleModifiers]::Alt) -and -not ($Key.Modifiers -band [ConsoleModifiers]::Control)
    if ($Key.Key -eq 'Escape' -or ($control -and $Key.Key -in @('C', 'G'))) {
        $editor.Text = $search.SavedText
        $editor.Cursor = [Math]::Min($search.SavedCursor, $editor.Text.Length)
        $editor.Search = $null
        $View.Dirty = $true
        return $true
    }
    if ($control -and $Key.Key -eq 'R') {
        $next = if ($search.MatchIndex -gt 0) {
            Find-TuiHistoryMatch -History $editor.History -Query $search.Query -StartIndex ($search.MatchIndex - 1)
        }
        else {
            -1
        }
        if ($next -lt 0 -and $editor.History.Count) {
            $next = Find-TuiHistoryMatch -History $editor.History -Query $search.Query -StartIndex ($editor.History.Count - 1)
        }
        $search.MatchIndex = $next
        $View.Dirty = $true
        return $true
    }
    if ($Key.Key -in @('Enter', 'Tab', 'LeftArrow', 'RightArrow', 'Home', 'End') -and -not $control -and -not $alt) {
        if ($search.MatchIndex -ge 0 -and $search.MatchIndex -lt $editor.History.Count) {
            Save-TuiEditorUndo -View $View -Kind 'Search' -Force
            $editor.Text = $editor.History[$search.MatchIndex]
            $editor.Cursor = $editor.Text.Length
        }
        $editor.Search = $null
        $View.Dirty = $true
        return $true
    }
    if ($Key.Key -eq 'Backspace' -and -not $control -and -not $alt) {
        if ($search.Query.Length -gt 0) {
            $prev = Get-TuiPreviousGraphemeIndex -Text $search.Query -Cursor $search.Query.Length
            $search.Query = $search.Query.Substring(0, $prev)
            $search.MatchIndex = Find-TuiHistoryMatch -History $editor.History -Query $search.Query -StartIndex ($editor.History.Count - 1)
            $View.Dirty = $true
        }
        return $true
    }
    if (-not [char]::IsControl($Key.KeyChar) -and -not $control -and -not $alt) {
        $search.Query += [string]$Key.KeyChar
        $search.MatchIndex = Find-TuiHistoryMatch -History $editor.History -Query $search.Query -StartIndex ($editor.History.Count - 1)
        $View.Dirty = $true
        return $true
    }
    $true
}
function Add-TuiEditorText {
    [CmdletBinding()]
    param($View, [string]$Text)
    Save-TuiEditorUndo -View $View -Kind 'Insert'
    $View.Editor.InsertText($Text)
    if ($Text.Contains("`n") -and -not $View.Editor.Paste -and -not $View.Editor.BracketedPaste) {
        $View.Editor.LastEditKind = ''
    }
    $View.Completion.Text = ''; $View.Completion.Selected = 0; $View.Completion.Closed = $false; $View.Completion.Args = @()
    if ($View.Completion.Paths.Count -and $View.Completion.PathLive) {
        Update-TuiLivePathFilter -View $View
    }
    else {
        $View.Completion.Paths = @(); $View.Completion.PathLive = $false
    }
    $View.Dirty = $true
}
function Get-TuiPreviousGraphemeIndex {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text, [int]$Cursor)
    $pos = [Math]::Min([Math]::Max(0, $Cursor), $Text.Length)
    if ($pos -le 0) {
        return 0
    }
    if ([int]$Text[$pos - 1] -ge 32 -and [int]$Text[$pos - 1] -le 126) {
        return $pos - 1
    }
    $start = $pos - 1 -gt 0 ? $Text.LastIndexOf("`n", $pos - 2) + 1 : 0
    $boundaries = [Globalization.StringInfo]::ParseCombiningCharacters($Text.Substring($start, $pos - $start))
    if (-not $boundaries.Length) {
        return $pos - 1
    }
    $start + $boundaries[$boundaries.Length - 1]
}
function Get-TuiNextGraphemeIndex {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text, [int]$Cursor)
    $pos = [Math]::Min([Math]::Max(0, $Cursor), $Text.Length)
    if ($pos -ge $Text.Length) {
        return $Text.Length
    }
    $element = [Globalization.StringInfo]::GetNextTextElement($Text, $pos)
    [Math]::Min($Text.Length, $pos + [Math]::Max(1, $element.Length))
}
function Get-TuiLineColumnOffset {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Line, [int]$TargetWidth)
    if ($TargetWidth -le 0 -or -not $Line) {
        return 0
    }
    if ($Line -notmatch '[^\x20-\x7E]') {
        return [Math]::Min($TargetWidth, $Line.Length)
    }
    $offset = 0
    $width = 0
    $enumerator = [Globalization.StringInfo]::GetTextElementEnumerator($Line)
    while ($enumerator.MoveNext()) {
        $glyph = $enumerator.GetTextElement()
        $cells = $glyph.Length -eq 1 -and $glyph[0] -ge ' ' -and $glyph[0] -le '~' ? 1 : (Get-TuiGlyphWidth -Glyph $glyph)
        if ($width + $cells -gt $TargetWidth) {
            break
        }
        $width += $cells
        $offset += $glyph.Length
    }
    $offset
}
function Update-TuiBracketedPaste {
    [CmdletBinding()]
    param($View, [ConsoleKeyInfo]$Key, [bool]$MoreKeys = $false)
    $editor = $View.Editor
    $seq = [string]$editor.PasteSequence
    $control = Test-TuiControlShortcut $Key
    $alt = [bool]($Key.Modifiers -band [ConsoleModifiers]::Alt) -and -not ($Key.Modifiers -band [ConsoleModifiers]::Control)
    if ($seq) {
        $ch = $Key.KeyChar
        $canAccept = -not $control -and -not $alt -and $ch -ne [char]0
        if ($canAccept) {
            if ($seq -ceq "`e" -and $ch -eq '[') {
                $editor.PasteSequence = "`e["
                return 'Consumed'
            }
            if ($seq -ceq "`e[" -and $ch -cin @('1', '2', '<')) {
                $editor.PasteSequence = $seq + $ch
                return 'Consumed'
            }
            if ($seq.StartsWith("`e[2", [StringComparison]::Ordinal)) {
                $next = $seq + $ch
                if ($seq -ceq "`e[2" -and $ch -cin @('0', '7')) {
                    $editor.PasteSequence = $next; return 'Consumed'
                }
                if ($seq -ceq "`e[20" -and $ch -cin @('0', '1')) {
                    $editor.PasteSequence = $next; return 'Consumed'
                }
                if ($seq -cin @("`e[200", "`e[201") -and $ch -eq '~') {
                    $editor.PasteSequence = ''
                    if ($next -ceq "`e[200~") {
                        $editor.BracketedPaste = $true
                    }
                    else {
                        $editor.BracketedPaste = $false
                        $View.BurstReturn = $false
                    }
                    $View.Dirty = $true
                    return 'Consumed'
                }
                if ($seq -ceq "`e[27" -and $ch -eq ';') {
                    $editor.PasteSequence = $next; return 'Consumed'
                }
                if ($seq.StartsWith("`e[27;", [StringComparison]::Ordinal) -and $seq.Length -lt 24) {
                    if ($ch -eq '~') {
                        $editor.PasteSequence = ''
                        if ($next -cmatch '^\x1b\[27;(\d+);13~$') {
                            if (-not $View.SessionView.Busy) {
                                Add-TuiEditorText $View "`n"
                            }
                            return 'Consumed'
                        }
                        if ($next -cmatch '^\x1b\[27;\d+;\d+~$') {
                            return 'Consumed'
                        }
                    }
                    elseif (($ch -ge '0' -and $ch -le '9') -or $ch -eq ';') {
                        $editor.PasteSequence = $next; return 'Consumed'
                    }
                }
            }
            elseif ($seq.StartsWith("`e[1", [StringComparison]::Ordinal)) {
                $next = $seq + $ch
                if ($seq -ceq "`e[1" -and $ch -eq '3') {
                    $editor.PasteSequence = $next; return 'Consumed'
                }
                if ($seq.StartsWith("`e[13", [StringComparison]::Ordinal) -and $seq.Length -lt 24) {
                    if ($ch -eq 'u') {
                        $editor.PasteSequence = ''
                        if ($next -cmatch '^\x1b\[13(?:;(\d+)(?::(\d+))?)?u$') {
                            $mod = $Matches[1] ? [int]$Matches[1] : 1
                            $eventType = $Matches[2] ? [int]$Matches[2] : 1
                            if ($eventType -ne 3 -and $mod -gt 1 -and -not $View.SessionView.Busy) {
                                Add-TuiEditorText $View "`n"
                            }
                            return 'Consumed'
                        }
                    }
                    elseif (($ch -ge '0' -and $ch -le '9') -or $ch -eq ';' -or $ch -eq ':') {
                        $editor.PasteSequence = $next; return 'Consumed'
                    }
                }
            }
            elseif ($seq.StartsWith("`e[<", [StringComparison]::Ordinal) -and $seq.Length -lt 32) {
                $next = $seq + $ch
                if ($ch -ceq 'M' -or $ch -ceq 'm') {
                    $editor.PasteSequence = ''
                    if ($next -cmatch '^\x1b\[<(\d+);(\d+);(\d+)([Mm])$') {
                        $code = [int]$Matches[1]
                        $final = $Matches[4]
                        if ($final -ceq 'M') {
                            $button = $code -band 0x43
                            if ($button -eq 64) {
                                $View.Viewport.ScrollOffset = [Math]::Min($View.Viewport.MaxScroll, $View.Viewport.ScrollOffset + 3)
                                $View.Dirty = $true
                            }
                            elseif ($button -eq 65) {
                                $View.Viewport.ScrollOffset = [Math]::Max(0, $View.Viewport.ScrollOffset - 3)
                                $View.Dirty = $true
                            }
                        }
                        return 'Consumed'
                    }
                }
                elseif (($ch -ge '0' -and $ch -le '9') -or $ch -eq ';') {
                    $editor.PasteSequence = $next; return 'Consumed'
                }
            }
        }
        $buffered = $seq.Length -gt 1 ? $seq.Substring(1) : ''
        $editor.PasteSequence = ''
        if ($View.SessionView.Busy -and -not $editor.BracketedPaste -and $seq -ceq "`e") {
            return 'Cancel'
        }
        if ($buffered) {
            Add-TuiEditorText $View $buffered
        }
    }
    if (-not $control -and -not $alt -and ($Key.Key -eq 'Escape' -or [int]$Key.KeyChar -eq 27)) {
        $completionOpen = -not $View.SessionView.Busy -and (
            $null -ne $editor.Search -or
            ($View.Completion.Paths.Count -and $View.Completion.PathText -ceq $editor.Text -and $View.Completion.PathEnd -eq $editor.Cursor) -or
            ($View.Completion.Args.Count -and $View.Completion.ArgText -ceq $editor.Text -and $View.Completion.ArgEnd -eq $editor.Cursor) -or
            (-not $View.Completion.Closed -and @(Get-TuiCommandMatch $View).Count -gt 0))
        if ($MoreKeys -or $editor.BracketedPaste -or (-not $View.SessionView.Busy -and -not $completionOpen)) {
            $editor.PasteSequence = "`e"
            return 'Consumed'
        }
    }
    elseif ($alt -and $Key.KeyChar -eq '[') {
        $editor.PasteSequence = "`e["
        return 'Consumed'
    }
    ''
}
function Get-TuiEditorWordBoundary {
    [CmdletBinding()]
    param([string]$Text, [int]$Cursor, [bool]$Forward, [bool]$Whitespace = $false)
    $word = $Whitespace ? { -not [char]::IsWhiteSpace($args[0]) } : { [char]::IsLetterOrDigit($args[0]) -or $args[0] -eq '_' }
    $step = $Forward ? 1 : -1
    $index = $Cursor
    foreach ($inWord in @($false, $true)) {
        while ($index + ($Forward ? 0 : -1) -ge 0 -and $index + ($Forward ? 0 : -1) -lt $Text.Length -and ([bool](& $word $Text[$index + ($Forward ? 0 : -1)]) -eq $inWord)) {
            $index += $step
        }
    }
    $index
}
function Invoke-TuiEditorLineKey {
    # Readline keys on the logical line around the cursor; returns whether the key was one of them.
    [CmdletBinding()]
    param($View, [ConsoleKeyInfo]$Key)
    $control = Test-TuiControlShortcut $Key
    $alt = [bool]($Key.Modifiers -band [ConsoleModifiers]::Alt) -and -not ($Key.Modifiers -band [ConsoleModifiers]::Control)
    $name = [string]$Key.Key
    if (-not ($control ? $name -cin @('A', 'E', 'U', 'K', 'W', 'LeftArrow', 'RightArrow') : $alt -and $name -cin @('B', 'F', 'Backspace'))) {
        return $false
    }
    $editor = $View.Editor; $text = $editor.Text; $cursor = [Math]::Min($editor.Cursor, $text.Length)
    $lineStart = $cursor -gt 0 ? $text.LastIndexOf("`n", $cursor - 1) + 1 : 0
    $lineEnd = $text.IndexOf("`n", $cursor)
    if ($lineEnd -lt 0) {
        $lineEnd = $text.Length
    }
    $remove = $null
    if ($control -and -not $alt) {
        switch ($name) {
            A {
                $editor.Cursor = $lineStart
            }
            E {
                $editor.Cursor = $lineEnd
            }
            U {
                $remove = @($lineStart, $cursor)
            }
            K {
                $remove = @($cursor, ($cursor -eq $lineEnd -and $lineEnd -lt $text.Length ? $lineEnd + 1 : $lineEnd))
            }
            W {
                $remove = @((Get-TuiEditorWordBoundary -Text $text -Cursor $cursor -Forward $false -Whitespace $true), $cursor)
            }
            LeftArrow {
                $editor.Cursor = Get-TuiEditorWordBoundary -Text $text -Cursor $cursor -Forward $false
            }
            RightArrow {
                $editor.Cursor = Get-TuiEditorWordBoundary -Text $text -Cursor $cursor -Forward $true
            }
            default {
                return $false
            }
        }
    }
    elseif ($alt) {
        switch ($name) {
            B {
                $editor.Cursor = Get-TuiEditorWordBoundary -Text $text -Cursor $cursor -Forward $false
            }
            F {
                $editor.Cursor = Get-TuiEditorWordBoundary -Text $text -Cursor $cursor -Forward $true
            }
            Backspace {
                $remove = @((Get-TuiEditorWordBoundary -Text $text -Cursor $cursor -Forward $false), $cursor)
            }
            default {
                return $false
            }
        }
    }
    else {
        return $false
    }
    if ($remove -and $remove[1] -gt $remove[0]) {
        Save-TuiEditorUndo -View $View -Kind 'Kill' -Force
        Add-TuiEditorKill -View $View -Text $text.Substring($remove[0], $remove[1] - $remove[0])
        $editor.Text = $text.Remove($remove[0], $remove[1] - $remove[0])
        $editor.Cursor = $remove[0]
    }
    $View.Dirty = $true
    $true
}
function Invoke-TuiAltShortcut {
    [CmdletBinding()]
    param($View, [ConsoleKeyInfo]$Key)
    $alt = [bool]($Key.Modifiers -band [ConsoleModifiers]::Alt) -and -not ($Key.Modifiers -band [ConsoleModifiers]::Control)
    if (-not $alt) {
        return $null
    }
    $editor = $View.Editor
    $awaitingApproval = (Test-TuiRecordProperty $View.SessionView.LastResult 'AgentSummary') -and $View.SessionView.LastResult.AgentSummary.StopReason -ceq 'AwaitingApproval'
    switch ([string]$Key.Key) {
        Z {
            $null = Invoke-TuiEditorRedo -View $View
            return [pscustomobject]@{ Handled = $true; Result = $null }
        }
        E {
            if (-not $View.SessionView.Busy -and -not $editor.Paste) {
                return [pscustomobject]@{ Handled = $true; Result = [pscustomobject]@{ Action = 'ExternalEditor'; Prompt = '' } }
            }
            return [pscustomobject]@{ Handled = $true; Result = $null }
        }
        P {
            $editor.Paste = -not $editor.Paste
            $View.StatusBar.Text = $editor.Paste ? 'Paste mode ON (F2 / Alt+P to finish)' : 'Ready'
            $View.Dirty = $true
            return [pscustomobject]@{ Handled = $true; Result = $null }
        }
        R {
            if ((-not $View.SessionView.Busy -or $awaitingApproval) -and -not $editor.Paste -and $View.SessionView.Operation -and $View.SessionView.Operation.Status -eq 'Ready') {
                return [pscustomobject]@{ Handled = $true; Result = [pscustomobject]@{ Action = 'Review'; Prompt = '/approve' } }
            }
            return [pscustomobject]@{ Handled = $true; Result = $null }
        }
        X {
            if ((-not $View.SessionView.Busy -or $awaitingApproval) -and -not $editor.Paste -and $View.SessionView.Operation -and $View.SessionView.Operation.Status -eq 'Ready') {
                return [pscustomobject]@{ Handled = $true; Result = [pscustomobject]@{ Action = 'Shortcut'; Prompt = '/cancel' } }
            }
            return [pscustomobject]@{ Handled = $true; Result = $null }
        }
        L {
            if (-not $View.SessionView.Busy -and -not $editor.Paste) {
                return [pscustomobject]@{ Handled = $true; Result = [pscustomobject]@{ Action = 'Shortcut'; Prompt = '/logs' } }
            }
            return [pscustomobject]@{ Handled = $true; Result = $null }
        }
        D {
            $View.Panels.ShowDiagnostics = -not $View.Panels.ShowDiagnostics
            $View.Dirty = $true
            return [pscustomobject]@{ Handled = $true; Result = $null }
        }
        N {
            if ($View.SessionView.Diagnostics.Count) {
                $View.Panels.SelectedDiagnostic = ($View.Panels.SelectedDiagnostic + 1) % $View.SessionView.Diagnostics.Count
                $View.Dirty = $true
            }
            return [pscustomobject]@{ Handled = $true; Result = $null }
        }
        J {
            if ($View.SessionView.Diagnostics.Count) {
                $View.Panels.CodeLine = [Math]::Max(1, $View.SessionView.Diagnostics[$View.Panels.SelectedDiagnostic].Line)
                $View.Viewport.ScrollOffset = 0
                $View.Panels.ShowDiagnostics = $false
                $View.Dirty = $true
            }
            return [pscustomobject]@{ Handled = $true; Result = $null }
        }
        V {
            $View.Panels.ShowDiff = -not $View.Panels.ShowDiff
            $View.Dirty = $true
            return [pscustomobject]@{ Handled = $true; Result = $null }
        }
        G {
            $View.StatusBar.CodeGutter = -not $View.StatusBar.CodeGutter
            $View.Dirty = $true
            return [pscustomobject]@{ Handled = $true; Result = $null }
        }
        UpArrow {
            $View.Panels.CodeLine = [Math]::Max(1, $View.Panels.CodeLine - 10)
            $View.Dirty = $true
            return [pscustomobject]@{ Handled = $true; Result = $null }
        }
        PageUp {
            $View.Panels.CodeLine = [Math]::Max(1, $View.Panels.CodeLine - 10)
            $View.Dirty = $true
            return [pscustomobject]@{ Handled = $true; Result = $null }
        }
        DownArrow {
            $View.Panels.CodeLine += 10
            $View.Dirty = $true
            return [pscustomobject]@{ Handled = $true; Result = $null }
        }
        PageDown {
            $View.Panels.CodeLine += 10
            $View.Dirty = $true
            return [pscustomobject]@{ Handled = $true; Result = $null }
        }
        F {
            if (-not $editor.HasText()) {
                $View.Panels.ShowDiff = -not $View.Panels.ShowDiff
                $View.Dirty = $true
                return [pscustomobject]@{ Handled = $true; Result = $null }
            }
        }
    }
    $null
}
function Update-TuiEditor {
    [CmdletBinding()]
    param($View, [ConsoleKeyInfo]$Key, [bool]$MoreKeys = $false, [long]$Now = ([Environment]::TickCount64))
    $editor = $View.Editor
    $pasteState = Update-TuiBracketedPaste -View $View -Key $Key -MoreKeys $MoreKeys
    if ($pasteState -ceq 'Consumed') {
        return
    }
    if ($pasteState -ceq 'Cancel') {
        return [pscustomobject]@{ Action = 'Cancel'; Prompt = '' }
    }
    $inPaste = $editor.Paste -or $editor.BracketedPaste
    # A pasted CRLF arrives as Enter then LF in one burst (Windows Terminal) or over a PTY; it is one line break.
    $afterReturn = $View.BurstReturn
    $View.BurstReturn = ($MoreKeys -or $inPaste) -and $Key.Key -eq 'Enter' -and [int]$Key.KeyChar -eq 13
    if ($afterReturn -and [int]$Key.KeyChar -eq 10 -and ($Key.Modifiers -eq 0 -or $Key.Key -eq 'Enter')) {
        return
    }
    $control = Test-TuiControlShortcut $Key
    if ($editor.Search) {
        $null = Update-TuiHistorySearch -View $View -Key $Key
        return
    }
    if ($editor.ChordPrefix -ceq 'CtrlX') {
        $editor.ChordPrefix = ''
        if ($Key.Key -eq 'E' -and -not $View.SessionView.Busy -and -not $inPaste) {
            return [pscustomobject]@{ Action = 'ExternalEditor'; Prompt = '' }
        }
    }
    if ($editor.BracketedPaste) {
        if ($control -and $Key.Key -in @('C', 'D')) {
            $editor.BracketedPaste = $false
            $editor.PasteSequence = ''
        }
        else {
            if (-not [char]::IsControl($Key.KeyChar) -and -not $control) {
                Add-TuiEditorText $View ([string]$Key.KeyChar); return
            }
            if ($Key.Key -eq 'Tab' -and -not $control) {
                Add-TuiEditorText $View "`t"; return
            }
            if ($Key.Key -eq 'Enter' -or [int]$Key.KeyChar -in @(10, 13)) {
                Add-TuiEditorText $View "`n"; return
            }
            return
        }
    }
    $altHandled = Invoke-TuiAltShortcut -View $View -Key $Key
    if ($altHandled) {
        return $altHandled.Result
    }
    if (Invoke-TuiEditorLineKey -View $View -Key $Key) {
        return
    }
    if (-not [char]::IsControl($Key.KeyChar) -and -not $control) {
        Add-TuiEditorText $View ([string]$Key.KeyChar); return
    }
    if (-not $View.SessionView.Busy -and -not $control) {
        if ($Key.Key -eq 'Tab' -and $inPaste) {
            Add-TuiEditorText $View "`t"; return
        }
        if (($Key.Key -eq 'Enter' -and ($inPaste -or $MoreKeys -or $Key.Modifiers -ne 0)) -or [int]$Key.KeyChar -eq 10) {
            if (-not $inPaste -and $MoreKeys -and $Key.Modifiers -eq 0 -and -not $editor.HasText()) {
                $editor.Text = ''; $editor.Cursor = 0; $View.Dirty = $true; return
            }
            Add-TuiEditorText $View "`n"; return
        }
    }
    if (Update-TuiCommandCompletion -View $View -Key $Key -MoreKeys $MoreKeys) {
        return
    }
    if (Update-TuiCommandArgCompletion -View $View -Key $Key) {
        return
    }
    if (Update-TuiPathCompletion -View $View -Key $Key) {
        return
    }
    if ($control -and -not ($Key.Modifiers -band [ConsoleModifiers]::Alt)) {
        if ($Key.Key -eq 'Z' -or [int]$Key.KeyChar -eq 31 -or ($Key.Key -eq 'OemMinus' -and ($Key.Modifiers -band [ConsoleModifiers]::Shift))) {
            if ($Key.Key -eq 'Z' -and ($Key.Modifiers -band [ConsoleModifiers]::Shift)) {
                $null = Invoke-TuiEditorRedo -View $View
            }
            else {
                $null = Invoke-TuiEditorUndo -View $View
            }
            return
        }
        if ($Key.Key -eq 'Y') {
            $null = Invoke-TuiEditorYank -View $View
            return
        }
        if ($Key.Key -eq 'R' -and -not $View.SessionView.Busy -and -not $inPaste) {
            $matchIdx = Find-TuiHistoryMatch -History $editor.History -Query '' -StartIndex ($editor.History.Count - 1)
            $editor.Search = [pscustomobject]@{ Query = ''; MatchIndex = $matchIdx; SavedText = $editor.Text; SavedCursor = $editor.Cursor }
            $View.Dirty = $true
            return
        }
        if ($Key.Key -eq 'X' -and -not $View.SessionView.Busy -and -not $inPaste) {
            $editor.ChordPrefix = 'CtrlX'
            return
        }
    }
    $awaitingApproval = (Test-TuiRecordProperty $View.SessionView.LastResult 'AgentSummary') -and $View.SessionView.LastResult.AgentSummary.StopReason -ceq 'AwaitingApproval'
    if ($control -and $Key.Key -eq 'C') {
        $action = if ($Now - $View.LastControlC -le 1000) {
            'Quit'
        }
        elseif ($View.SessionView.Busy) {
            'Cancel'
        }
        else {
            'Clear'
        }
        $View.LastControlC = $Now
        if ($action -eq 'Quit') {
            $View.Quit = $true
        }
        if ($action -eq 'Clear') {
            if ($editor.Text.Length -gt 0) {
                Save-TuiEditorUndo -View $View -Kind 'Clear' -Force
            }
            $editor.Text = ''
            $editor.Cursor = 0
            $editor.SavedDraft = $null
            $editor.HistoryIndex = $editor.History.Count
            $View.Dirty = $true
        }
        return [pscustomobject]@{
            Action = $action
            Prompt = ''
        }
    }
    if ($control -and $Key.Key -eq 'D') {
        $View.Quit = $true
        return [pscustomobject]@{
            Action = 'Quit'
            Prompt = ''
        }
    }
    if ($control -and $Key.Key -eq 'O') {
        $View.Panels.ExpandTools = -not $View.Panels.ExpandTools
        $View.Dirty = $true
        return
    }
    if ($Key.Key -eq 'Escape') {
        if ($View.SessionView.Busy) {
            return [pscustomobject]@{ Action = 'Cancel'; Prompt = '' }
        }
        return
    }
    if ($control -and $Key.Key -in @('Home', 'End', 'UpArrow', 'DownArrow')) {
        switch ($Key.Key) {
            Home {
                $View.Viewport.ScrollOffset = $View.Viewport.MaxScroll
            }
            End {
                $View.Viewport.ScrollOffset = 0
            }
            UpArrow {
                $View.Viewport.ScrollOffset = [Math]::Min($View.Viewport.MaxScroll, $View.Viewport.ScrollOffset + 1)
            }
            DownArrow {
                $View.Viewport.ScrollOffset = [Math]::Max(0, $View.Viewport.ScrollOffset - 1)
            }
        }
        $View.Dirty = $true
        return
    }
    # LF is portable even when a terminal cannot distinguish modified Enter.
    if ([int]$Key.KeyChar -eq 10 -or ($control -and $Key.Key -eq 'J')) {
        if (-not $View.SessionView.Busy) {
            Add-TuiEditorText $View "`n"
        }
        return
    }
    switch ($Key.Key) {
        F5 {
            if ((-not $View.SessionView.Busy -or $awaitingApproval) -and -not $editor.Paste -and $View.SessionView.Operation -and $View.SessionView.Operation.Status -eq 'Ready') {
                return [pscustomobject]@{ Action = 'Review'; Prompt = '/approve' }
            }
        }
        F10 {
            if ((-not $View.SessionView.Busy -or $awaitingApproval) -and -not $editor.Paste -and $View.SessionView.Operation -and $View.SessionView.Operation.Status -eq 'Ready') {
                return [pscustomobject]@{ Action = 'Shortcut'; Prompt = '/cancel' }
            }
        }
        F12 {
            if (-not $View.SessionView.Busy -and -not $editor.Paste) {
                return [pscustomobject]@{ Action = 'Shortcut'; Prompt = '/logs' }
            }
        }
        F2 {
            $editor.Paste = -not $editor.Paste
            $View.StatusBar.Text = if ($editor.Paste) {
                'Paste mode ON (F2 to finish)'
            }
            else {
                'Ready'
            }
        }
        F3 {
            $View.Panels.CodeLine = [Math]::Max(1, $View.Panels.CodeLine - 10)
        }
        F4 {
            $View.Panels.CodeLine += 10
        }
        F6 {
            $View.Panels.ShowDiff = -not $View.Panels.ShowDiff
        }
        F7 {
            $View.Panels.ShowDiagnostics = -not $View.Panels.ShowDiagnostics
        }
        F8 {
            if ($View.SessionView.Diagnostics.Count) {
                $View.Panels.SelectedDiagnostic = ($View.Panels.SelectedDiagnostic + 1) % $View.SessionView.Diagnostics.Count
            }
        }
        F9 {
            if ($View.SessionView.Diagnostics.Count) {
                $View.Panels.CodeLine = [Math]::Max(1, $View.SessionView.Diagnostics[$View.Panels.SelectedDiagnostic].Line)
                $View.Viewport.ScrollOffset = 0
                $View.Panels.ShowDiagnostics = $false
            }
        }
        PageUp {
            $View.Viewport.ScrollOffset = [Math]::Min($View.Viewport.MaxScroll, $View.Viewport.ScrollOffset + [Math]::Max(1, $View.Viewport.PaneHeight - 1))
        }
        PageDown {
            $View.Viewport.ScrollOffset = [Math]::Max(0, $View.Viewport.ScrollOffset - [Math]::Max(1, $View.Viewport.PaneHeight - 1))
        }
        default {
            $text = $editor.Text.Trim()
            # While a run works, Enter with text sends it to the run as a note; an empty Enter does nothing.
            if ($View.SessionView.Busy -and $Key.Key -eq 'Enter' -and -not $text -and -not $awaitingApproval) {
                return
            }
            switch ($Key.Key) {
                Enter {
                    if (-not $text -and -not $editor.Paste -and -not $MoreKeys -and $Key.Modifiers -eq 0 -and $View.StatusBar.Text -eq 'Stopped' -and -not $View.SessionView.RetryPrompt) {
                        $View.StatusBar.Text = 'Ready'; $View.Dirty = $true; return
                    }
                    if (-not $text -and -not $editor.Paste -and -not $MoreKeys -and $Key.Modifiers -eq 0 -and $View.SessionView.RetryPrompt) {
                        return [pscustomobject]@{ Action = 'Send'; Prompt = $View.SessionView.RetryPrompt }
                    }
                    if ($View.StatusBar.ReviewOnEmptyEnter -and -not $text -and -not $editor.Paste -and -not $MoreKeys -and $Key.Modifiers -eq 0 -and
                        $View.SessionView.Operation -and $View.SessionView.Operation.Status -eq 'Ready') {
                        return [pscustomobject]@{ Action = 'Review'; Prompt = '/approve' }
                    }
                    if (-not $text -and -not $editor.Paste -and $Key.Modifiers -eq 0 -and $MoreKeys) {
                        $editor.Text = ''; $editor.Cursor = 0; $View.Dirty = $true; return
                    }
                    if ($Key.Modifiers -ne 0 -or $MoreKeys -or $editor.Paste -or
                        ($editor.Text.TrimEnd().EndsWith('`') -and $editor.Text.TrimEnd() -notmatch '(?m)^ {0,3}`{3,}\z')) {
                        $editor.Text = $editor.Text.Insert($editor.Cursor, "`n")
                        $editor.Cursor++
                    }
                    else {
                        return [pscustomobject]@{
                            Action = 'Send'
                            Prompt = $editor.Text
                        }
                    }
                }
                Tab {
                    if ($editor.Paste -and -not $control) {
                        $editor.Text = $editor.Text.Insert($editor.Cursor, "`t")
                        $editor.Cursor++
                    }
                }
                Backspace {
                    if ($editor.Cursor -gt 0) {
                        Save-TuiEditorUndo -View $View -Kind 'Delete'
                        $prev = Get-TuiPreviousGraphemeIndex -Text $editor.Text -Cursor $editor.Cursor
                        $editor.Text = $editor.Text.Remove($prev, $editor.Cursor - $prev)
                        $editor.Cursor = $prev
                        if ($View.Completion.Paths.Count -and $View.Completion.PathLive) {
                            Update-TuiLivePathFilter -View $View
                        }
                    }
                }
                Delete {
                    if ($editor.Cursor -lt $editor.Text.Length) {
                        Save-TuiEditorUndo -View $View -Kind 'Delete'
                        $next = Get-TuiNextGraphemeIndex -Text $editor.Text -Cursor $editor.Cursor
                        $editor.Text = $editor.Text.Remove($editor.Cursor, $next - $editor.Cursor)
                    }
                }
                LeftArrow {
                    $editor.Cursor = Get-TuiPreviousGraphemeIndex -Text $editor.Text -Cursor $editor.Cursor
                }
                RightArrow {
                    $editor.Cursor = Get-TuiNextGraphemeIndex -Text $editor.Text -Cursor $editor.Cursor
                }
                Home {
                    $text = $editor.Text
                    $cursor = [Math]::Min($editor.Cursor, $text.Length)
                    $editor.Cursor = $cursor -gt 0 ? $text.LastIndexOf("`n", $cursor - 1) + 1 : 0
                }
                End {
                    $text = $editor.Text
                    $cursor = [Math]::Min($editor.Cursor, $text.Length)
                    $lineEnd = $text.IndexOf("`n", $cursor)
                    if ($lineEnd -lt 0) {
                        $lineEnd = $text.Length
                    }
                    elseif ($lineEnd -gt 0 -and $text[$lineEnd - 1] -eq "`r") {
                        $lineEnd--
                    }
                    $editor.Cursor = $lineEnd
                }
                UpArrow {
                    $text = $editor.Text
                    $cursor = [Math]::Min($editor.Cursor, $text.Length)
                    $lineStart = $cursor -gt 0 ? $text.LastIndexOf("`n", $cursor - 1) + 1 : 0
                    if ($lineStart -gt 0) {
                        $prevEnd = $lineStart - 1
                        if ($prevEnd -gt 0 -and $text[$prevEnd - 1] -eq "`r") {
                            $prevEnd--
                        }
                        $prevStart = $prevEnd -gt 0 ? $text.LastIndexOf("`n", $prevEnd - 1) + 1 : 0
                        $colWidth = Get-TuiTextWidth ($text.Substring($lineStart, $cursor - $lineStart))
                        $editor.Cursor = $prevStart + (Get-TuiLineColumnOffset -Line ($text.Substring($prevStart, $prevEnd - $prevStart)) -TargetWidth $colWidth)
                    }
                    elseif ($editor.History.Count) {
                        if ($editor.HistoryIndex -ge $editor.History.Count) {
                            $editor.SavedDraft = $text
                        }
                        $editor.HistoryIndex = [Math]::Max(0, $editor.HistoryIndex - 1)
                        $editor.Text = $editor.History[$editor.HistoryIndex]
                        $editor.Cursor = $editor.Text.Length
                    }
                }
                DownArrow {
                    $text = $editor.Text
                    $cursor = [Math]::Min($editor.Cursor, $text.Length)
                    $lineEnd = $text.IndexOf("`n", $cursor)
                    if ($lineEnd -ge 0) {
                        $lineStart = $cursor -gt 0 ? $text.LastIndexOf("`n", $cursor - 1) + 1 : 0
                        $nextStart = $lineEnd + 1
                        $nextEnd = $text.IndexOf("`n", $nextStart)
                        if ($nextEnd -lt 0) {
                            $nextEnd = $text.Length
                        }
                        elseif ($nextEnd -gt $nextStart -and $text[$nextEnd - 1] -eq "`r") {
                            $nextEnd--
                        }
                        $colWidth = Get-TuiTextWidth ($text.Substring($lineStart, $cursor - $lineStart))
                        $editor.Cursor = $nextStart + (Get-TuiLineColumnOffset -Line ($text.Substring($nextStart, $nextEnd - $nextStart)) -TargetWidth $colWidth)
                    }
                    elseif ($editor.HistoryIndex -lt $editor.History.Count) {
                        $editor.HistoryIndex = [Math]::Min($editor.History.Count, $editor.HistoryIndex + 1)
                        if ($editor.HistoryIndex -lt $editor.History.Count) {
                            $editor.Text = $editor.History[$editor.HistoryIndex]
                        }
                        else {
                            $editor.Text = $null -ne $editor.SavedDraft ? $editor.SavedDraft : ''
                            $editor.SavedDraft = $null
                        }
                        $editor.Cursor = $editor.Text.Length
                    }
                }
            }
        }
    }
    $View.Dirty = $true
}
