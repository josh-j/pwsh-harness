#Requires -Version 7.6

function New-TuiMarkdownSegment {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text, [string]$Color = 'Default', [string]$Style = '', [string]$Background = '', [string]$Url = '')
    if (-not $Style -and -not $Background -and -not $Url) {
        return [pscustomobject]@{ Text = $Text; Color = $Color }
    }
    $props = [ordered]@{ Text = $Text; Color = $Color }
    if ($Style) {
        $props['Style'] = $Style
    }
    if ($Background) {
        $props['Background'] = $Background
    }
    if ($Url) {
        $props['Url'] = $Url
    }
    [pscustomobject]$props
}

function Merge-TuiMarkdownStyle {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Current, [string]$Add)
    if (-not $Current -or $Current -ceq $Add) {
        return $Add
    }
    if (($Current -ceq 'Bold' -and $Add -ceq 'Italic') -or ($Current -ceq 'Italic' -and $Add -ceq 'Bold')) {
        return 'BoldItalic'
    }
    $Add
}

function Get-TuiMarkdownInlineSegment {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text, [string]$Color = 'Default', [int]$Depth = 0, [string]$Style = '', [string]$Url = '')
    # Only styles from our palette reach the terminal. Partial markup stays literal.
    $urlPart = '(?:[^\s()]|\((?:[^\s()]|\([^\s()]*\))*\))+'
    $pattern = '(?<escape>\\[\\`*_\[\]()!#>~])|(?<code>(?<!`)`+(?!`))(?<literal>[^\r\n]+?)\k<code>(?!`)|(?<image>!)\[(?<alt>[^\]\r\n]*)\]\((?<imgurl>' + $urlPart + ')\)|(?<link>\[(?<label>[^\]\r\n]+)\]\((?<url>' + $urlPart + ')\))|(?<autolink>(?<![\w/])https?://[^\s<>()\[\]"''`]+(?:\([^\s<>()\[\]"''`]*\)[^\s<>()\[\]"''`]*)*)|(?<strike>~~)(?<struck>[^\r\n]+?)\k<strike>|(?<bolditalic>\*\*\*|___)(?<both>[^\r\n]+?)\k<bolditalic>|(?<strong>\*\*|__)(?<bold>[^\r\n]+?)\k<strong>|(?<!\w)(?<emphasis>\*|_)(?<italic>[^\r\n]+?)\k<emphasis>(?!\w)'
    $offset = 0
    $inlineMatches = @()
    try {
        if ($Depth -lt 4) {
            $inlineMatches = [regex]::Matches($Text, $pattern, [Text.RegularExpressions.RegexOptions]::None, [TimeSpan]::FromMilliseconds(100))
            # Force lazy matches inside the bounded operation.
            $null = $inlineMatches.Count
        }
    }
    catch [Text.RegularExpressions.RegexMatchTimeoutException] {
        New-TuiMarkdownSegment -Text $Text -Color $Color -Style $Style -Url $Url
        return
    }
    foreach ($match in $inlineMatches) {
        if ($match.Index -gt $offset) {
            New-TuiMarkdownSegment -Text ($Text.Substring($offset, $match.Index - $offset)) -Color $Color -Style $Style -Url $Url
        }
        if ($match.Groups['escape'].Success) {
            New-TuiMarkdownSegment -Text ($match.Value.Substring(1)) -Color $Color -Style $Style -Url $Url
        }
        elseif ($match.Groups['code'].Success) {
            New-TuiMarkdownSegment -Text $match.Groups['literal'].Value -Color 'Green' -Style $Style -Url $Url
        }
        elseif ($match.Groups['image'].Success) {
            $alt = $match.Groups['alt'].Value
            $imgUrl = $match.Groups['imgurl'].Value
            if ($alt) {
                New-TuiMarkdownSegment -Text '[image: ' -Color 'BrightBlack' -Style $Style
                Get-TuiMarkdownInlineSegment -Text $alt -Color 'Cyan' -Depth ($Depth + 1) -Style $Style
                New-TuiMarkdownSegment -Text ']' -Color 'BrightBlack' -Style $Style
            }
            else {
                New-TuiMarkdownSegment -Text '[image]' -Color 'BrightBlack' -Style $Style
            }
            if ($imgUrl -cne $alt) {
                New-TuiMarkdownSegment -Text (' (' + $imgUrl + ')') -Color 'BrightBlack' -Style $Style
            }
        }
        elseif ($match.Groups['link'].Success) {
            $label = $match.Groups['label'].Value
            $linkUrl = $match.Groups['url'].Value
            $safeUrl = (Test-TuiSafeLinkUrl -Url $linkUrl) ? $linkUrl : ''
            Get-TuiMarkdownInlineSegment -Text $label -Color 'Cyan' -Depth ($Depth + 1) -Style $Style -Url $safeUrl
            # The agent links files by absolute file: URL. One labelled with its path or name (line suffixes and
            # anchors aside) shows the label alone; another names its file and line, not the whole path.
            $named = ($label.Replace('`', '') -replace '\\', '/' -replace ':\d+(?:-\d+)?(?::\d+)?$').TrimStart('/')
            $target = [uri]::UnescapeDataString(($linkUrl -replace '#.*$')) -replace '\\', '/'
            if ($linkUrl -match '\Afile:' -and $target -match '[^/]/*\z') {
                if (-not $named -or $target -notmatch ('/' + [regex]::Escape($named) + '\z')) {
                    $line = [regex]::Match($linkUrl, '#L(\d+)')
                    New-TuiMarkdownSegment -Text (' (' + $target.TrimEnd('/').Split('/')[-1] + ($line.Success ? ':' + $line.Groups[1].Value : '') + ')') -Color 'BrightBlack' -Style $Style
                }
            }
            elseif ($linkUrl -cne $label) {
                New-TuiMarkdownSegment -Text (' (' + $linkUrl + ')') -Color 'BrightBlack' -Style $Style
            }
        }
        elseif ($match.Groups['autolink'].Success) {
            $rawUrl = $match.Groups['autolink'].Value
            $trailing = ''
            if ($rawUrl -match '^(?<core>.+?)(?<punct>[.,;:!?]+)$') {
                $rawUrl = $Matches.core
                $trailing = $Matches.punct
            }
            $safeAuto = (Test-TuiSafeLinkUrl -Url $rawUrl) ? $rawUrl : ''
            New-TuiMarkdownSegment -Text $rawUrl -Color 'Cyan' -Style 'Underline' -Url $safeAuto
            if ($trailing) {
                New-TuiMarkdownSegment -Text $trailing -Color $Color -Style $Style -Url $Url
            }
        }
        elseif ($match.Groups['strike'].Success) {
            Get-TuiMarkdownInlineSegment -Text $match.Groups['struck'].Value -Color $Color -Depth ($Depth + 1) -Style 'Strikethrough' -Url $Url
        }
        elseif ($match.Groups['bolditalic'].Success) {
            Get-TuiMarkdownInlineSegment -Text $match.Groups['both'].Value -Color $Color -Depth ($Depth + 1) -Style 'BoldItalic' -Url $Url
        }
        elseif ($match.Groups['strong'].Success) {
            Get-TuiMarkdownInlineSegment -Text $match.Groups['bold'].Value -Color $Color -Depth ($Depth + 1) -Style (Merge-TuiMarkdownStyle -Current $Style -Add 'Bold') -Url $Url
        }
        else {
            $italicColor = $Color -ceq 'Default' ? 'Magenta' : $Color
            Get-TuiMarkdownInlineSegment -Text $match.Groups['italic'].Value -Color $italicColor -Depth ($Depth + 1) -Style (Merge-TuiMarkdownStyle -Current $Style -Add 'Italic') -Url $Url
        }
        $offset = $match.Index + $match.Length
    }
    if ($offset -lt $Text.Length -or -not $Text) {
        New-TuiMarkdownSegment -Text ($Text.Substring($offset)) -Color $Color -Style $Style -Url $Url
    }
}

