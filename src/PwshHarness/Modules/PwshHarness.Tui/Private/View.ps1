#Requires -Version 7.6
$script:TuiColors = [Collections.Generic.HashSet[string]]::new([string[]]@('Default', 'Black', 'Red', 'Green', 'Yellow', 'Blue', 'Magenta', 'Cyan', 'White', 'BrightBlack', 'BrightRed', 'BrightGreen', 'BrightYellow', 'BrightBlue', 'BrightMagenta', 'BrightCyan', 'BrightWhite'), [StringComparer]::OrdinalIgnoreCase)
$script:TuiStyles = [Collections.Generic.HashSet[string]]::new([string[]]@('', 'Bold', 'Dim', 'Italic', 'Underline', 'Strikethrough', 'BoldItalic'), [StringComparer]::Ordinal)
function Test-TuiSafeLinkUrl {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Url)
    if (-not $Url -or $Url.Length -gt 2048 -or $Url -match '[\x00-\x1F\x7F\s]') {
        return $false
    }
    $Url -match '^(?i)(?:https?|file)://[^\s\x00-\x1F\x7F]+$'
}
function Test-TuiRecordProperty {
    [CmdletBinding()]
    param($Record, [string]$Name)
    if ($Record -is [Collections.IDictionary]) {
        if ($Record.PSObject.Methods['ContainsKey']) {
            return $Record.ContainsKey($Name)
        }
        return $Record.Contains($Name)
    }
    $null -ne $Record -and $null -ne $Record.PSObject.Properties[$Name]
}
function Update-TuiSessionView {
    [CmdletBinding()]
    param($View, [string]$EventName, $Payload)
    $session = $View.SessionView
    if ((Test-TuiRecordProperty $Payload 'SessionId') -and -not [string]::Equals($Payload.SessionId, $session.SessionId, [StringComparison]::Ordinal)) {
        return
    }
    switch ($EventName) {
        StatusItem {
            $View.StatusBar.StatusItems[$Payload.Name] = $Payload.Text
            $View.StatusBar.StatusText = ($View.StatusBar.StatusItems.Values -join ' ')
        }
        Notice {
            if ($Payload.Text) {
                $session.Records.Add([pscustomobject]@{ Role = 'notice'; Text = $Payload.Text })
            }
        }
        TurnStarted {
            $session.Operation = $null
            $session.Busy = $true
            $session.StreamingText = ''
            # A resumed run's prompt, or one the frontend echoed on submit, is already on screen.
            $shown = $session.PromptShown; $session.PromptShown = $false
            if (-not $shown -and -not ((Test-TuiRecordProperty $Payload 'Resumed') -and $Payload.Resumed)) {
                $session.Records.Add([pscustomobject]@{
                        Role = 'user'
                        Text = $(if ($session.NextPromptSummary) {
                                $session.NextPromptSummary
                            }
                            else {
                                $Payload.Prompt
                            })
                    })
            }
            $session.NextPromptSummary = ''
            $images = @(Get-TuiDisplayValue $Payload Images @())
            if ($images.Count -and -not (Get-TuiDisplayValue $Payload Resumed $false)) {
                $labels = @($images | ForEach-Object { Get-HarnessImageLabel $_ }) -join "`n"
                $prompt = @($session.Records | Where-Object Role -EQ 'user' | Select-Object -Last 1)
                if ($prompt.Count) {
                    $prompt[0].Text = $prompt[0].Text + "`n" + $labels
                }
            }
            if ($View.StatusBar.StatusItems.ContainsKey('images')) {
                $View.StatusBar.StatusItems.Remove('images')
                $View.StatusBar.StatusText = ($View.StatusBar.StatusItems.Values -join ' ')
            }
            $View.StatusBar.ExtensionNotice = ''
            $View.StatusBar.Text = 'Streaming'
        }
        ChunkReceived {
            if ($session.Busy) {
                $session.StreamingText += $Payload.Text
            }
        }
        DiagnosticsProduced {
            $session.Diagnostics = @($Payload.Diagnostics)
        }
        OperationPrepared {
            $operation = Get-TuiDisplayValue $Payload Operation
            $id = Get-TuiDisplayValue $operation Id
            $entry = Get-TuiDisplayValue $session.ToolCalls $id
            if ($entry) {
                $record = New-TuiToolViewRecord $entry.Call -Status waiting -Preview (Get-TuiDisplayValue $operation Preview)
                $entry.Record.Role = $record.Role; $entry.Record.Text = $record.Text
                $entry.Record.Label = $record.Label
            }
            elseif (Get-TuiDisplayValue $operation Preview) {
                $record = New-TuiOperationViewRecord $operation
                $entry = @{ Call = $record.Call; Record = $record }
                $session.ToolCalls[$id] = $entry
                $session.Records.Add($record)
            }
            else {
                $session.Records.Add([pscustomobject]@{ Role = 'operation'; Text = $Payload.Text })
            }
            if ($entry -and -not (Get-TuiDisplayValue -Value $entry -Name HasReview -Default $false)) {
                $session.Records.Add([pscustomobject]@{ Role = 'tool-detail'; Text = $Payload.Text })
                $entry.HasReview = $true
            }
            if ($entry) {
                $entry.Preview = Get-TuiDisplayValue $operation Preview
            }
            if (Test-TuiRecordProperty $Payload 'Operation') {
                $session.Operation = $Payload.Operation
            }
        }
        OperationTransitioned {
            $entry = Get-TuiDisplayValue $session.ToolCalls $Payload.OperationId
            if ($entry -and $Payload.CurrentState -eq 'Running') {
                $entry.Record.Role = 'tool-running'; $entry.Record.Text = $entry.Record.Label
            }
            if ($entry -and $Payload.CurrentState -in @('Completed', 'Failed', 'Cancelled', 'Superseded')) {
                $entry.Record.Role = 'tool-' + ($Payload.CurrentState -eq 'Completed' ? 'ok' : 'error')
            }
            if ($session.Operation -and $session.Operation.Id -ceq $Payload.OperationId) {
                $session.Operation = @{} + $session.Operation
                $session.Operation.Status = $Payload.CurrentState
            }
        }
        TurnCompleted {
            $View.Panels.CodeLine = 1
            $View.Panels.SelectedDiagnostic = 0
            $session.Busy = $false
            $session.StreamingText = ''
            $session.LastResult = $Payload
            $session.Diagnostics = @($Payload.Diagnostics)
            $session.Records.Add([pscustomobject]@{
                    Role = 'assistant'
                    Text = $Payload.Text
                })
            $View.StatusBar.Validation = if (@($Payload.Diagnostics | Where-Object Severity -EQ Error).Count) {
                'ERROR'
            }
            else {
                'valid'
            }
            $View.StatusBar.Text = if ($View.StatusBar.ExtensionNotice) {
                $View.StatusBar.ExtensionNotice
            }
            else {
                'Ready'
            }
        }
        HistoryCompacted {
            $View.StatusBar.Text = 'History compacted'
        }
        HistoryTrimmed {
            $session.Trimmed += $Payload.DroppedExchanges
            $View.StatusBar.Text = "History trimmed: $($session.Trimmed)"
        }
        ActionCompleted {
            # The output-pane wait row counts from the latest tool result.
            $session.BusySince = [Environment]::TickCount64
            $session.Records.Add([pscustomobject]@{
                    Role = 'action'
                    Text = (Format-TuiActionOutput $Payload.Result)
                })
        }
    }
    $View.Dirty = $true
}
# Symbols below U+1F000 that terminals draw as two-cell emoji by default (East Asian Width W), such as ✅ ❌ ⭐ ✨;
# ⚠ and ✔ stay one cell unless U+FE0F follows.
$script:TuiWideSymbols = [Collections.Generic.HashSet[int]]::new([int[]]@(
        0x231A, 0x231B, 0x23E9, 0x23EA, 0x23EB, 0x23EC, 0x23F0, 0x23F3, 0x25FD, 0x25FE, 0x2614, 0x2615,
        0x2648, 0x2649, 0x264A, 0x264B, 0x264C, 0x264D, 0x264E, 0x264F, 0x2650, 0x2651, 0x2652, 0x2653,
        0x267F, 0x2693, 0x26A1, 0x26AA, 0x26AB, 0x26BD, 0x26BE, 0x26C4, 0x26C5, 0x26CE, 0x26D4, 0x26EA,
        0x26F2, 0x26F3, 0x26F5, 0x26FA, 0x26FD, 0x2705, 0x270A, 0x270B, 0x2728, 0x274C, 0x274E, 0x2753,
        0x2754, 0x2755, 0x2757, 0x2795, 0x2796, 0x2797, 0x27B0, 0x27BF, 0x2B1B, 0x2B1C, 0x2B50, 0x2B55))
