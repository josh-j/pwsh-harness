#Requires -Version 7.6
function Get-HarnessRenderModel {
    <# .SYNOPSIS
    Render a ViewModel and size into a pure frame of styled segment rows.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseLiteralInitializerForHashtable', '', Justification = 'Styled row cache keys require ordinal case-sensitive equality.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)]$State, [int]$Width = 80, [int]$Height = 24, [switch]$PrepareLayout)
    $highlighters = @{ Scripts = $State.Highlighters.Scripts; Compiled = @{}; Faults = @{} + $State.Highlighters.Faults; Wrapped = [hashtable]::new([StringComparer]::Ordinal) }
    # Copy the bounded logical-line cache: workers and earlier frames stay immutable.
    $logicalCache = @{ Entries = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal); Chars = 0; Segments = 0 }
    if ((Test-TuiRenderHighlighter $State.RenderCache $State) -and (Test-TuiRecordProperty $State.RenderCache 'HighlightLines')) {
        $previous = $State.RenderCache.HighlightLines
        $logicalCache.Entries = [Collections.Generic.Dictionary[string, object]]::new($previous.Entries, [StringComparer]::Ordinal)
        $logicalCache.Chars = $previous.Chars; $logicalCache.Segments = $previous.Segments
    }
    $highlighters.Logical = $logicalCache
    $Width = [Math]::Max(0, $Width)
    $Height = [Math]::Max(0, $Height)
    if ($Width -lt 20 -or $Height -lt 8) {
        $status = Get-TuiSingleLine -Text ($State.StatusBar.Mode + ' | Resize terminal') -Width $Width -Ascii $State.StatusBar.Ascii
        $rows = @(for ($i = 0; $i -lt $Height; $i++) {
                New-TuiFrameRow ($i -eq 0 ? $status : '')
            })
        return [pscustomobject]@{
            Width = $Width; Height = $Height; Rows = $rows; CursorRow = 0; CursorColumn = 0
            Status = $status; SmallViewport = $true; HighlightFaults = @()
            Transcript = @(); AllTranscript = @(); TranscriptStart = 0; PaneHeight = 0
            InputRows = @(); InputHeight = 0; MaxScroll = $State.Viewport.MaxScroll
            ScrollOffset = $State.Viewport.ScrollOffset; RenderCache = $State.RenderCache
        }
    }
    $records = @($State.SessionView.Records.ToArray())
    if ($State.SessionView.Busy) {
        $records += [pscustomobject]@{ Role = 'assistant'; Text = $State.SessionView.StreamingText }
    }
    $result = $State.SessionView.LastResult
    $hasInlineCode = $false
    $originalCache = $State.RenderCache
    $cache = $originalCache
    if ($cache.Width -ne $Width -and (Test-TuiRecordProperty $cache 'OtherWidths')) {
        foreach ($layout in $cache.OtherWidths) {
            if ($layout.Width -eq $Width) {
                $cache = $layout; break
            }
        }
    }
    $streamingCache = $cache.Streaming
    # Snapshot text as well as role: headless callers can edit a record in place.
    # Reuse immutable aggregate rows when only editor/status/scroll state changes.
    $layoutKey = Get-TuiRenderLayoutKey $State $Height
    $prepared = $State.PreparedLayout
    $preparedMatches = $State.Renderer -eq 'Default' -and $null -ne $prepared -and (Test-TuiRenderHighlighter $prepared $State)
    if (-not (Test-TuiRenderHighlighter $cache $State)) {
        $cache = (New-HarnessViewState).RenderCache
        $streamingCache = $null
    }
    $layout = $preparedMatches ? $prepared : $cache
    $codeGutter = [bool](Get-TuiDisplayValue -Value $State.StatusBar -Name CodeGutter -Default $true)
    $reuseTranscript = $null -ne $layout.Transcript -and $layout.Width -eq $Width -and $layout.Ascii -eq $State.StatusBar.Ascii -and
    (Get-TuiDisplayValue -Value $layout -Name CodeGutter -Default $true) -eq $codeGutter -and
    $layout.Expanded -eq $State.Panels.ExpandTools -and $layout.PreviewLines -eq $State.StatusBar.ToolPreviewLines -and
    [string]::Equals($layout.LayoutKey, $layoutKey, [StringComparison]::Ordinal) -and $layout.Busy -eq $State.SessionView.Busy -and $layout.Sources.Count -eq $records.Count
    if ($reuseTranscript) {
        for ($i = 0; $i -lt $records.Count; $i++) {
            if (-not [string]::Equals($layout.Sources[$i].Role, $records[$i].Role, [StringComparison]::Ordinal) -or
                -not [string]::Equals($layout.Sources[$i].Text, $records[$i].Text, [StringComparison]::Ordinal) -or
                (Get-TuiDisplayValue -Value $layout.Sources[$i] -Name Diff -Default $false) -ne (Get-TuiRenderRecordDiff $records[$i]) -or
                ($records[$i].Role -eq 'run' -and (Get-TuiDisplayValue -Value $layout.Sources[$i] -Name ExitCode -Default 0) -ne (Get-TuiRenderRecordExitCode $records[$i]))) {
                $reuseTranscript = $false
                break
            }
        }
    }
    if ($reuseTranscript) {
        $allRows = $layout.Transcript
        $nextCache = $preparedMatches ? $prepared.Cache : $cache
    }
    else {
        $all = [Collections.Generic.List[object]]::new()
        $cacheStart = [Math]::Max(0, $records.Count - 2048)
        $cachedRecords = [Collections.Generic.List[object]]::new()
        $cachedRowCount = 0
        $liveRows = [Collections.Generic.List[int]]::new()
        $rowStarts = [Collections.Generic.List[int]]::new()
        $entryRows = [Collections.Generic.List[int]]::new()
        $sources = [Collections.Generic.List[object]]::new()
        # Records before the first changed one keep their rows, so a new record or streamed text lays out only the
        # tail. Their rows depend only on the layout settings compared here (the layout key covers the result's code
        # blocks, which apply to its record only while no run is busy).
        $reused = 0
        $inlineCodeIndex = -1
        if ($cacheStart -eq 0 -and $records.Count -le 2048 -and $cache.Start -eq 0 -and $null -ne $cache.Transcript -and
            (Test-TuiRecordProperty $cache 'RowStarts') -and $cache.Width -eq $Width -and $cache.Ascii -eq $State.StatusBar.Ascii -and
            (Get-TuiDisplayValue -Value $cache -Name CodeGutter -Default $true) -eq $codeGutter -and
            $cache.Expanded -eq $State.Panels.ExpandTools -and $cache.PreviewLines -eq $State.StatusBar.ToolPreviewLines -and
            $cache.ReviewMode -eq $State.ReviewMode -and [string]::Equals($cache.LayoutKey, $layoutKey, [StringComparison]::Ordinal) -and
            ($cache.Busy -eq $State.SessionView.Busy -or -not ($result -and $result.CodeBlocks.Count))) {
            $limit = [Math]::Min($records.Count, $cache.Sources.Count)
            while ($reused -lt $limit -and [string]::Equals($cache.Sources[$reused].Role, $records[$reused].Role, [StringComparison]::Ordinal) -and
                [string]::Equals($cache.Sources[$reused].Text, $records[$reused].Text, [StringComparison]::Ordinal) -and
                (Get-TuiDisplayValue -Value $cache.Sources[$reused] -Name Diff -Default $false) -eq (Get-TuiRenderRecordDiff $records[$reused]) -and
                ($records[$reused].Role -ne 'run' -or $cache.Sources[$reused].ExitCode -eq (Get-TuiRenderRecordExitCode $records[$reused]))) {
                $reused++
            }
            if ($reused) {
                $all.AddRange([ArraySegment[object]]::new($cache.Transcript, 0, $cache.RowStarts[$reused]))
                $cachedRecords.AddRange([ArraySegment[object]]::new($cache.Records, 0, $reused))
                $sources.AddRange([ArraySegment[object]]::new($cache.Sources, 0, $reused))
                $rowStarts.AddRange([ArraySegment[int]]::new($cache.RowStarts, 0, $reused))
                $entryRows.AddRange([ArraySegment[int]]::new($cache.EntryRows, 0, $reused))
                $cachedRowCount = $cache.EntryRows[$reused]
                if ($cache.InlineCodeIndex -ge 0 -and $cache.InlineCodeIndex -lt $reused) {
                    $hasInlineCode = $cache.InlineCode
                    $inlineCodeIndex = $cache.InlineCodeIndex
                }
                foreach ($row in $cache.LiveRows) {
                    if ($row -lt $all.Count) {
                        $liveRows.Add($row)
                    }
                }
            }
        }
        for ($recordIndex = $reused; $recordIndex -lt $records.Count; $recordIndex++) {
            $record = $records[$recordIndex]
            $rowStarts.Add($all.Count)
            $entryRows.Add($cachedRowCount)
            $diffFlag = Get-TuiRenderRecordDiff $record
            $exitCode = $record.Role -eq 'run' ? (Get-TuiRenderRecordExitCode $record) : 0
            if ($records.Count -le 2048) {
                $sources.Add([pscustomobject]@{ Role = $record.Role; Text = $record.Text; ExitCode = $exitCode; Diff = $diffFlag })
            }
            if ($record.Role -eq 'continuation' -or -not $record.Text -or
                ($record.Role -eq 'tool-detail' -and -not $State.Panels.ExpandTools -and -not $State.ReviewMode)) {
                if ($recordIndex -ge $cacheStart) {
                    $cachedRecords.Add($null)
                }
                continue
            }
            $blocks = @()
            if ($record.Role -eq 'assistant' -and -not $State.SessionView.Busy -and $result -and
                (Test-TuiRecordProperty $result 'Text') -and $record.Text -ceq $result.Text) {
                $blocks = @($result.CodeBlocks)
            }
            $blocksText = Get-TuiRenderBlocksKey $blocks
            $cacheIndex = $recordIndex - $cache.Start
            $cached = if ($cacheIndex -ge 0 -and $cacheIndex -lt $cache.Records.Count) {
                $cache.Records[$cacheIndex]
            }
            else {
                $null
            }
            $headingRow = if ($cached -and $cached.Role -ceq $record.Role) {
                $cached.Heading
            }
            else {
                New-TuiFrameRow "[$($record.Role)]" -Color Cyan
            }
            if ($record.Role -notin @('notice', 'assistant', 'user', 'agent-footer', 'agent-calls') -and $record.Role -notlike 'tool-*') {
                $all.Add($headingRow)
            }
            $recordRows = if ($cache.Width -eq $Width -and $cache.Ascii -eq $State.StatusBar.Ascii -and (Get-TuiDisplayValue -Value $cache -Name CodeGutter -Default $true) -eq $codeGutter -and $cache.Expanded -eq $State.Panels.ExpandTools -and $cache.PreviewLines -eq $State.StatusBar.ToolPreviewLines -and
                (Get-TuiDisplayValue -Value $cache -Name ReviewMode -Default $false) -eq $State.ReviewMode -and $cached -and
                [string]::Equals($cached.Role, $record.Role, [StringComparison]::Ordinal) -and
                [string]::Equals($cached.Text, $record.Text, [StringComparison]::Ordinal) -and
                [string]::Equals($cached.BlocksText, $blocksText, [StringComparison]::Ordinal) -and
                (Get-TuiDisplayValue -Value $cached -Name Diff -Default $false) -eq $diffFlag -and
                ($record.Role -ne 'run' -or (Get-TuiDisplayValue -Value $cached -Name ExitCode -Default 0) -eq $exitCode)) {
                $cached.Rows
            }
            elseif ($record.Role -like 'tool-*' -and $record.Role -ne 'tool-detail') {
                @(Get-TuiToolRow -Record $record -Width $Width -Ascii $State.StatusBar.Ascii -Limit $State.StatusBar.ToolPreviewLines -Expanded $State.Panels.ExpandTools)
            }
            elseif ($record.Role -in @('agent-footer', 'user', 'notice', 'system', 'agent-stop')) {
                $format = @{
                    'agent-footer' = @{ Color = 'BrightBlack'; Prefix = '' }
                    user           = @{ Color = 'Default'; Prefix = '> ' }
                    notice         = @{ Color = 'Yellow' }
                    # Command output (/resume, /extensions, /undo list) keeps its lines; a notice stays one line.
                    system         = @{ Color = 'Cyan'; Prefix = '' }
                    'agent-stop'   = @{ Color = 'Red' }
                }[$record.Role]
                $lines = if ($record.Role -ceq 'agent-footer') {
                    # Wrap the run summary between its " | " fields, never inside a number or word.
                    $parts = [Collections.Generic.List[string]]::new()
                    foreach ($text in ($record.Text -split '\r\n|\n|\r')) {
                        $line = ''
                        foreach ($field in ((ConvertTo-HarnessSafeText $text) -split ' \| ')) {
                            # A field wider than the row (the time breakdown) breaks after its commas, then at spaces.
                            $separator = ' | '
                            foreach ($item in ((Get-TuiTextWidth $field) -gt $Width ? ($field -split '(?<=,) ') : $field)) {
                                foreach ($piece in ((Get-TuiTextWidth $item) -gt $Width ? ($item -split ' ') : $item)) {
                                    $next = $line ? "$line$separator$piece" : $piece
                                    if ($line -and (Get-TuiTextWidth $next) -gt $Width) {
                                        $parts.Add($line); $line = $piece
                                    }
                                    else {
                                        $line = $next
                                    }
                                    $separator = ' '
                                }
                            }
                        }
                        $parts.Add($line)
                    }
                    foreach ($part in $parts) {
                        Split-TuiDisplayLine $part $Width
                    }
                }
                elseif ($format.ContainsKey('Prefix')) {
                    foreach ($line in ($record.Text.Trim("`r", "`n") -split '\r\n|\n|\r')) {
                        Split-TuiDisplayLine ($format.Prefix + (ConvertTo-HarnessSafeText $line)) $Width
                    }
                }
                else {
                    Get-TuiSingleLine -Text $record.Text -Width $Width -Ascii $State.StatusBar.Ascii
                }
                @(foreach ($line in $lines) {
                        New-TuiFrameRow $line -Color $format.Color
                    })
            }
            elseif ($record.Role -in @('assistant', 'agent-calls')) {
                if ($State.SessionView.Busy -and $recordIndex -eq $records.Count - 1) {
                    $stream = Get-TuiStreamingMarkdown -Text $record.Text -Width $Width -Ascii $State.StatusBar.Ascii -CodeGutter $codeGutter -Cache $streamingCache -Highlighters $highlighters
                    $streamingCache = $stream.Cache
                    $stream.Rows
                }
                else {
                    @(Get-TuiMarkdownRow -Text $record.Text -Width $Width -Ascii $State.StatusBar.Ascii -CodeGutter $codeGutter -CodeBlocks $blocks -LineCache $null -NextLineCache $null -Highlighters $highlighters)
                }
            }
            elseif (-not $State.ReviewMode -and -not $State.Panels.ExpandTools -and $record.Role -in @('approval', 'patch', 'patch-rollback', 'run', 'action', 'operation')) {
                $lines = @([regex]::Split((ConvertTo-HarnessSafeText $record.Text), '\r\n|\n|\r'))
                $limit = if ($record.Role -eq 'approval') {
                    1
                }
                else {
                    $State.StatusBar.ToolPreviewLines
                }
                $preview = if ($record.Role -eq 'run') {
                    @($lines[0]) + @($lines | Select-Object -Skip 1 | Where-Object { $_ } | Select-Object -Last ([math]::Max(0, $limit - 1)))
                }
                else {
                    @($lines | Select-Object -First $limit)
                }
                $color = $record.Role -eq 'run' -and $exitCode -ne 0 ? 'Red' : 'BrightBlack'
                @(foreach ($line in $preview) {
                        New-TuiFrameRow (Get-TuiSingleLine -Text $line -Width $Width -Ascii $State.StatusBar.Ascii) -Color $color
                    }
                    if ($lines.Count -gt $limit) {
                        New-TuiFrameRow '... Ctrl+O expand | F12 full log' -Color BrightBlack
                    })
            }
            elseif ($record.Role -eq 'review') {
                @(foreach ($line in [regex]::Split($record.Text, '\r\n|\n|\r')) {
                        $safe = ConvertTo-HarnessSafeText $line
                        $color = Get-TuiDiffLineColor -Line $safe -DefaultColor 'Default'
                        foreach ($part in @(Split-TuiDisplayLine $safe $Width)) {
                            New-TuiFrameRow $part -Color $color
                        }
                    })
            }
            else {
                @(foreach ($line in [regex]::Split($record.Text, '\r\n|\n|\r')) {
                        foreach ($part in @(Split-TuiDisplayLine (ConvertTo-HarnessSafeText $line) $Width)) {
                            New-TuiFrameRow $part
                        }
                    })
            }
            $recordRows = @($recordRows)
            if ($blocks.Count) {
                $hasInlineCode = @($recordRows | Where-Object { $_.Text -match '^--- (powershell|pwsh|ps1) #\d+ ---$' }).Count -gt 0
                $inlineCodeIndex = $recordIndex
            }
            if ($record.Role -eq 'tool-running') {
                $liveRows.Add($all.Count)
            }
            $all.AddRange([object[]]$recordRows)
            if ($recordIndex -ge $cacheStart) {
                # Keep bounded frontend-only data; the pure renderer returns the next cache.
                $entry = $null
                if ($cachedRowCount + $recordRows.Count -le 32768) {
                    $entry = [pscustomobject]@{ Role = $record.Role; Text = $record.Text; BlocksText = $blocksText; ExitCode = $exitCode; Diff = $diffFlag; Rows = $recordRows; Heading = $headingRow }
                    $cachedRowCount += $recordRows.Count
                }
                $cachedRecords.Add($entry)
            }
        }
        $rowStarts.Add($all.Count)
        $entryRows.Add($cachedRowCount)
        if (-not $State.SessionView.Busy -and $result -and $result.CodeBlocks.Count -and (-not $hasInlineCode -or $State.Panels.ShowDiff -or $State.Panels.CodeLine -gt 1)) {
            $heading = if ($State.StatusBar.Ascii) {
                '--- Fixed code ---'
            }
            else {
                '─ Fixed code ─'
            }
            $all.Add((New-TuiFrameRow $heading -Color Cyan))
            $lineNumber = 0
            $codeLanguage = (Test-TuiRecordProperty $result.CodeBlocks[0] 'Language') ? $result.CodeBlocks[0].Language : ''
            foreach ($line in (ConvertTo-HarnessSafeText $result.CodeBlocks[0].Code).Split("`n")) {
                $lineNumber++
                if ($lineNumber -lt $State.Panels.CodeLine -or $lineNumber -ge $State.Panels.CodeLine + [Math]::Max(1, $Height - 7)) {
                    continue
                }
                foreach ($part in @(Split-TuiDisplayLine ('{0,4} | {1}' -f $lineNumber, $line) $Width)) {
                    $all.Add((New-TuiFrameRow $part $true -Language $codeLanguage -Highlighters $highlighters))
                }
            }
            if ($State.Panels.ShowDiff) {
                $all.Add((New-TuiFrameRow '--- FixDiff ---' -Color Yellow))
                $diff = if (Test-TuiRecordProperty $result 'FixDiff') {
                    $result.FixDiff
                }
                else {
                    ($result.Edits | ForEach-Object { "@@ line $($_.Line): $($_.Rule) @@`n- $($_.Before)`n+ $($_.After)" }) -join "`n"
                }
                if (-not $diff) {
                    $diff = '(no deterministic edits)'
                }
                foreach ($line in (ConvertTo-HarnessSafeText $diff).Split("`n")) {
                    $color = Get-TuiDiffLineColor -Line $line -DefaultColor 'Default'
                    foreach ($part in @(Split-TuiDisplayLine $line $Width)) {
                        $all.Add((New-TuiFrameRow $part -Color $color))
                    }
                }
            }
        }
        if ($State.Panels.ShowDiagnostics -and $State.SessionView.Diagnostics.Count) {
            $all.Add((New-TuiFrameRow '--- Diagnostics (F8 next, F9 jump) ---' -Color Yellow))
            $index = 0
            $diagnosticStart = [Math]::Max(0, [Math]::Min($State.Panels.SelectedDiagnostic - 1, $State.SessionView.Diagnostics.Count - 4))
            $index = $diagnosticStart
            $displayDiagnostics = @($State.SessionView.Diagnostics | Select-Object -Skip $diagnosticStart -First 4)
            foreach ($diagnostic in $displayDiagnostics) {
                $mark = if ($index -eq $State.Panels.SelectedDiagnostic) {
                    '>'
                }
                else {
                    ' '
                }
                $index++
                $hint = if ($diagnostic.Fix) {
                    $diagnostic.Fix
                }
                else {
                    $diagnostic.Message
                }
                $text = "$mark $($diagnostic.Severity) $($diagnostic.Code) L$($diagnostic.Line): $hint"
                foreach ($part in @(Split-TuiDisplayLine (ConvertTo-HarnessSafeText $text) $Width)) {
                    $all.Add((New-TuiFrameRow $part -Color $(if ($diagnostic.Severity -eq 'Error') {
                                    'Red'
                                }
                                else {
                                    'Yellow'
                                })))
                }
            }
            if ($State.SessionView.Diagnostics.Count -gt $displayDiagnostics.Count) {
                $remaining = $State.SessionView.Diagnostics.Count - $displayDiagnostics.Count
                foreach ($part in @(Split-TuiDisplayLine "$remaining more diagnostics | F8 next | F7 hide" $Width)) {
                    $all.Add((New-TuiFrameRow $part -Color BrightBlack))
                }
            }
        }
        $allRows = $all.ToArray()
        $nextCache = [pscustomobject]@{
            Width = $Width; Height = $Height; Ascii = $State.StatusBar.Ascii; CodeGutter = $codeGutter; Expanded = $State.Panels.ExpandTools
            ReviewMode      = $State.ReviewMode
            PreviewLines = $State.StatusBar.ToolPreviewLines; Start = $cacheStart; Records = $cachedRecords.ToArray()
            HighlighterRevision = $State.Highlighters.Revision; Highlighters = @{} + $State.Highlighters.Scripts
            HighlightFaults = @($highlighters.Faults.Keys)
            HighlightLines  = $logicalCache
            LayoutKey = $layoutKey; Busy = $State.SessionView.Busy; Streaming = if ($State.SessionView.Busy) {
                $streamingCache
            }
            else {
                $null
            }
            LiveRows        = $liveRows.ToArray()
            Sources         = $sources.ToArray()
            RowStarts       = $rowStarts.ToArray()
            InlineCode      = $hasInlineCode
            InlineCodeIndex = $inlineCodeIndex
            EntryRows       = $entryRows.ToArray()
            Transcript      = if ($allRows.Count -le 32768 -and $records.Count -le 2048) {
                , $allRows
            }
            else {
                $null
            }
        }
    }
    if (-not [object]::ReferenceEquals($originalCache, $nextCache)) {
        # Retain one other width without chains: resizing back reuses immutable rows.
        # Each layout retains the existing 2048-record/32768-row bound.
        $properties = @{}
        foreach ($property in $nextCache.PSObject.Properties) {
            if ($property.Name -ne 'OtherWidths') {
                $properties[$property.Name] = $property.Value
            }
        }
        $properties.OtherWidths = @(foreach ($layout in @($originalCache) + @(if (Test-TuiRecordProperty $originalCache 'OtherWidths') {
                        $originalCache.OtherWidths
                    })) {
                if ($layout -and $layout.Width -ne $Width -and $null -ne $layout.Transcript -and (Test-TuiRenderHighlighter $layout $State)) {
                    $copy = @{}
                    foreach ($property in $layout.PSObject.Properties) {
                        if ($property.Name -ne 'OtherWidths') {
                            $copy[$property.Name] = $property.Value
                        }
                    }
                    [pscustomobject]$copy
                    break
                }
            })
        $nextCache = [pscustomobject]$properties
    }
    # This artifact exists only for one worker-to-UI render transaction. It never
    # enters the bounded persistent cache or alternate-width archives.
    $preparedLayout = if ($PrepareLayout) {
        [pscustomobject]@{
            Width = $Width; Ascii = $State.StatusBar.Ascii; CodeGutter = $codeGutter; Expanded = $State.Panels.ExpandTools
            PreviewLines = $State.StatusBar.ToolPreviewLines; LayoutKey = $layoutKey; Busy = $State.SessionView.Busy
            HighlighterRevision = $State.Highlighters.Revision; Highlighters = @{} + $State.Highlighters.Scripts
            HighlightFaults = @($highlighters.Faults.Keys); Cache = $nextCache; Transcript = $allRows
            Sources = @(foreach ($record in $records) {
                    [pscustomobject]@{ Role = $record.Role; Text = $record.Text; ExitCode = ($record.Role -eq 'run' ? (Get-TuiRenderRecordExitCode $record) : 0); Diff = (Get-TuiRenderRecordDiff $record) }
                })
        }
    }
    $liveTools = (Test-TuiRecordProperty $nextCache 'LiveRows') -and $nextCache.LiveRows.Count
    # A provider reports what a silent stream produces (tool arguments or reasoning) as an "activity" status item.
    $items = $State.StatusBar.StatusItems ? $State.StatusBar.StatusItems : @{}
    $activity = [string](@($items.GetEnumerator() | Where-Object { $_.Key.EndsWith('.activity', [StringComparison]::Ordinal) -and $_.Value } | ForEach-Object Value) | Select-Object -First 1)
    if ($State.SessionView.Busy -and -not $liveTools -and (-not $State.SessionView.StreamingText -or $activity -clike 'writing *')) {
        # Until output or a tool row appears, say what the run waits on so silence never looks stuck.
        # One row is appended after the cached transcript, like the live tool spinner below.
        $wait = [string]$items['<engine>.rate-limit']
        $phase = $wait ? $wait : ($activity ? $activity : ($State.StatusBar.Text -ceq 'Preparing request' ? 'preparing' : 'thinking'))
        $seconds = $State.SessionView.BusySince -and -not $wait ? [int](([Environment]::TickCount64 - $State.SessionView.BusySince) / 1000) : 0
        $allRows = $allRows + @(New-TuiFrameRow ((Get-TuiToolMark -Status running -Ascii $State.StatusBar.Ascii -Index $State.Spinner.Index) + " $phase" + ($seconds ? " ${seconds}s" : '')) -Color BrightBlack)
    }
    if ($liveTools) {
        $allRows = $allRows.Clone()
        $mark = Get-TuiToolMark -Status running -Ascii $State.StatusBar.Ascii -Index $State.Spinner.Index
        foreach ($index in $nextCache.LiveRows) {
            $allRows[$index] = New-TuiFrameRow ($mark + ' ' + $allRows[$index].LiveToolText) -Color Cyan
        }
    }
    $bar = $State.StatusBar
    $separator = $bar.Ascii ? ' | ' : ' · '
    $operation = $State.SessionView.Operation
    $runState = if ($State.ReviewMode -or ($operation -and $operation.Status -eq 'Ready')) {
        'approval pending'
    }
    elseif ($State.SessionView.Busy) {
        'running'
    }
    else {
        ($bar.Text -split ';')[0].ToLowerInvariant()
    }
    $fields = @($bar.Model -replace '^.*/', ''; $bar.Repo -replace '\s+files:0\b', '')
    $optional = @(
        if ($bar.Behavior -and $bar.Behavior -ne 'auto') {
            "behavior:$($bar.Behavior)"
        }
        if ($bar.LogText -match 'failed') {
            $bar.LogText -replace '\s*\(F12\)', ''
        }
    )
    $suffix = (@($bar.Steps; $runState; $bar.Plan) | Where-Object { $_ }) -join $separator
    $prefix = $bar.Mode + $separator
    $available = [math]::Max(0, $Width - (Get-TuiTextWidth ($prefix + $separator + $suffix)))
    $middle = Get-TuiSingleLine -Text (($fields | Where-Object { $_ }) -join $separator) -Width $available -Ascii $bar.Ascii
    foreach ($field in $optional) {
        if ((Get-TuiTextWidth ($middle + $separator + $field)) -le $available) {
            $middle += $separator + $field
        }
    }
    # A suffix as wide as the row leaves no middle; its separator alone showed as an empty field.
    $status = Get-TuiSingleLine -Text ($prefix + ($middle ? $middle + $separator : '') + $suffix) -Width $Width -Ascii $bar.Ascii
    if ($Width -lt 40) {
        $step = $bar.Steps -replace '^steps:|^step\s+', ''
        $shortState = $runState -eq 'approval pending' ? 'review' : $runState
        $status = Get-TuiSingleLine -Text ((@($bar.Mode; $step; $shortState) | Where-Object { $_ }) -join ' ') -Width $Width -Ascii $bar.Ascii
    }
    $statusRows = @($status); $actionRows = @()
    $search = Get-TuiDisplayValue -Value $State.Editor -Name Search -Default $null
    $softWrap = [bool](Get-TuiDisplayValue -Value $State.Editor -Name SoftWrap -Default $true)
    $hiddenAbove = 0
    $hiddenBelow = 0
    $visualEditorRows = [Collections.Generic.List[object]]::new()
    $cursorVisualRow = 0
    $cursorColumn = 2
    if ($search) {
        $matched = ($search.MatchIndex -ge 0 -and $search.MatchIndex -lt $State.Editor.History.Count) ? $State.Editor.History[$search.MatchIndex] : ''
        $searchPrefix = ($search.MatchIndex -ge 0 ? '(reverse-i-search)' : '(failed reverse-i-search)') + "'" + (ConvertTo-HarnessSafeText $search.Query) + "': "
        $matchPreview = (ConvertTo-HarnessSafeText $matched) -replace '[\r\n]+', ' '
        $searchLine = Get-TuiSingleLine -Text ($searchPrefix + $matchPreview) -Width $Width -Ascii $bar.Ascii
        $visualEditorRows.Add([pscustomobject]@{ Text = $searchLine; Prefix = ''; Color = 'Yellow' })
        $cursorVisualRow = 0
        $cursorColumn = [Math]::Min($Width - 1, (Get-TuiTextWidth (Get-TuiSingleLine -Text $searchPrefix -Width $Width -Ascii $bar.Ascii)))
        $inputHeight = 1
        $inputStart = 0
    }
    else {
        $inputRows = @($State.Editor.Text -split '\r\n|\n|\r')
        $prefixText = $State.Editor.Text.Substring(0, [Math]::Min($State.Editor.Cursor, $State.Editor.Text.Length))
        $cursorLines = @($prefixText -split '\r\n|\n|\r')
        $cursorLine = $cursorLines.Count - 1
        if ($softWrap) {
            $contentWidth = [Math]::Max(1, $Width - 2)
            for ($lineIndex = 0; $lineIndex -lt $inputRows.Count; $lineIndex++) {
                $lineText = ConvertTo-HarnessSafeText $inputRows[$lineIndex]
                $chunks = @(Split-TuiEditorLine $lineText $contentWidth)
                if ($lineIndex -eq $cursorLine) {
                    $cursorSafe = ConvertTo-HarnessSafeText $cursorLines[-1]
                    $rem = $cursorSafe.Length
                    $placed = $false
                    for ($c = 0; $c -lt $chunks.Count; $c++) {
                        $chunk = $chunks[$c]
                        $vIdx = $visualEditorRows.Count
                        $visualEditorRows.Add([pscustomobject]@{ Text = $chunk; Prefix = ($c -eq 0 ? '> ' : '  '); Color = 'Default' })
                        if (-not $placed) {
                            if ($rem -lt $chunk.Length -or ($rem -eq $chunk.Length -and $c -eq $chunks.Count - 1)) {
                                $cursorVisualRow = $vIdx
                                $cursorColumn = 2 + (Get-TuiTextWidth $chunk.Substring(0, [Math]::Min($rem, $chunk.Length)))
                                $placed = $true
                            }
                            else {
                                $rem -= $chunk.Length
                            }
                        }
                    }
                }
                else {
                    for ($c = 0; $c -lt $chunks.Count; $c++) {
                        $visualEditorRows.Add([pscustomobject]@{ Text = $chunks[$c]; Prefix = ($c -eq 0 ? '> ' : '  '); Color = 'Default' })
                    }
                }
            }
            $inputHeight = [math]::Min([math]::Min(6, $Height - 4), [math]::Max(1, $visualEditorRows.Count))
            $inputStart = [Math]::Max(0, [Math]::Min($visualEditorRows.Count - $inputHeight, $cursorVisualRow - $inputHeight + 1))
            $hiddenAbove = $inputStart
            $hiddenBelow = [Math]::Max(0, $visualEditorRows.Count - ($inputStart + $inputHeight))
        }
        else {
            $inputHeight = [math]::Min([math]::Min(6, $Height - 4), [math]::Max(1, $inputRows.Count))
            $cursorVisualRow = $cursorLine
            $inputStart = [Math]::Max(0, [Math]::Min($inputRows.Count - $inputHeight, $cursorLine - $inputHeight + 1))
            $hiddenAbove = $inputStart
            $hiddenBelow = [Math]::Max(0, $inputRows.Count - ($inputStart + $inputHeight))
            for ($lineIndex = $inputStart; $lineIndex -lt [math]::Min($inputRows.Count, $inputStart + $inputHeight); $lineIndex++) {
                $offset = 0; $indicator = ''
                $lineText = ConvertTo-HarnessSafeText $inputRows[$lineIndex]
                if ($lineIndex -eq $cursorLine) {
                    $cursorText = ConvertTo-HarnessSafeText $cursorLines[-1]
                    $marker = $bar.Ascii ? '...' : '…'
                    $chunks = @(Split-TuiEditorLine $cursorText ($Width - 3 - $marker.Length))
                    foreach ($chunk in ($chunks | Select-Object -SkipLast 1)) {
                        $offset += $chunk.Length
                    }
                    if ($offset) {
                        $indicator = $marker
                    }
                    $cursorColumn = 2 + (Get-TuiTextWidth ($indicator + $cursorText.Substring($offset)))
                }
                $line = Get-TuiSingleLine -Text ($indicator + $lineText.Substring($offset)) -Width ($Width - 2) -Ascii $bar.Ascii
                $visualEditorRows.Add([pscustomobject]@{ Text = $line; Prefix = '> '; Color = 'Default' })
            }
        }
    }
    $commandRows = $search ? @() : @(Get-TuiCommandRow -View $State -Width $Width -Limit ([math]::Min(5, [math]::Max(1, $Height - $inputHeight - 4))))
    $paneHeight = $Height - $commandRows.Count - $inputHeight - 2
    $maxScroll = [Math]::Max(0, $allRows.Count - $paneHeight)
    $scroll = [Math]::Min($maxScroll, [Math]::Max(0, $State.Viewport.ScrollOffset))
    $end = [Math]::Max(0, $allRows.Count - $scroll)
    $start = [Math]::Max(0, $end - $paneHeight)
    $visible = if ($end -gt $start) {
        @($allRows[$start..($end - 1)])
    }
    else {
        @()
    }
    $rows = [Collections.Generic.List[object]]::new()
    foreach ($row in $visible) {
        $rows.Add($row)
    }
    while ($rows.Count -lt $paneHeight) {
        $rows.Add((New-TuiFrameRow ''))
    }
    $display = [Collections.Generic.List[string]]::new()
    if ($search) {
        $display.Add($visualEditorRows[0].Text)
        $rows.Add((New-TuiFrameRow $visualEditorRows[0].Text -Color Yellow))
    }
    elseif ($softWrap) {
        for ($vIdx = $inputStart; $vIdx -lt [Math]::Min($visualEditorRows.Count, $inputStart + $inputHeight); $vIdx++) {
            $vRow = $visualEditorRows[$vIdx]
            $display.Add($vRow.Text)
            $rows.Add((New-TuiFrameRow ($State.ReviewMode ? '' : ($vRow.Prefix + $vRow.Text))))
        }
    }
    else {
        foreach ($vRow in $visualEditorRows) {
            $display.Add($vRow.Text)
            $rows.Add((New-TuiFrameRow ($State.ReviewMode ? '' : ($vRow.Prefix + $vRow.Text))))
        }
    }
    foreach ($row in $commandRows) {
        $rows.Add($row)
    }
    $hints = if ($State.ReviewMode) {
        @('Enter approve', 'Esc back', 'PgUp/PgDn scroll')
    }
    elseif ($search) {
        @('Enter accept', 'Ctrl+R older', 'Esc cancel')
    }
    elseif ($commandRows.Count) {
        @('Tab complete', 'Up/Down select', 'Esc close')
    }
    elseif ($State.SessionView.Busy) {
        @('Esc/Ctrl+C cancel', 'Ctrl+O output', 'PgUp/PgDn scroll')
    }
    elseif ($State.Editor.Paste) {
        @('Enter newline', 'F2 finish paste')
    }
    elseif ($operation -and $operation.Status -eq 'Ready') {
        if (-not $State.Editor.Text.Trim() -and $bar.ReviewOnEmptyEnter) {
            @('Enter review', 'F10 discard', 'F12 logs')
        }
        elseif ($Width -lt 40) {
            @('Enter send/F5 review')
        }
        else {
            @('Enter send', 'F5 review', 'F10 discard', 'F12 logs')
        }
    }
    elseif ($bar.Text -eq 'Stopped' -and -not $State.Editor.Text) {
        @($State.SessionView.RetryPrompt ? ($State.SessionView.ResumeRun ? 'Enter resume' : 'Enter retry') : 'Enter dismiss')
    }
    elseif ($scroll) {
        @('PgUp/PgDn scroll', 'Ctrl+Home top', 'Ctrl+End latest', 'Enter send')
    }
    else {
        @('Enter send', 'Ctrl+J newline', 'F2 paste', 'F12 logs')
    }
    if (-not $State.ReviewMode -and -not $search -and ($hiddenAbove -gt 0 -or $hiddenBelow -gt 0)) {
        $upMark = $bar.Ascii ? '^' : '↑'
        $downMark = $bar.Ascii ? 'v' : '↓'
        $overflow = @(
            if ($hiddenAbove -gt 0) {
                "$upMark$hiddenAbove"
            }
            if ($hiddenBelow -gt 0) {
                "$downMark$hiddenBelow"
            }
        ) -join ' '
        $hints = @("$overflow lines") + @($hints)
    }
    $commandHint = $commandRows.Count -or $search ? '' : (Get-TuiCommandHint $State)
    $help = Get-TuiSingleLine -Text ($commandHint ? $commandHint : (Get-TuiFittedHint $hints $Width)) -Width $Width -Ascii $bar.Ascii
    $rows.Add((New-TuiFrameRow $help -Color BrightBlack))
    $rows.Add((New-TuiFrameRow $status -Color Cyan))
    [pscustomobject]@{
        HighlightFaults    = @($highlighters.Faults.Keys)
        Rows               = $rows.ToArray()
        Width              = $Width
        Height             = $Height
        CursorRow          = $paneHeight + [Math]::Max(0, $cursorVisualRow - $inputStart)
        CursorColumn       = [Math]::Min($Width - 1, $cursorColumn)
        Transcript         = $visible
        AllTranscript      = $allRows
        TranscriptStart    = $start
        PaneHeight         = $paneHeight
        InputRows          = $display.ToArray()
        InputHeight        = $inputHeight
        InputOverflowAbove = $hiddenAbove
        InputOverflowBelow = $hiddenBelow
        MaxScroll          = $maxScroll
        ScrollOffset       = $scroll
        RenderCache        = $nextCache
        PreparedLayout     = $preparedLayout
        StatusRows         = $statusRows
        ActionRows         = $actionRows
        Status             = $status
        Help               = $help
    }
}