function Split-TuiStyledRow {
    [CmdletBinding()]
    param([object[]]$Segments, [int]$Width, [string]$Prefix = '', [switch]$WordWrap)
    $prefixWidth = Get-TuiTextWidth $Prefix
    if ($prefixWidth -ge $Width -and $Prefix) {
        $Prefix = Get-TuiSingleLine -Text $Prefix -Width ([Math]::Max(0, $Width - 1)) -Ascii $true
        $prefixWidth = Get-TuiTextWidth $Prefix
    }
    $available = [Math]::Max(1, $Width - $prefixWidth)
    $parts = [Collections.Generic.List[object]]::new()
    $size = 0
    # Word wrapping breaks prose at spaces: a word that does not fit the rest of a row starts the next one,
    # spaces at a break are dropped, and a word wider than a row, or after only indentation, splits between glyphs.
    # Continuation rows hang under the text of an indented line or list item.
    $plain = $WordWrap ? (@($Segments.ForEach({ [string]$_.Text })) -join '') : ''
    $hang = $WordWrap ? (Get-TuiTextWidth ([regex]::Match($plain, '\A *(?:(?:[-*+•☑☐]|\d{1,3}[.)]|\[[ xX]\]) +)?').Value)) : 0
    if ($hang * 2 -gt $available) {
        $hang = 0
    }
    $base = 0
    $wrapped = $false
    $inked = $false
    foreach ($segment in $Segments) {
        $text = [string]$segment.Text
        $segStyle = $segment.PSObject.Properties['Style'] ? [string]$segment.Style : ''
        $segBg = $segment.PSObject.Properties['Background'] ? [string]$segment.Background : ''
        $segUrl = $segment.PSObject.Properties['Url'] ? [string]$segment.Url : ''
        $offset = 0
        while ($offset -lt $text.Length) {
            $position = $base + $offset
            $next = $text.Length
            if ($WordWrap) {
                if ($wrapped -and -not $inked -and $text[$offset] -eq ' ') {
                    $offset++
                    continue
                }
                if ($wrapped -and -not $size -and $hang) {
                    $parts.Add([pscustomobject]@{ Text = ' ' * $hang; Color = 'Default' })
                    $size = $hang
                }
                if ($text[$offset] -ne ' ' -and ($position -eq 0 -or $plain[$position - 1] -eq ' ')) {
                    $end = $plain.IndexOf(' ', $position)
                    $word = $end -lt 0 ? $plain.Substring($position) : $plain.Substring($position, $end - $position)
                    $cells = $word -notmatch '[^\x20-\x7E]' ? $word.Length : (Get-TuiTextWidth $word)
                    if ($inked -and $size + $cells -gt $available -and $cells -le $available) {
                        $size = $available
                    }
                }
                # Stop each piece at the next word so its fit is checked.
                $space = $text.IndexOf(' ', $offset)
                if ($space -ge 0) {
                    $after = $space
                    while ($after -lt $text.Length -and $text[$after] -eq ' ') {
                        $after++
                    }
                    $next = $after
                }
            }
            if ($size -ge $available) {
                while ($parts.Count -and $parts[-1].Text.EndsWith(' ') -and $WordWrap) {
                    $parts[-1].Text = $parts[-1].Text.TrimEnd(' ')
                    if (-not $parts[-1].Text) {
                        $parts.RemoveAt($parts.Count - 1)
                    }
                }
                New-TuiStyledRow $parts.ToArray() $Prefix
                $parts.Clear()
                $size = 0
                $wrapped = $true
                $inked = $false
                continue
            }
            if ($text -notmatch '[^\x20-\x7E]') {
                $count = [Math]::Min($available - $size, $next - $offset)
                $part = $text.Substring($offset, $count)
                $size += $count
            }
            else {
                $part = [Globalization.StringInfo]::GetNextTextElement($text, $offset)
                $cells = $part.Length -eq 1 -and $part[0] -ge ' ' -and $part[0] -le '~' ? 1 : (Get-TuiGlyphWidth -Glyph $part)
                if ($size + $cells -gt $available -and $size) {
                    $size = $available
                    continue
                }
                $size += $cells
            }
            $parts.Add((New-TuiMarkdownSegment -Text $part -Color $segment.Color -Style $segStyle -Background $segBg -Url $segUrl))
            $inked = $inked -or $part.Trim()
            $offset += $part.Length
        }
        $base += $text.Length
    }
    if ($parts.Count -or -not ($size -or $wrapped)) {
        New-TuiStyledRow $parts.ToArray() $Prefix
    }
}