function Get-TuiGlyphWidth {
    [CmdletBinding()]
    param([string]$Glyph)
    if (-not $Glyph) {
        return 0
    }
    # A provider/editor fragment can end between UTF-16 surrogate halves. The next
    # frame will contain the complete grapheme; render the partial unit defensively.
    if ($Glyph.Length -eq 1 -and [char]::IsSurrogate($Glyph[0])) {
        return 1
    }
    $value = [char]::ConvertToUtf32($Glyph, 0)
    if ($value -in @(0x200D, 0xFE0F) -or [Globalization.CharUnicodeInfo]::GetUnicodeCategory($Glyph, 0) -in @('NonSpacingMark', 'EnclosingMark', 'Format')) {
        return 0
    }
    # Emoji presentation selector (U+FE0F, also in keycaps such as 1️⃣) makes a symbol wide; U+FE0E keeps it narrow.
    if ($Glyph.Length -gt 1 -and $Glyph.Contains([char]0xFE0F)) {
        return 2
    }
    if (($value -ge 0x1100 -and $value -le 0x115F) -or ($value -ge 0x2329 -and $value -le 0x232A) -or
        ($Glyph.Length -eq 1 -and $script:TuiWideSymbols.Contains($value)) -or
        ($value -ge 0x2E80 -and $value -le 0xA4CF) -or ($value -ge 0xAC00 -and $value -le 0xD7A3) -or
        ($value -ge 0xF900 -and $value -le 0xFAFF) -or ($value -ge 0xFE10 -and $value -le 0xFE6F) -or
        ($value -ge 0xFF01 -and $value -le 0xFF60) -or ($value -ge 0xFFE0 -and $value -le 0xFFE6) -or
        ($value -ge 0x1F000 -and $value -le 0x1FAFF) -or ($value -ge 0x20000 -and $value -le 0x3FFFD)) {
        return 2
    }
    1
}
function Get-TuiTextWidth {
    [CmdletBinding()]
    param([string]$Text)
    if ($Text -notmatch '[^\x20-\x7E]') {
        return $Text.Length
    }
    $width = 0
    $enumerator = [Globalization.StringInfo]::GetTextElementEnumerator($Text)
    while ($enumerator.MoveNext()) {
        $glyph = $enumerator.GetTextElement()
        # Printable ASCII is one cell; skipping the command call keeps per-grapheme work cheap.
        $width += $glyph.Length -eq 1 -and $glyph[0] -ge ' ' -and $glyph[0] -le '~' ? 1 : (Get-TuiGlyphWidth -Glyph $glyph)
    }
    $width
}
function Split-TuiDisplayLine {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text, [int]$Width)
    if ($Text -notmatch '[^\x20-\x7E]') {
        if (-not $Text) {
            return ''
        }
        for ($offset = 0; $offset -lt $Text.Length; $offset += $Width) {
            $Text.Substring($offset, [Math]::Min($Width, $Text.Length - $offset))
        }
        return
    }
    $part = ''
    $size = 0
    $enumerator = [Globalization.StringInfo]::GetTextElementEnumerator($Text)
    while ($enumerator.MoveNext()) {
        $glyph = $enumerator.GetTextElement()
        $cells = $glyph.Length -eq 1 -and $glyph[0] -ge ' ' -and $glyph[0] -le '~' ? 1 : (Get-TuiGlyphWidth -Glyph $glyph)
        if ($size + $cells -gt $Width -and $part) {
            $part
            $part = ''
            $size = 0
        }
        $part += $glyph
        $size += $cells
    }
    $part
}
function Split-TuiEditorLine {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text, [int]$Width)
    $limit = [Math]::Max(1, $Width)
    foreach ($line in (ConvertTo-HarnessSafeText $Text).Split("`n")) {
        $parts = @(Split-TuiDisplayLine $line $limit)
        foreach ($part in $parts) {
            $part
        }
        if ($parts.Count -and (Get-TuiTextWidth $parts[-1]) -ge $limit) {
            ''
        }
    }
}
function New-TuiFrameRow {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text, [bool]$Code = $false, [string]$Color = 'Default', [string]$Language = '', $Highlighters)
    $safe = ConvertTo-HarnessSafeText $Text
    [pscustomobject]@{
        Text     = $safe
        Segments = if ($Code) {
            @(Get-TuiHighlightedLine -Text $safe -Language $Language -Highlighters $Highlighters)
        }
        else {
            @([pscustomobject]@{
                    Text  = $safe
                    Color = $Color
                })
        }
    }
}
function Get-TuiSingleLine {
    [CmdletBinding()]
    param([string]$Text, [int]$Width, [bool]$Ascii = $false)
    $safe = (ConvertTo-HarnessSafeText $Text) -replace '[\r\n]+', ' '
    if ($Width -le 0) {
        return ''
    }
    if ((Get-TuiTextWidth $safe) -le $Width) {
        return $safe
    }
    $ellipsis = $Ascii ? '...' : '…'
    if ($Width -le $ellipsis.Length) {
        return ('.' * $Width)
    }
    (@(Split-TuiDisplayLine $safe ($Width - $ellipsis.Length))[0]).TrimEnd() + $ellipsis
}
function Get-TuiFittedHint {
    [CmdletBinding()]
    param([string[]]$Hints, [int]$Width)
    $text = ''
    foreach ($hint in $Hints) {
        $candidate = if ($text) {
            $text + ' | ' + $hint
        }
        else {
            $hint
        }
        if ((Get-TuiTextWidth $candidate) -le $Width) {
            $text = $candidate
        }
    }
    $text
}
function Format-TuiActionOutput {
    [CmdletBinding()]
    param($Result, [switch]$Plain)
    if (Test-TuiRecordProperty $Result 'AgentSummary') {
        if ($Result.AgentSummary.StopReason -ceq 'AwaitingApproval' -and (Test-TuiRecordProperty $Result 'OperationReview')) {
            # The TUI draws the pending operation and opens this review on Enter; as a record it repeated the whole
            # review after each approval that reached the next operation.
            return $Plain ? $Result.OperationReview : ''
        }
        return $Result.Text
    }
    if ($Result -is [string]) {
        return $Result
    }
    if ((Test-TuiRecordProperty $Result 'CallId') -and (Test-TuiRecordProperty $Result 'Status')) {
        # A tool call's result (/undo, /approve) is already in the transcript as its tool record; line mode, which
        # does not draw that record, gets its review or outcome.
        if (-not $Plain) {
            return ''
        }
        if (Test-TuiRecordProperty $Result 'Review') {
            return $Result.Review
        }
        return $Result.Status + $((Test-TuiRecordProperty $Result 'Error') -and $Result.Error ? ": $($Result.Error.message)" : '')
    }
    if ($Result -and $Result.PSObject.Properties['ExitCode'] -and $Result.PSObject.Properties['Output'] -and $Result.PSObject.Properties['ErrorOutput']) {
        return "Exit code: $($Result.ExitCode)`n$($Result.Output)$($Result.ErrorOutput)"
    }
    $Result | Out-String
}
