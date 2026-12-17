#Requires -Version 7.6
# Each attached image counts as this many input tokens: providers bill images by pixel size, not by base64 length, and
# about 1,600 tokens covers a typical screenshot after provider downscaling. The estimate keeps budgets bounded without
# decoding images.
$script:ImageTokenEstimate = 1600
# Per session: base64 by content hash (the only copy for a session that is not persisted) and hashes /image clear omitted.
$script:ImageStates = [Runtime.CompilerServices.ConditionalWeakTable[object, hashtable]]::new()
# Per-session RAM cap for cached base64 payloads (64 MiB holds a full 8 x 5 MiB prompt while bounding long sessions).
$script:ImageCacheBytes = 64MB
# <SessionDirectory>/images holds each image once for every journal there. After a prompt stores a new image, images no
# journal references any more (their session was removed) go first, then the least recently used, until it fits.
$script:ImageStoreBytes = 256MB
function Set-EngineImageUse {
    # Last use is the write time: access times are often not recorded. A store that refuses it keeps the older time.
    [CmdletBinding()]
    param([string]$Path)
    try {
        [IO.File]::SetLastWriteTimeUtc($Path, [datetime]::UtcNow)
    }
    catch {
        Write-Verbose "Image last use not recorded: $($_.Exception.Message)"
    }
}
function Limit-EngineImageStore {
    # Keep names images the current prompt holds before its journal record exists. An unreferenced image younger than
    # Grace may be another host's prompt that is not journaled yet, and an unreadable journal may reference any image,
    # so then none counts as unreferenced. A file another host holds or removed stays for the next sweep.
    [CmdletBinding()]
    param([string]$SessionDirectory, [string[]]$Keep = @(), [long]$MaxBytes = $script:ImageStoreBytes, [timespan]$Grace = [timespan]::FromHours(1))
    $directory = [IO.DirectoryInfo]::new((Join-Path $SessionDirectory 'images'))
    if (-not $directory.Exists) {
        return
    }
    # Regular files only, listed as Read-EngineSession lists journals: links and special files are never read or removed.
    $list = { param($Path, $Filter) @($IsWindows ? [IO.DirectoryInfo]::new($Path).EnumerateFiles($Filter) : (Get-ChildItem -LiteralPath $Path -Filter $Filter -File -Force)).Where({ Test-EngineSessionFile $_ }) }
    $kept = [Collections.Generic.HashSet[string]]::new([string[]]@($Keep | Where-Object { $_ }), [StringComparer]::Ordinal)
    $total = 0L
    $candidates = [Collections.Generic.List[IO.FileInfo]]::new()
    foreach ($file in (& $list $directory.FullName '*')) {
        if ($file.Name -cmatch '^[0-9a-f]{64}$') {
            $total += $file.Length
            if (-not $kept.Contains($file.Name)) {
                $candidates.Add($file)
            }
        }
    }
    $referenced = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $known = $true
    foreach ($journal in (& $list $SessionDirectory '*.jsonl')) {
        try {
            $reader = [IO.StreamReader]::new([IO.FileStream]::new($journal.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete'))
            try {
                while ($null -ne ($line = $reader.ReadLine())) {
                    if ($line.Contains('"Sha256"')) {
                        foreach ($match in [regex]::Matches($line, '"Sha256":"([0-9a-f]{64})"')) {
                            $null = $referenced.Add($match.Groups[1].Value)
                        }
                    }
                }
            }
            finally {
                $reader.Dispose()
            }
        }
        catch {
            $known = $false
        }
    }
    $remove = {
        param($File)
        try {
            $File.Delete()
            $true
        }
        catch {
            Write-Verbose "Image store kept $($File.Name): $($_.Exception.Message)"
            $false
        }
    }
    $now = [datetime]::UtcNow
    $used = [Collections.Generic.List[IO.FileInfo]]::new()
    # Delete refreshes a FileInfo, so its length is read first.
    foreach ($file in $candidates) {
        $length = $file.Length
        if ($known -and -not $referenced.Contains($file.Name) -and $now - $file.LastWriteTimeUtc -gt $Grace -and (& $remove $file)) {
            $total -= $length
        }
        else {
            $used.Add($file)
        }
    }
    foreach ($file in @($used | Sort-Object LastWriteTimeUtc)) {
        if ($total -le $MaxBytes) {
            break
        }
        $length = $file.Length
        if (& $remove $file) {
            $total -= $length
        }
    }
}
function Get-EngineImageState {
    [CmdletBinding()]
    param($State)
    $images = $null
    if (-not $script:ImageStates.TryGetValue($State, [ref]$images)) {
        $images = @{ Data = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal); Bytes = 0L; Omitted = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal) }
        $script:ImageStates.Add($State, $images)
    }
    $images
}
function Set-EngineImageCacheEntry {
    [CmdletBinding()]
    param($Images, [string]$Hash, [string]$Data)
    if ($Images.Data.Contains($Hash)) {
        $Images.Bytes -= ([string]$Images.Data[$Hash]).Length
        $Images.Data.Remove($Hash)
    }
    $Images.Data[$Hash] = $Data
    $Images.Bytes += $Data.Length
    while ($Images.Bytes -gt $script:ImageCacheBytes -and $Images.Data.Count -gt 1) {
        $Images.Bytes -= ([string]$Images.Data[0]).Length
        $Images.Data.RemoveAt(0)
    }
}
function Get-EngineImageData {
    # Base64 of a referenced image from the session cache or the content-addressed store, or '' when it is unavailable.
    [CmdletBinding()]
    [OutputType([string])]
    param($State, $Image)
    $images = Get-EngineImageState $State
    $hash = [string]$Image.Sha256
    if ($images.Data.Contains($hash)) {
        $data = [string]$images.Data[$hash]
        $images.Data.Remove($hash)
        $images.Data[$hash] = $data
        return $data
    }
    $path = Join-Path $State.Config.SessionDirectory "images/$hash"
    try {
        $bytes = (Read-HarnessFileByte -Path $path -MaximumBytes 5MB -AllowMissing).Bytes
    }
    catch {
        return ''
    }
    if (-not $bytes.Length -or (Get-HarnessSha256 $bytes) -cne $hash -or (Get-HarnessImageMediaType $bytes) -cne $Image.MediaType) {
        return ''
    }
    Set-EngineImageUse $path
    $data = [Convert]::ToBase64String($bytes)
    Set-EngineImageCacheEntry -Images $images -Hash $hash -Data $data
    $data
}
function Add-EngineTurnImage {
    # Reads, stores and returns the references of the images a typed prompt attaches: /image attachments, then @path
    # mentions. Pending attachments stay until every image is read, so a refusal leaves them for /image clear.
    [CmdletBinding()]
    param($State, [string[]]$Mentions = @())
    $pending = $State.Context.PSObject.Properties['Images'] ? $State.Context.Images : @()
    $paths = [Collections.Generic.List[string]]::new()
    foreach ($path in @(@($pending | ForEach-Object { $_.Path }) + $Mentions)) {
        if ($path -and -not $paths.Contains($path)) {
            $paths.Add($path)
        }
    }
    if ($paths.Count -gt 8) {
        throw "A prompt carries at most 8 images; this one has $($paths.Count). Remove some @image mentions or use /image clear."
    }
    $images = Get-EngineImageState $State
    $stored = $false
    $references = @(foreach ($path in $paths) {
            try {
                $file = Read-HarnessImageFile -Path $path
            }
            catch {
                throw "Image not attached: $($_.Exception.Message) Remove it from the prompt or use /image clear."
            }
            $hash = $file.Image.Sha256
            if ($State.Persist) {
                $target = Join-Path $State.Config.SessionDirectory "images/$hash"
                if (-not [IO.File]::Exists($target)) {
                    Write-HarnessAtomicFile -Path $target -Bytes $file.Bytes -Private
                    $stored = $true
                }
                else {
                    Set-EngineImageUse $target
                }
            }
            Set-EngineImageCacheEntry -Images $images -Hash $hash -Data ([Convert]::ToBase64String($file.Bytes))
            $null = $images.Omitted.Remove($hash)
            $file.Image
        })
    if ($pending.Count) {
        $pending.Clear()
    }
    if ($stored) {
        Limit-EngineImageStore -SessionDirectory $State.Config.SessionDirectory -Keep @($references | ForEach-Object { $_.Sha256 })
    }
    $references
}
function Get-EngineImagePlaceholder {
    [CmdletBinding()]
    [OutputType([string])]
    param($Image, [string]$Reason = 'omitted')
    "[image ${Reason}: $(ConvertTo-HarnessSafeText ([string]$Image.Name) -EscapeControls -MaxLength 255), sha256 $(([string]$Image.Sha256).Substring(0, 12))]"
}
function Copy-EngineRequestImage {
    # The request copy of a message's images: each carries its base64 Data; omitted or unavailable images become text.
    [CmdletBinding()]
    param($State, $Source, $Copy)
    $parts = [Collections.Generic.List[object]]::new()
    $omitted = (Get-EngineImageState $State).Omitted
    foreach ($image in $Source.Images) {
        $data = $omitted.Contains([string]$image.Sha256) ? '' : (Get-EngineImageData $State $image)
        if ($data) {
            $part = New-HarnessImageReference -Sha256 $image.Sha256 -MediaType $image.MediaType -Length $image.Length -Name $image.Name
            $part.Data = $data
            $parts.Add($part)
        }
        else {
            $Copy.Content = ($Copy.Content ? $Copy.Content + "`n" : '') + (Get-EngineImagePlaceholder $image ($omitted.Contains([string]$image.Sha256) ? 'omitted' : 'unavailable'))
        }
    }
    if ($parts.Count) {
        $Copy | Add-Member NoteProperty Images $parts.ToArray()
    }
}
function Get-EngineWireTokenEstimate {
    # Wire text tokens, counting each attached image at the fixed estimate instead of its base64 characters.
    [CmdletBinding()]
    param($Store, $Request, [string]$Text, [switch]$Uncalibrated)
    $count = 0
    foreach ($message in $Request.Messages) {
        foreach ($image in @($message.PSObject.Properties['Images'] ? $message.Images : @())) {
            $count++
            if ($image['Data']) {
                $Text = $Text.Replace([string]$image['Data'], '')
            }
        }
    }
    (Get-EngineTokenEstimate -Store $Store -Text $Text -Config $Request.Config -Uncalibrated:$Uncalibrated) + $count * $script:ImageTokenEstimate
}
function Get-EngineRecordImage {
    # Valid image references of a transcript record (live hashtable or restored JSON object); malformed ones are skipped.
    [CmdletBinding()]
    param($Record)
    $metadata = $Record -and $Record.PSObject.Properties['Metadata'] ? $Record.Metadata : $null
    $images = $metadata -is [Collections.IDictionary] ? $metadata['Images'] : ($metadata -and $metadata.PSObject.Properties['Images'] ? $metadata.Images : $null)
    foreach ($image in @($images | Where-Object { $_ })) {
        try {
            New-HarnessImageReference -Sha256 $image.Sha256 -MediaType $image.MediaType -Length $image.Length -Name $image.Name
        }
        catch {
            Write-Verbose 'Skipped a malformed image reference.'
        }
    }
}