function New-TuiStyledRow {
    [CmdletBinding()]
    param([object[]]$Segments, [string]$Prefix = '')
    $styled = @()
    if ($Prefix) {
        $styled += [pscustomobject]@{ Text = $Prefix; Color = 'BrightBlack' }
    }
    $styled += $Segments
    if (-not $styled.Count) {
        $styled = @([pscustomobject]@{ Text = ''; Color = 'Default' })
    }
    $merged = [Collections.Generic.List[object]]::new()
    foreach ($segment in $styled) {
        $segStyle = $segment.PSObject.Properties['Style'] ? [string]$segment.Style : ''
        $segBg = $segment.PSObject.Properties['Background'] ? [string]$segment.Background : ''
        $segUrl = $segment.PSObject.Properties['Url'] ? [string]$segment.Url : ''
        $lastStyle = $merged.Count -and $merged[-1].PSObject.Properties['Style'] ? [string]$merged[-1].Style : ''
        $lastBg = $merged.Count -and $merged[-1].PSObject.Properties['Background'] ? [string]$merged[-1].Background : ''
        $lastUrl = $merged.Count -and $merged[-1].PSObject.Properties['Url'] ? [string]$merged[-1].Url : ''
        if ($merged.Count -and $merged[-1].Color -ceq $segment.Color -and $lastStyle -ceq $segStyle -and $lastBg -ceq $segBg -and [string]::Equals($lastUrl, $segUrl, [StringComparison]::Ordinal)) {
            $merged[-1].Text += $segment.Text
        }
        else {
            $merged.Add((New-TuiMarkdownSegment -Text $segment.Text -Color $segment.Color -Style $segStyle -Background $segBg -Url $segUrl))
        }
    }
    [pscustomobject]@{ Text = ($styled.Text -join ''); Segments = $merged.ToArray() }
}

function Get-TuiMarkdownLineRow {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text, [int]$Width, [string]$Prefix, [string]$Color,
        [bool]$Code, [string]$Language, [bool]$Literal, [hashtable]$LineCache, [hashtable]$NextLineCache, $Highlighters, [object[]]$Segments = $null)
    $key = "$Width|$Prefix|$Color|$Code|$Language|$Literal|$Text"
    if ($null -ne $Segments) {
        # Exact styles matter even when two highlighters return the same plain text.
        $key = "$Width|$Prefix|$Literal|$Color|$($Text.Length):$Text|" + (ConvertTo-Json -InputObject $Segments -Depth 3 -Compress)
    }
    $rows = if ($LineCache -and $LineCache.ContainsKey($key)) {
        $LineCache[$key]
    }
    elseif ($null -ne $NextLineCache -and $NextLineCache.ContainsKey($key)) {
        $NextLineCache[$key]
    }
    else {
        if ($Literal) {
            @(foreach ($part in @(Split-TuiDisplayLine $Text $Width)) {
                    New-TuiFrameRow $part -Color $Color
                })
        }
        else {
            $segments = if ($null -ne $Segments) {
                $Segments
            }
            elseif ($Code) {
                @(Get-TuiHighlightedLine -Text $Text -Language $Language -Highlighters $Highlighters)
            }
            else {
                @(Get-TuiMarkdownInlineSegment $Text $Color)
            }
            @(Split-TuiStyledRow -Segments $segments -Width $Width -Prefix $Prefix -WordWrap:(-not $Code))
        }
    }
    if ($null -ne $NextLineCache -and $NextLineCache.Count -lt 8192 -and $Text.Length -le 16384 -and -not $NextLineCache.ContainsKey($key)) {
        $rowCount = if ($NextLineCache.ContainsKey('_RowCount')) {
            $NextLineCache['_RowCount']
        }
        else {
            0
        }
        $keyChars = if ($NextLineCache.ContainsKey('_KeyChars')) {
            $NextLineCache['_KeyChars']
        }
        else {
            0
        }
        if ($rowCount + @($rows).Count -le 32768 -and $keyChars + $key.Length -le 2000000) {
            $NextLineCache[$key] = @($rows)
            $NextLineCache['_RowCount'] = $rowCount + @($rows).Count
            $NextLineCache['_KeyChars'] = $keyChars + $key.Length
        }
    }
    $rows
}

