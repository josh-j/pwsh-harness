#Requires -Version 7.6
function Export-HarnessSession {
    <#
    .SYNOPSIS
    Export a persisted session transcript to Markdown, JSON, or a registered exporter plug-in format.
    .DESCRIPTION
    Reads a saved session journal through the harness host, formats it as Markdown (default), JSON, or using a
    registered PlatformAdapters Exporter plug-in, and writes the output atomically while refusing symbolic links,
    junctions, hard links, and non-filesystem paths.
    .PARAMETER Id
    The session identifier (BaseName of the saved session journal).
    .PARAMETER Path
    Destination filesystem path for the exported file.
    .PARAMETER Format
    Export format name: markdown (default), md, json, or a format registered by an Exporter platform adapter.
    .PARAMETER Config
    Optional resolved configuration hashtable specifying SessionDirectory.
    .PARAMETER HarnessHost
    Optional harness host instance. Uses the default host when omitted.
    .EXAMPLE
    Export-HarnessSession -Id 0123456789abcdef0123456789abcdef -Path ./session.md
    .EXAMPLE
    Export-HarnessSession -Id 0123456789abcdef0123456789abcdef -Path ./session.json -Format json
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)]
        [Alias('BaseName', 'SessionId')]
        [ValidateNotNullOrEmpty()]
        [string]$Id,
        [Parameter(Mandatory, Position = 1)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,
        [ValidateNotNullOrEmpty()]
        [string]$Format = 'markdown',
        [hashtable]$Config,
        [object]$HarnessHost
    )
    process {
        try {
            if ($Id -cnotmatch '\A[a-zA-Z0-9_-]+\z' -or $Id -match '(?i)\A(?:con|prn|aux|nul|com[1-9]|lpt[1-9])\z') {
                throw 'Invalid session id. Use one or more ASCII letters, digits, underscores or hyphens.'
            }
            $activeHost = $HarnessHost ? $HarnessHost : (Get-HarnessDefaultHarnessHost)
            $activeConfig = $Config ? $Config : $activeHost.ConfigService.Resolve()
            $entries = @($activeHost.GetSession($activeConfig, $Id))
            $resolved = Resolve-HarnessFileSystemPath -Path $Path -Purpose 'session export'
            $null = Get-HarnessPathSnapshot -Path $resolved -AllowMissing -NoHardLinks
            $normalizedFormat = $Format.Trim().ToLowerInvariant()
            $content = $null
            if ($normalizedFormat -in @('markdown', 'md')) {
                $markdown = [Text.StringBuilder]::new()
                $null = $markdown.AppendLine("# PowerShell harness session $Id")
                foreach ($entry in $entries) {
                    $null = $markdown.AppendLine("`n## $($entry.Role) — $($entry.Time)`n")
                    $null = $markdown.AppendLine([string]$entry.Text)
                }
                $content = $markdown.ToString()
            }
            else {
                if ($activeHost.PSObject.Properties['PlatformAdapters']) {
                    $matchedName = $null
                    foreach ($adapter in @($activeHost.PlatformAdapters.List('Exporter'))) {
                        $adapterFormat = [string](Get-HarnessRecordValue -Record $adapter -Name 'Format')
                        $adapterName = [string](Get-HarnessRecordValue -Record $adapter -Name 'Name')
                        if ($adapterName -and ($adapterFormat -ieq $normalizedFormat -or $adapterName -ieq $normalizedFormat)) {
                            $matchedName = $adapterName
                            break
                        }
                    }
                    if ($matchedName) {
                        $snapshot = [pscustomobject]@{
                            SessionId  = $Id
                            Transcript = $entries
                            Config     = $activeConfig
                        }
                        $exported = $activeHost.PlatformAdapters.Invoke('Exporter', $matchedName, 'Export', @($snapshot, @{ Format = $normalizedFormat; Path = $resolved }))
                        if ($exported -is [array] -and $exported.Count -eq 1) {
                            $exported = $exported[0]
                        }
                        if ($exported -isnot [string]) {
                            throw "Exporter '$matchedName' did not return string content for format '$normalizedFormat'."
                        }
                        $content = $exported
                    }
                }
                if ($null -eq $content) {
                    if ($normalizedFormat -ceq 'json') {
                        $content = [ordered]@{
                            SessionId  = $Id
                            ExportedAt = [datetime]::UtcNow.ToString('o')
                            Entries    = $entries
                        } | ConvertTo-Json -Depth 30
                    }
                    else {
                        throw "Unsupported export format '$Format'. Supported built-in formats: markdown, json."
                    }
                }
            }
            if ($PSCmdlet.ShouldProcess($resolved, "Export session '$Id' ($normalizedFormat)")) {
                $bytes = [Text.UTF8Encoding]::new($false).GetBytes($content)
                Write-HarnessAtomicFile -Path $resolved -Bytes $bytes
                [pscustomobject]@{
                    SessionId  = $Id
                    Path       = $resolved
                    Format     = $normalizedFormat
                    EntryCount = $entries.Count
                    Bytes      = $bytes.Length
                }
            }
        }
        catch {
            Invoke-HarnessPublicError -Command $PSCmdlet -Record $_
        }
    }
}
