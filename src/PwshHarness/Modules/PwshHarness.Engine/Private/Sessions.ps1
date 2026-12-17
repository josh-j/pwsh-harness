#Requires -Version 7.6
$script:AuditSizes = [Runtime.CompilerServices.ConditionalWeakTable[object, object]]::new()
$script:RestoredTranscripts = [Runtime.CompilerServices.ConditionalWeakTable[object, object]]::new()
$script:SessionTimings = [Runtime.CompilerServices.ConditionalWeakTable[object, object]]::new()
function Set-EngineSessionTiming {
    [CmdletBinding()]
    param($State, $Timing = $null)
    if ($null -eq $State) {
        return
    }
    $null = $script:SessionTimings.Remove($State)
    if ($null -ne $Timing) {
        $script:SessionTimings.Add($State, $Timing)
    }
}
function Get-EngineSessionTiming {
    [CmdletBinding()]
    param($State)
    $timing = $null
    if ($null -ne $State -and $script:SessionTimings.TryGetValue($State, [ref]$timing)) {
        return $timing
    }
    $null
}
function Get-EngineCheckpointPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([hashtable]$Config, [string]$SessionId)
    Assert-EngineSessionId $SessionId
    Join-Path ([string]$Config.SessionDirectory) "$SessionId.checkpoint.json"
}
function Get-EngineSessionCheckpoint {
    [CmdletBinding()]
    param($Store, [string]$SessionId, [hashtable]$Config = $null, [switch]$RawJson)
    Assert-EngineHostActive $Store
    Assert-EngineSessionId $SessionId
    $targetConfig = ($Config -and $Config.ContainsKey('SessionDirectory') -and $Config.SessionDirectory) ? $Config : $Store.Config
    $path = Get-EngineCheckpointPath -Config $targetConfig -SessionId $SessionId
    if (-not [IO.File]::Exists($path)) {
        return $null
    }
    $snapshot = Read-HarnessTextFile -Path $path -MaximumBytes 4194304 -NoHardLinks
    $data = ConvertFrom-Json -InputObject $snapshot.Text -AsHashtable -Depth 64 -DateKind String -ErrorAction Stop
    if ($data -isnot [Collections.IDictionary] -or $data['Version'] -ne 1 -or [string]$data['SessionId'] -cne $SessionId) {
        throw 'Invalid session checkpoint.'
    }
    foreach ($forbidden in @('Autonomy', 'Activation', 'Auto', 'Credentials', 'ApiKey')) {
        $data.Remove($forbidden)
    }
    if ($RawJson) {
        return $snapshot.Text
    }
    New-HarnessFrozen $data
}
function Remove-EngineSessionCheckpoint {
    [CmdletBinding()]
    param([hashtable]$Config, [string]$SessionId)
    if (-not $Config -or -not $Config.ContainsKey('SessionDirectory') -or -not $Config.SessionDirectory -or -not (Test-EngineSessionId $SessionId)) {
        return
    }
    $path = Join-Path ([string]$Config.SessionDirectory) "$SessionId.checkpoint.json"
    if ([IO.File]::Exists($path)) {
        try {
            $item = Get-EngineSessionFile $path
            if ($item) {
                [IO.File]::Delete($path)
            }
        }
        catch {
            Write-Verbose "Failed to remove session checkpoint: $($_.Exception.Message)"
        }
    }
}
function Get-EngineAuditSize {
    [CmdletBinding()]
    param($State)
    $records = $State.Transcript
    $size = $null
    $null = $script:AuditSizes.TryGetValue($records, [ref]$size)
    if (-not $size -or $size.Records -ne $records.Count -or
        ($records.Count -and (-not [object]::ReferenceEquals($size.First, $records[0]) -or -not [object]::ReferenceEquals($size.Last, $records[-1])))) {
        $size = @{ Records = $records.Count; Bytes = 0L; First = $null; Last = $null }
        foreach ($record in $records) {
            $size.Bytes += [Text.Encoding]::UTF8.GetByteCount(($record | ConvertTo-Json -Depth 64 -Compress)) + 1L
        }
        if ($records.Count) {
            $size.First = $records[0]; $size.Last = $records[-1]
        }
        $null = $script:AuditSizes.Remove($records)
        $script:AuditSizes.Add($records, $size)
    }
    $size
}
function Assert-EngineAuditAdmission {
    [CmdletBinding()]
    param($State, [long]$AdditionalBytes = 0)
    $size = Get-EngineAuditSize $State
    if ($size.Bytes + $AdditionalBytes -ge $State.Config.'Session.MaxAuditBytes' -or $size.Records -ge $State.Config.'Session.MaxAuditRecords') {
        $failure = [InvalidOperationException]::new('Session audit limit reached. Existing evidence and pending approvals are retained. Cancel pending work and use /compact to continue with bounded context while retaining earlier evidence, or /export path.md and start a new session. No new work was started.')
        $failure.Data['FailureOrigin'] = 'SessionAuditLimit'
        $failure.Data['AgentStopReason'] = 'AuditLimit'
        throw $failure
    }
}
function Test-EngineSessionId {
    [CmdletBinding()]
    param([string]$Id)
    # Device names such as con or nul are refused everywhere, so a session store opens on Windows too.
    $Id -cmatch '\A[a-zA-Z0-9_-]+\z' -and $Id -notmatch '(?i)\A(?:con|prn|aux|nul|com[1-9]|lpt[1-9])\z'
}
function Assert-EngineSessionId {
    [CmdletBinding()]
    param([string]$Id)
    if (-not (Test-EngineSessionId $Id)) {
        throw 'Invalid session id. Use one or more ASCII letters, digits, underscores or hyphens.'
    }
}
function Test-EngineSessionFile {
    [CmdletBinding()]
    param($Item)
    $Item -is [IO.FileInfo] -and $Item.LinkType -ne 'HardLink' -and
    -not (Test-HarnessLinkItem $Item) -and
    ($IsWindows -or $Item.UnixStat.ItemType -eq 'File')
}
function Get-EngineSessionFile {
    [CmdletBinding()]
    param([string]$Path)
    try {
        $item = if ($IsWindows) {
            $directory = [bool]([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::Directory)
            $directory ? [IO.DirectoryInfo]::new($Path) : [IO.FileInfo]::new($Path)
        }
        else {
            Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        }
    }
    catch [Management.Automation.ItemNotFoundException], [IO.FileNotFoundException], [IO.DirectoryNotFoundException] {
        return
    }
    if (-not (Test-EngineSessionFile $item)) {
        throw 'Session log must be a regular file, not a link, directory or special file.'
    }
    $item
}
function Assert-EngineSessionIdle {
    [CmdletBinding()]
    param($State)
    if ($State.Busy) {
        throw 'An operation is already running in this session. Wait for it to finish before running another action.'
    }
}
function Copy-EngineAuditMetadata {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Metadata is a mass noun; the analyzer reads its final s as a plural.')]
    [CmdletBinding()]
    param([object]$Metadata)
    # Budget diagnostics belong to the live turn, not the retained audit history.
    # Copy before pruning so returned results and caller-owned metadata stay intact.
    $names = if ($Metadata -is [Collections.IDictionary]) {
        @($Metadata.psbase.Keys)
    }
    elseif ($Metadata) {
        @($Metadata.PSObject.Properties | ForEach-Object { $_.Name })
    }
    else {
        @()
    }
    if ($names -contains 'Requests') {
        $stored = @{}
        # Assign within branches: pipeline-valued conditionals unwrap empty/single arrays.
        foreach ($name in $names) {
            if ($Metadata -is [Collections.IDictionary]) {
                $stored[$name] = $Metadata[$name]
            }
            else {
                $stored[$name] = $Metadata.$name
            }
        }
        $stored.Requests = @(foreach ($request in $Metadata.Requests) {
                $fields = [ordered]@{}
                $names = if ($request -is [Collections.IDictionary]) {
                    @($request.psbase.Keys)
                }
                else {
                    @($request.PSObject.Properties | ForEach-Object { $_.Name })
                }
                foreach ($name in $names) {
                    if ($name -ne 'InputBudget') {
                        if ($request -is [Collections.IDictionary]) {
                            $fields[$name] = $request[$name]
                        }
                        else {
                            $fields[$name] = $request.$name
                        }
                    }
                }
                [pscustomobject]$fields
            })
        $Metadata = if ($Metadata -is [Collections.IDictionary]) {
            $stored
        }
        else {
            [pscustomobject]$stored
        }
    }
    return , $Metadata
}
function Open-EngineSessionStream {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Path', Justification = 'Used inside the retried scriptblock.')]
    [CmdletBinding()]
    param([string]$Path)
    $options = [IO.FileStreamOptions]::new()
    $options.Mode = [IO.FileMode]::OpenOrCreate; $options.Access = [IO.FileAccess]::ReadWrite
    $options.Share = [IO.FileShare]::None; $options.BufferSize = 0
    if (-not $IsWindows) {
        $options.UnixCreateMode = [IO.UnixFileMode]384
    }
    Invoke-HarnessFileRetry { [IO.FileStream]::new($Path, $options) }
}
function Repair-EngineSessionTail {
    [CmdletBinding()]
    param($Stream)
    if (-not $Stream.Length) {
        return
    }
    $null = $Stream.Seek(-1, [IO.SeekOrigin]::End)
    if ($Stream.ReadByte() -in @(10, 13)) {
        return
    }
    $end = $Stream.Length; $start = $end; $found = $false
    $buffer = [byte[]]::new(4096)
    do {
        $count = [int][Math]::Min($buffer.Length, $start); $start -= $count
        $Stream.Position = $start; $Stream.ReadExactly($buffer, 0, $count)
        $index = [Math]::Max([Array]::LastIndexOf($buffer, [byte]10, $count - 1, $count), [Array]::LastIndexOf($buffer, [byte]13, $count - 1, $count))
        if ($index -ge 0) {
            $start += $index + 1; $found = $true
        }
        if ($end - $start -gt 16777216) {
            throw 'Session tail exceeds the 16 MiB recovery bound.'
        }
    } while (-not $found -and $start -gt 0)
    $bytes = [byte[]]::new($end - $start)
    $Stream.Position = $start; $Stream.ReadExactly($bytes, 0, $bytes.Length)
    $valid = $true
    try {
        $null = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF) | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        $valid = $false
    }
    if ($valid) {
        $Stream.Position = $end; $Stream.WriteByte(10)
    }
    else {
        $Stream.SetLength($start)
    }
}
function Add-EngineTranscript {
    [CmdletBinding()]
    param($State, [string]$Role, [string]$Text, [object]$Metadata = $null, [string]$Time = '')
    $timing = Get-EngineSessionTiming -State $State
    $previous = Enter-EngineAgentTiming -Timing $timing -Name Journal
    try {
        Write-EngineTranscriptEntry -State $State -Role $Role -Text $Text -Metadata $Metadata -Time $Time
    }
    finally {
        $null = Enter-EngineAgentTiming -Timing $timing -Name $previous
    }
}
function Remove-EngineReplayMetadata {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Metadata is a mass noun; the analyzer reads its final s as a plural.')]
    [CmdletBinding()]
    param([object]$Metadata)
    if ($Metadata -is [Collections.IDictionary]) {
        if (-not $Metadata.Contains('Replay')) {
            return $null
        }
        $copy = [ordered]@{}
        foreach ($key in @($Metadata.psbase.Keys)) {
            if ($key -cne 'Replay') {
                $copy[$key] = $Metadata[$key]
            }
        }
        return $copy
    }
    if ($Metadata -and $Metadata.PSObject.Properties['Replay']) {
        $copy = [ordered]@{}
        foreach ($property in $Metadata.PSObject.Properties) {
            if ($property.Name -cne 'Replay') {
                $copy[$property.Name] = $property.Value
            }
        }
        return [pscustomobject]$copy
    }
    $null
}
function Write-EngineTranscriptEntry {
    [CmdletBinding()]
    param($State, [string]$Role, [string]$Text, [object]$Metadata, [string]$Time = '')
    Assert-EngineSessionId $State.SessionId
    $audit = Get-EngineAuditSize $State
    if (-not $State.Busy) {
        Assert-EngineAuditAdmission $State
    }
    $entry = [pscustomobject]@{
        Time     = ($Time ? $Time : [datetime]::UtcNow.ToString('o'))
        Role     = $Role
        Text     = $Text
        Metadata = (Copy-EngineAuditMetadata $Metadata)
    }
    $json = ($entry | ConvertTo-Json -Depth 64 -Compress) + "`n"
    $entryBytes = [Text.Encoding]::UTF8.GetByteCount($json)
    if ($audit.Bytes + $entryBytes -ge $State.Config.'Session.MaxAuditBytes') {
        $withoutReplay = Remove-EngineReplayMetadata -Metadata $entry.Metadata
        if ($null -ne $withoutReplay) {
            $entry.Metadata = $withoutReplay
            $json = ($entry | ConvertTo-Json -Depth 64 -Compress) + "`n"
            $entryBytes = [Text.Encoding]::UTF8.GetByteCount($json)
        }
    }
    if (-not $State.Busy -or $Role -ceq 'user') {
        Assert-EngineAuditAdmission -State $State -AdditionalBytes $entryBytes
    }
    if ($State.Persist) {
        $stream = $null
        try {
            if (-not [IO.Directory]::Exists($State.Config.SessionDirectory)) {
                Protect-HarnessPrivateItem ($IsWindows ? [IO.Directory]::CreateDirectory($State.Config.SessionDirectory) : [IO.Directory]::CreateDirectory($State.Config.SessionDirectory, [IO.UnixFileMode]448))
            }
            $file = Join-Path $State.Config.SessionDirectory "$($State.SessionId).jsonl"
            $null = Get-EngineSessionFile $file
            $stream = Open-EngineSessionStream $file
            if (-not $IsWindows) {
                [IO.File]::SetUnixFileMode($stream.SafeFileHandle, [IO.UnixFileMode]384)
            }
            elseif ($stream.Length -eq 0) {
                Protect-HarnessPrivateItem ([IO.FileInfo]::new($file))
            }
            Repair-EngineSessionTail $stream
            $null = $stream.Seek(0, [IO.SeekOrigin]::End)
            $bytes = [Text.UTF8Encoding]::new($false).GetBytes($json)
            # Per-step progress and tool output reach the OS without a forced disk write, avoiding drive wear;
            # the next user, assistant, approval or stop record's forced write also commits them.
            $stream.Write($bytes); $stream.Flush($Role -cnotin @('agent-request', 'agent-calls', 'agent-usage', 'agent-reminder', 'tool-result', 'tool-read', 'run', 'notice'))
        }
        catch {
            # Retain failed evidence explicitly, without treating it as a durable commit.
            $entry | Add-Member NoteProperty JournalFailure 'This entry was not persisted to the session journal.'
            $State.Transcript.Add($entry)
            if ($Role -eq 'request-failure' -and $entry.Metadata -is [Collections.IDictionary]) {
                $entry.Metadata.TranscriptFailure = $_.Exception.Message
            }
            throw
        }
        finally {
            if ($stream) {
                $stream.Dispose()
            }
        }
    }
    $State.Transcript.Add($entry)
    $audit.Records = $State.Transcript.Count
    $audit.Bytes += $entryBytes
    $audit.First = $State.Transcript[0]; $audit.Last = $entry
}
function Read-EngineSession {
    [CmdletBinding()]
    param($Store, [hashtable]$Config, [string]$Id)
    if ($Store) {
        Assert-EngineHostActive $Store
    }
    if ($Id) {
        Assert-EngineSessionId $Id
    }
    $exists = $IsWindows ? [IO.Directory]::Exists($Config.SessionDirectory) : (Test-Path -LiteralPath $Config.SessionDirectory)
    if (-not $exists) {
        if ($Id) {
            throw "Session '$Id' does not exist."
        }
        return
    }
    if (-not $Id) {
        $items = if ($IsWindows) {
            ([IO.DirectoryInfo]::new($Config.SessionDirectory)).EnumerateFileSystemInfos('*.jsonl') |
                Where-Object { -not ($_.Attributes -band [IO.FileAttributes]'Hidden,System') }
        }
        else {
            Get-ChildItem -LiteralPath $Config.SessionDirectory -Filter '*.jsonl'
        }
        $items |
            Where-Object { (Test-EngineSessionId $_.BaseName) -and (Test-EngineSessionFile $_) } |
            Select-Object BaseName, LastWriteTime, Length
        return
    }
    $file = Join-Path $Config.SessionDirectory "$Id.jsonl"
    $item = Get-EngineSessionFile $file
    if (-not $item) {
        throw "Session '$Id' does not exist."
    }
    $maxBytes = [long]$Config.'Session.MaxAuditBytes'
    $overLimit = $item.Length -ge $maxBytes
    $overrunCap = [int][Math]::Min(268435456L, $maxBytes + 8MB)
    if ($item.Length -gt $overrunCap) {
        throw 'Session audit limit reached while restoring. Keep the journal and explicitly increase Session.MaxAuditBytes before resuming. The current conversation was preserved.'
    }
    $snapshot = Read-HarnessFileByte -Path $file -MaximumBytes ($overLimit ? $overrunCap : [int]$maxBytes)
    $text = [Text.Encoding]::UTF8.GetString($snapshot.Bytes).TrimStart([char]0xFEFF)
    $reader = [IO.StringReader]::new($text)
    $count = 0
    $bytesRead = 0L
    $finalizationRoles = @('assistant', 'agent-stop', 'agent-not-executed', 'history-note', 'request-failure', 'tool-result', 'tool-read', 'agent-usage', 'run', 'approval')
    $restored = [Collections.Generic.List[object]]::new()
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            if (-not $line.Trim()) {
                continue
            }
            $count++
            if ($count -gt $Config.'Session.MaxAuditRecords') {
                throw 'Session audit limit reached while restoring. Keep the journal and explicitly increase Session.MaxAuditRecords before resuming. The current conversation was preserved.'
            }
            $lineBytes = [Text.Encoding]::UTF8.GetByteCount($line) + 1L
            try {
                $entry = $line | ConvertFrom-Json -Depth 64 -ErrorAction Stop
            }
            catch {
                if ($overLimit) {
                    throw 'Session audit limit reached while restoring. Keep the journal and explicitly increase Session.MaxAuditBytes before resuming. The current conversation was preserved.'
                }
                if ($reader.Peek() -eq -1 -and -not $text.EndsWith("`n") -and -not $text.EndsWith("`r")) {
                    break
                }
                throw
            }
            if ($overLimit) {
                $role = ($entry -and $entry.PSObject.Properties['Role'] -and $entry.Role -is [string]) ? $entry.Role : ''
                if (-not $role -or ($role -ceq 'user' -and $bytesRead + $lineBytes -ge $maxBytes) -or
                    ($bytesRead -ge $maxBytes -and $role -cnotin $finalizationRoles)) {
                    throw 'Session audit limit reached while restoring. Keep the journal and explicitly increase Session.MaxAuditBytes before resuming. The current conversation was preserved.'
                }
            }
            $bytesRead += $lineBytes
            if ($entry.PSObject.Properties['Metadata']) {
                $entry.Metadata = Copy-EngineAuditMetadata $entry.Metadata
            }
            $restored.Add($entry)
        }
    }
    finally {
        $reader.Dispose()
    }
    if ($restored.Count) {
        $script:RestoredTranscripts.AddOrUpdate($restored[0], $restored.Count)
    }
    $restored.ToArray()
}
function Assert-EngineSessionOwner {
    [CmdletBinding()]
    param($Store, $Session)
    Assert-EngineHostActive $Store
    $owner = if ($Session -and $Session.PSObject.Properties['HostId']) {
        $Session.HostId
    }
    if (-not [string]::Equals($owner, $Store.HostId, [StringComparison]::Ordinal)) {
        throw 'The session is unavailable or belongs to another host.'
    }
    Assert-EngineSessionId $Session.SessionId
    Update-EngineAgentAuthority $Store $Session
}