function Split-TuiMarkdownTableCell {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Line)
    $trimmed = $Line.Trim()
    if ($trimmed.StartsWith('|', [StringComparison]::Ordinal)) {
        $trimmed = $trimmed.Substring(1)
    }
    if ($trimmed.EndsWith('|', [StringComparison]::Ordinal) -and -not $trimmed.EndsWith('\|', [StringComparison]::Ordinal)) {
        $trimmed = $trimmed.Substring(0, $trimmed.Length - 1)
    }
    $cells = [Collections.Generic.List[string]]::new()
    $current = [Text.StringBuilder]::new()
    $inCode = $false
    for ($i = 0; $i -lt $trimmed.Length; $i++) {
        $ch = $trimmed[$i]
        if ($ch -eq '\' -and -not $inCode -and $i + 1 -lt $trimmed.Length -and $trimmed[$i + 1] -eq '|') {
            $null = $current.Append('|')
            $i++
            continue
        }
        if ($ch -eq '`') {
            $inCode = -not $inCode
            $null = $current.Append($ch)
            continue
        }
        if ($ch -eq '|' -and -not $inCode) {
            $cells.Add($current.ToString().Trim())
            $null = $current.Clear()
            continue
        }
        $null = $current.Append($ch)
    }
    $cells.Add($current.ToString().Trim())
    $cells.ToArray()
}

function Test-TuiMarkdownTableDelimiter {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Line)
    $trimmed = $Line.Trim()
    if ($trimmed -notmatch '^\|?\s*:?-{1,}:?\s*(?:\|\s*:?-{1,}:?\s*)+\|?$' -and
        $trimmed -notmatch '^\|\s*:?-{1,}:?\s*\|$') {
        return @()
    }
    $cells = @(Split-TuiMarkdownTableCell -Line $trimmed)
    $aligns = [Collections.Generic.List[string]]::new()
    foreach ($cell in $cells) {
        if ($cell -notmatch '^:?-{1,}:?$') {
            return @()
        }
        if ($cell.StartsWith(':', [StringComparison]::Ordinal) -and $cell.EndsWith(':', [StringComparison]::Ordinal)) {
            $aligns.Add('Center')
        }
        elseif ($cell.EndsWith(':', [StringComparison]::Ordinal)) {
            $aligns.Add('Right')
        }
        else {
            $aligns.Add('Left')
        }
    }
    $aligns.ToArray()
}

function Format-TuiMarkdownTableRow {
    [CmdletBinding()]
    param($Table, [int]$Width, [bool]$Ascii)
    $cols = [Math]::Max($Table.Alignments.Count, $Table.Headers.Count)
    foreach ($r in $Table.Rows) {
        if (@($r).Count -gt $cols) {
            $cols = @($r).Count
        }
    }
    $cols = [Math]::Min(16, [Math]::Max(1, $cols))
    $sep = (($cols - 1) * 3 + $cols -le $Width) ? ($Ascii ? ' | ' : ' │ ') : ($Ascii ? '|' : '│')
    $cross = $sep.Length -eq 3 ? ($Ascii ? '-+-' : '─┼─') : ($Ascii ? '+' : '┼')
    $hBar = $Ascii ? '-' : '─'
    $allRawRows = [Collections.Generic.List[object]]::new()
    $allRawRows.Add(@($Table.Headers))
    foreach ($r in $Table.Rows) {
        $allRawRows.Add(@($r))
    }
    $parsedRows = [Collections.Generic.List[object]]::new()
    $colWidths = [int[]]::new($cols)
    for ($c = 0; $c -lt $cols; $c++) {
        $colWidths[$c] = 1
    }
    for ($rIdx = 0; $rIdx -lt $allRawRows.Count; $rIdx++) {
        $rawCells = @($allRawRows[$rIdx])
        $isHeader = $rIdx -eq 0
        $rowEntries = [Collections.Generic.List[object]]::new()
        for ($c = 0; $c -lt $cols; $c++) {
            $cellText = $c -lt $rawCells.Count ? (ConvertTo-HarnessSafeText ([string]$rawCells[$c])) : ''
            $segs = @(Get-TuiMarkdownInlineSegment -Text $cellText -Color ($isHeader ? 'Cyan' : 'Default') -Style ($isHeader ? 'Bold' : ''))
            $plain = ($segs | ForEach-Object { [string]$_.Text }) -join ''
            $w = Get-TuiTextWidth $plain
            if ($w -gt $colWidths[$c]) {
                $colWidths[$c] = $w
            }
            $rowEntries.Add([pscustomobject]@{ Plain = $plain; Width = $w; Segments = $segs })
        }
        $parsedRows.Add($rowEntries.ToArray())
    }
    $avail = [Math]::Max($cols, $Width - ($cols - 1) * $sep.Length)
    $total = 0
    for ($c = 0; $c -lt $cols; $c++) {
        $total += $colWidths[$c]
    }
    while ($total -gt $avail) {
        $maxIdx = 0
        for ($c = 1; $c -lt $cols; $c++) {
            if ($colWidths[$c] -gt $colWidths[$maxIdx]) {
                $maxIdx = $c
            }
        }
        if ($colWidths[$maxIdx] -le 1) {
            break
        }
        $colWidths[$maxIdx]--
        $total--
    }
    for ($rIdx = 0; $rIdx -lt $parsedRows.Count; $rIdx++) {
        $isHeader = $rIdx -eq 0
        $entries = $parsedRows[$rIdx]
        $rowSegs = [Collections.Generic.List[object]]::new()
        for ($c = 0; $c -lt $cols; $c++) {
            if ($c -gt 0) {
                $rowSegs.Add((New-TuiMarkdownSegment -Text $sep -Color 'BrightBlack'))
            }
            $targetW = $colWidths[$c]
            $entry = $entries[$c]
            $align = $c -lt $Table.Alignments.Count ? $Table.Alignments[$c] : 'Left'
            if ($entry.Width -le $targetW) {
                $pad = $targetW - $entry.Width
                $leftPad = switch ($align) {
                    'Right' {
                        $pad
                    }
                    'Center' {
                        [int][Math]::Floor($pad / 2)
                    }
                    default {
                        0
                    }
                }
                $rightPad = $pad - $leftPad
                if ($leftPad -gt 0) {
                    $rowSegs.Add((New-TuiMarkdownSegment -Text (' ' * $leftPad) -Color 'Default'))
                }
                foreach ($seg in $entry.Segments) {
                    $rowSegs.Add($seg)
                }
                if ($rightPad -gt 0) {
                    $rowSegs.Add((New-TuiMarkdownSegment -Text (' ' * $rightPad) -Color 'Default'))
                }
            }
            else {
                $fitted = Get-TuiSingleLine -Text $entry.Plain -Width $targetW -Ascii $Ascii
                $fittedW = Get-TuiTextWidth $fitted
                $slack = [Math]::Max(0, $targetW - $fittedW)
                $rowSegs.Add((New-TuiMarkdownSegment -Text ($fitted + (' ' * $slack)) -Color ($isHeader ? 'Cyan' : 'Default') -Style ($isHeader ? 'Bold' : '')))
            }
        }
        New-TuiStyledRow -Segments $rowSegs.ToArray()
        if ($isHeader) {
            $dividerParts = @(for ($c = 0; $c -lt $cols; $c++) {
                    $hBar * $colWidths[$c]
                })
            New-TuiFrameRow ($dividerParts -join $cross) -Color BrightBlack
        }
    }
}

function Get-TuiMarkdownLogicalLine {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text, [bool]$Ascii, [object[]]$CodeBlocks, $Highlighters, [bool]$Tokenize, [bool]$CodeGutter = $true)
    $lines = [regex]::Split($Text, '\r\n|\n|\r')
    # Share extraction boundaries, including PowerShell here-strings containing fences.
    $fences = @(Get-TuiDisplayFence $Text $Highlighters)
    $fenceIndex = 0
    $blockIndex = 0
    for ($index = 0; $index -lt $lines.Count; $index++) {
        if ($fenceIndex -lt $fences.Count -and $index + 1 -eq $fences[$fenceIndex].StartLine) {
            $fence = $fences[$fenceIndex]
            $fenceIndex++
            $language = ConvertTo-HarnessSafeText $fence.Language
            if (-not $language) {
                $language = 'code'
            }
            $heading = "--- $language ---"
            $code = $fence.Code
            if ($blockIndex -lt $CodeBlocks.Count -and (-not (Test-TuiRecordProperty $CodeBlocks[$blockIndex] 'Language') -or $CodeBlocks[$blockIndex].Language -ceq $language -or ((Test-TuiRecordProperty $CodeBlocks[$blockIndex] 'Fence') -and $CodeBlocks[$blockIndex].Fence -and $CodeBlocks[$blockIndex].Fence.Language -ceq $language))) {
                $code = $CodeBlocks[$blockIndex].Code
                $blockIndex++
                $heading = "--- $language #$blockIndex ---"
            }
            [pscustomobject]@{ Text = $heading; Prefix = ''; Color = 'Cyan'; Literal = $true; Rule = $false; Code = $false; Table = $false; Language = ''; Segments = @() }
            $prefix = if (-not $CodeGutter) {
                ''
            }
            elseif ($Ascii) {
                '| '
            }
            else {
                '│ '
            }
            foreach ($line in [regex]::Split($code, '\r\n|\n|\r')) {
                $safe = ConvertTo-HarnessSafeText $line
                $segments = @(if ($Tokenize) {
                        foreach ($segment in @(Get-TuiHighlightedLine -Text $safe -Language $language -Highlighters $Highlighters)) {
                            [pscustomobject]@{ Text = $segment.Text; Color = $segment.Color }
                        }
                    })
                [pscustomobject]@{ Text = $safe; Prefix = $prefix; Color = 'Default'; Literal = $false; Rule = $false; Code = $true; Table = $false; Language = $language; Segments = $segments }
            }
            $index = $fence.EndLine - 1
            continue
        }
        $line = ConvertTo-HarnessSafeText $lines[$index]
        $color = 'Default'
        $prefix = ''
        $rule = $false
        $quoteDepth = 0
        $quoteBar = $Ascii ? '| ' : '│ '
        while ($quoteDepth -lt 8 -and $line -match '^ {0,3}>\s?(?<quote>.*)$') {
            $line = $Matches.quote
            $prefix += $quoteBar
            $quoteDepth++
        }
        if ($quoteDepth -eq 0 -and $index + 1 -lt $lines.Count -and $lines[$index].Contains('|')) {
            $aligns = @(Test-TuiMarkdownTableDelimiter -Line $lines[$index + 1])
            if ($aligns.Count -gt 0) {
                $headers = @(Split-TuiMarkdownTableCell -Line $lines[$index])
                $bodyRows = [Collections.Generic.List[object]]::new()
                $rowIndex = $index + 2
                while ($rowIndex -lt $lines.Count -and $lines[$rowIndex].Trim() -and $lines[$rowIndex].Contains('|') -and
                    $lines[$rowIndex] -notmatch '^ {0,3}(?:`{3,}|~{3,})' -and
                    -not ($fenceIndex -lt $fences.Count -and $rowIndex + 1 -eq $fences[$fenceIndex].StartLine)) {
                    $bodyRows.Add(@(Split-TuiMarkdownTableCell -Line $lines[$rowIndex]))
                    $rowIndex++
                }
                [pscustomobject]@{
                    Text = ''; Prefix = ''; Color = 'Default'; Literal = $false; Rule = $false; Code = $false
                    Table = $true; Headers = $headers; Alignments = $aligns; Rows = $bodyRows.ToArray()
                    Language = ''; Segments = @()
                }
                $index = $rowIndex - 1
                continue
            }
        }
        $heading = [regex]::Match($line, '^ {0,3}#{1,6}\s+(?<text>.*?)(?:\s+#+)?\s*$')
        $isRule = $line -match '^ {0,3}(?:(?:\*\s*){3,}|(?:-\s*){3,}|(?:_\s*){3,})$'
        $isList = $line -match '^\s*(?:[-+*]|\d{1,9}[.)])\s+'
        $isTable = $line -match '^\s*\|'
        $isIndented = $line -match '^ {4,}'
        $canBeSetext = $quoteDepth -eq 0 -and $line.Trim() -and -not $heading.Success -and -not $isRule -and -not $isList -and -not $isTable -and -not $isIndented
        $taskSegments = $null
        if ($canBeSetext -and $index + 1 -lt $lines.Count -and $lines[$index + 1] -match '^ {0,3}(?:=+|-+)\s*$') {
            $index++
            $color = 'BrightCyan'
        }
        elseif ($heading.Success) {
            $line = $heading.Groups['text'].Value
            $color = 'BrightCyan'
        }
        elseif ($isRule) {
            $rule = $true
            $line = $(if ($Ascii) {
                    '-'
                }
                else {
                    '─'
                }) * 24
            $color = 'BrightBlack'
        }
        elseif ($line -match '^(?<indent>\s*)[-+*]\s+\[(?<check>[ xX])\]\s+(?<item>.*)$') {
            $checked = $Matches.check -ne ' '
            $indent = $Matches.indent
            $itemText = $Matches.item
            $box = $Ascii ? ($checked ? '[x] ' : '[ ] ') : ($checked ? '☑ ' : '☐ ')
            $boxColor = $checked ? 'Green' : 'BrightBlack'
            $line = $indent + $box + $itemText
            $taskSegments = @(
                if ($indent) {
                    New-TuiMarkdownSegment -Text $indent -Color 'Default'
                }
                New-TuiMarkdownSegment -Text $box -Color $boxColor
                Get-TuiMarkdownInlineSegment -Text $itemText -Color $color
            )
        }
        elseif ($line -match '^(?<indent>\s*)[-+*]\s+(?<item>.*)$') {
            $line = $Matches.indent + $(if ($Ascii) {
                    '- '
                }
                else {
                    '• '
                }) + $Matches.item
        }
        $segments = @(if ($null -ne $taskSegments) {
                $taskSegments
            }
            elseif ($Tokenize) {
                Get-TuiMarkdownInlineSegment $line $color
            })
        [pscustomobject]@{ Text = $line; Prefix = $prefix; Color = $color; Literal = $false; Rule = $rule; Code = $false; Table = $false; HasTaskSegments = ($null -ne $taskSegments); Language = ''; Segments = $segments }
    }
}

function Get-TuiMarkdownRow {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text, [int]$Width, [bool]$Ascii = $false, [object[]]$CodeBlocks = @(),
        [hashtable]$LineCache, [hashtable]$NextLineCache, $Highlighters, [bool]$CodeGutter = $true)
    $tokenize = $null -eq $LineCache -and $null -eq $NextLineCache
    $cache = ($tokenize -and $Highlighters -and -not $Highlighters.Faults.Count -and $Highlighters.ContainsKey('Logical') -and -not $CodeBlocks.Count) ? $Highlighters.Logical : $null
    $key = "$Ascii|$CodeGutter|$Text"
    $lines = if ($cache -and $cache.Entries.ContainsKey($key)) {
        $cache.Entries[$key]
    }
    else {
        $parsed = @(Get-TuiMarkdownLogicalLine -Text $Text -Ascii $Ascii -CodeBlocks $CodeBlocks -Highlighters $Highlighters -Tokenize $tokenize -CodeGutter $CodeGutter)
        $segments = 0
        foreach ($line in $parsed) {
            $segments += $line.Segments.Count + 1
        }
        if ($cache -and -not $Highlighters.Faults.Count -and $key.Length -le 16384 -and $cache.Entries.Count -lt 2048 -and
            $cache.Chars + $key.Length -le 2000000 -and $cache.Segments + $segments -le 32768) {
            $cache.Entries[$key] = $parsed
            $cache.Chars += $key.Length; $cache.Segments += $segments
        }
        $parsed
    }
    foreach ($line in $lines) {
        if ($line.PSObject.Properties['Table'] -and $line.Table) {
            Format-TuiMarkdownTableRow -Table $line -Width $Width -Ascii $Ascii
            continue
        }
        $ruleWidth = $line.Rule ? [Math]::Min(24, [Math]::Max(1, $Width - (Get-TuiTextWidth $line.Prefix))) : 0
        if (-not $tokenize) {
            $textLine = $line.Rule ? $line.Text.Substring(0, $ruleWidth) : $line.Text
            $preSegs = ($line.PSObject.Properties['HasTaskSegments'] -and $line.HasTaskSegments) ? $line.Segments : $null
            Get-TuiMarkdownLineRow -Text $textLine -Width $Width -Prefix $line.Prefix -Color $line.Color -Code $line.Code -Language $line.Language -Literal $line.Literal -LineCache $LineCache -NextLineCache $NextLineCache -Highlighters $Highlighters -Segments $preSegs
        }
        else {
            $textLine = $line.Rule ? $line.Text.Substring(0, $ruleWidth) : $line.Text
            $segments = $line.Rule ? @([pscustomobject]@{ Text = $textLine; Color = $line.Color }) : $line.Segments
            # Share wraps within this render only; never mutate a published frame/cache.
            $wrapped = ($Highlighters -and $Highlighters.ContainsKey('Wrapped')) ? $Highlighters.Wrapped : $null
            Get-TuiMarkdownLineRow -Text $textLine -Width $Width -Prefix $line.Prefix -Color $line.Color -Code $line.Code -Language $line.Language -Literal $line.Literal -LineCache $wrapped -NextLineCache $wrapped -Highlighters $Highlighters -Segments $segments
        }
    }
}

function Get-TuiOpenFenceAppend {
    [CmdletBinding()]
    param([string]$Text, [int]$Width, [bool]$Ascii, $Cache, $Highlighters, [bool]$CodeGutter = $true)
    if (-not $Cache -or $Cache.Width -ne $Width -or $Cache.Ascii -ne $Ascii -or
        (Get-TuiDisplayValue -Value $Cache -Name CodeGutter -Default $true) -ne $CodeGutter -or
        -not (Test-TuiRecordProperty $Cache 'OpenFence') -or -not $Cache.OpenFence) {
        return
    }
    $open = $Cache.OpenFence
    if (-not $Text.StartsWith($open.Text, [StringComparison]::Ordinal)) {
        return
    }
    $pending = $Text.Substring($open.Offset)
    # A closing candidate can change language-aware boundaries (including nested
    # PowerShell here-strings). Let the shared scanner resolve it from source.
    if ([regex]::IsMatch($pending, '(?:^|(?<=[\r\n])) {0,3}' + [regex]::Escape($open.Character) + '{' + $open.Length + ',}[ \t]*(?:[\r\n]|$)')) {
        return
    }
    $lines = [regex]::Matches($pending, '[^\r\n]*(?:\r\n|\n|\r|$)')
    $commit = [Math]::Max(0, $lines.Count - 2)
    $trimmedLength = $pending.TrimEnd("`r", "`n").Length
    while ($commit -gt 0 -and $lines[$commit].Index -ge $trimmedLength) {
        $commit--
    }
    $offset = $lines[$commit].Index
    $prefix = $CodeGutter ? ($Ascii ? '| ' : '│ ') : ''
    $render = {
        param($source)
        $code = $source.TrimEnd("`r", "`n")
        if ($open.Indent) {
            $code = [regex]::Replace($code, "(?m)(?:^|(?<=\r)) {0,$($open.Indent)}", '')
        }
        foreach ($line in [regex]::Split($code, '\r\n|\n|\r')) {
            Split-TuiStyledRow -Segments @(Get-TuiHighlightedLine -Text (ConvertTo-HarnessSafeText $line) -Language $open.Language -Highlighters $Highlighters) -Width $Width -Prefix $prefix
        }
    }
    $stable = [Collections.Generic.List[object]]::new()
    $stable.AddRange([object[]]$open.Rows)
    if ($offset -gt 0) {
        # Keep actual blank code rows; remove only the artificial trailing split row.
        $rawLines = [regex]::Split($pending.Substring(0, $offset), '\r\n|\n|\r')
        # The final separator belongs to the pending suffix, earlier blank lines do not.
        foreach ($line in $rawLines[0..($rawLines.Count - 2)]) {
            $codeLine = $open.Indent ? ([regex]::Replace($line, "^ {0,$($open.Indent)}", '')) : $line
            $stable.AddRange([object[]]@(Split-TuiStyledRow -Segments @(Get-TuiHighlightedLine -Text (ConvertTo-HarnessSafeText $codeLine) -Language $open.Language -Highlighters $Highlighters) -Width $Width -Prefix $prefix))
        }
    }
    $tail = @(& $render $pending.Substring($offset))
    $rows = [Collections.Generic.List[object]]::new()
    $rows.AddRange($stable.ToArray()); $rows.AddRange([object[]]$tail)
    $next = [pscustomobject]@{
        Width = $Width; Ascii = $Ascii; CodeGutter = $CodeGutter; Prefix = $Cache.Prefix; Rows = $Cache.Rows; Lines = $Cache.Lines
        OpenFence = if ($stable.Count -le 32768 -and $Text.Length -le 2000000) {
            [pscustomobject]@{ Text = $Text; Offset = $open.Offset + $offset; Rows = $stable.ToArray()
                Language = $open.Language; Character = $open.Character; Length = $open.Length; Indent = $open.Indent
            }
        }
        else {
            $null
        }
    }
    [pscustomobject]@{ Rows = $rows.ToArray(); Cache = $next; MutableChars = $pending.Length }
}

function Get-TuiStreamingMarkdown {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseLiteralInitializerForHashtable', '', Justification = 'Rendered text keys require ordinal case-sensitive equality, unlike literal PowerShell hashtables.')]
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text, [int]$Width, [bool]$Ascii, $Cache, $Highlighters, [bool]$CodeGutter = $true)
    $append = Get-TuiOpenFenceAppend -Text $Text -Width $Width -Ascii $Ascii -CodeGutter $CodeGutter -Cache $Cache -Highlighters $Highlighters
    if ($append) {
        return $append
    }
    $prefixLength = 0
    $stableRows = [Collections.Generic.List[object]]::new()
    $lineCache = $null
    $nextLines = [hashtable]::new([StringComparer]::Ordinal)
    if ($Cache -and $Cache.Width -eq $Width -and $Cache.Ascii -eq $Ascii -and
        (Get-TuiDisplayValue -Value $Cache -Name CodeGutter -Default $true) -eq $CodeGutter -and
        $Text.StartsWith($Cache.Prefix, [StringComparison]::Ordinal)) {
        $prefixLength = $Cache.Prefix.Length
        $stableRows.AddRange([object[]]$Cache.Rows)
        $lineCache = $Cache.Lines
    }
    $suffix = $Text.Substring($prefixLength)
    $lines = [regex]::Matches($suffix, '[^\r\n]*(?:\r\n|\n|\r|$)')
    # Keep the last two source lines mutable: setext lookahead, partial fences, tables and CRLF
    # can change their interpretation when the next chunk arrives.
    $commitLine = [Math]::Max(0, $lines.Count - 2)
    if ($commitLine -gt 0 -and $lines[$commitLine].Value.TrimEnd("`r", "`n") -match '^ {0,3}(?:=+|-+)\s*$') {
        $commitLine--
    }
    while ($commitLine -gt 0 -and ($lines[$commitLine].Value.Contains('|') -or $lines[$commitLine - 1].Value.Contains('|'))) {
        if (-not $lines[$commitLine - 1].Value.Trim()) {
            break
        }
        $commitLine--
    }
    $commitOffset = $lines[$commitLine].Index
    $fences = @(Get-TuiDisplayFence $suffix $Highlighters)
    foreach ($fence in $fences) {
        $unstable = -not $fence.IsTerminated
        if ($fence.IsTerminated) {
            $incomplete = @(Invoke-TuiHighlighter -Context $Highlighters -Language $fence.Language -Text $fence.Code -Mode Incomplete)
            $unstable = $incomplete.Count -and $incomplete[0]
        }
        if ($fence.StartOffset -lt $commitOffset -and
            ($unstable -or $fence.StartOffset + $fence.Length -ge $commitOffset)) {
            $commitOffset = $fence.StartOffset
            break
        }
    }
    if ($commitOffset -gt 0) {
        $committed = @(Get-TuiMarkdownRow -Text $suffix.Substring(0, $commitOffset) -Width $Width -Ascii $Ascii -CodeGutter $CodeGutter -CodeBlocks @() -LineCache $lineCache -NextLineCache $null -Highlighters $Highlighters)
        # Splitting at a line boundary creates an artificial trailing empty row.
        # The suffix renderer owns that line; real blank lines remain in the prefix.
        if ($committed.Count -and $committed[-1].Text -eq '') {
            $stableRows.AddRange([object[]]@($committed | Select-Object -SkipLast 1))
        }
        else {
            $stableRows.AddRange([object[]]$committed)
        }
        $prefixLength += $commitOffset
    }
    $tail = @(Get-TuiMarkdownRow -Text $Text.Substring($prefixLength) -Width $Width -Ascii $Ascii -CodeGutter $CodeGutter -CodeBlocks @() -LineCache $lineCache -NextLineCache $nextLines -Highlighters $Highlighters)
    $rows = [Collections.Generic.List[object]]::new()
    $rows.AddRange($stableRows.ToArray())
    $rows.AddRange([object[]]$tail)
    $openFence = $null
    if ($fences.Count -and -not $fences[-1].IsTerminated -and $fences[-1].StartOffset -eq $commitOffset -and $Text.Length -le 2000000 -and $rows.Count -le 32768) {
        $fence = $fences[-1]
        $start = $prefixLength
        $opening = [regex]::Match($Text.Substring($start), '^ {0,3}(?:`{3,}|~{3,})[^\r\n]*(?:\r\n|\n|\r)')
        if ($opening.Success) {
            $body = $start + $opening.Length
            $language = ConvertTo-HarnessSafeText $fence.Language
            if (-not $language) {
                $language = 'code'
            }
            $headingCount = @(Split-TuiDisplayLine "--- $language ---" $Width).Count
            $openFence = [pscustomobject]@{ Text = $Text.Substring(0, $body); Offset = $body
                Rows   = @($stableRows.ToArray()) + @($tail[0..($headingCount - 1)])
                Language = $language; Character = $fence.FenceCharacter; Length = $fence.FenceLength
                Indent = [regex]::Match($opening.Value, '^ *').Length
            }
            # Prime the same append path once; later frames inspect only the new tail.
            $seed = [pscustomobject]@{ Width = $Width; Ascii = $Ascii; CodeGutter = $CodeGutter; Prefix = $Text.Substring(0, $prefixLength)
                Rows = $stableRows.ToArray(); Lines = $nextLines; OpenFence = $openFence
            }
            $primed = Get-TuiOpenFenceAppend -Text $Text -Width $Width -Ascii $Ascii -CodeGutter $CodeGutter -Cache $seed -Highlighters $Highlighters
            if ($primed) {
                return $primed
            }
        }
    }
    [pscustomobject]@{
        Rows         = $rows.ToArray()
        Cache        = if ($stableRows.Count -le 32768 -and $prefixLength -le 2000000) {
            [pscustomobject]@{ Width = $Width; Ascii = $Ascii; CodeGutter = $CodeGutter; Prefix = $Text.Substring(0, $prefixLength); Rows = $stableRows.ToArray(); Lines = $nextLines }
        }
        else {
            $null
        }
        MutableChars = $Text.Length - $prefixLength
    }
}
