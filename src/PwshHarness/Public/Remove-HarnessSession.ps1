#Requires -Version 7.6
function Remove-HarnessSession {
    <#
    .SYNOPSIS
    Remove a persisted session journal and its optional crash-recovery checkpoint file.
    .DESCRIPTION
    Validates the session identifier, resolves the configured SessionDirectory, verifies the target is a regular file
    (refusing symbolic links, junctions, hard links, and directories), and deletes the session journal safely.
    Supports pipeline input from Get-HarnessSession and -WhatIf/-Confirm via SupportsShouldProcess.
    .PARAMETER Id
    The session identifier (BaseName of the saved session journal).
    .PARAMETER Config
    Optional resolved configuration hashtable specifying SessionDirectory.
    .PARAMETER HarnessHost
    Optional harness host instance. Uses the default host when omitted.
    .PARAMETER PassThru
    Return a summary object describing the removed session.
    .EXAMPLE
    Remove-HarnessSession -Id 0123456789abcdef0123456789abcdef
    .EXAMPLE
    Get-HarnessSession | Remove-HarnessSession -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('BaseName', 'SessionId')]
        [ValidateNotNullOrEmpty()]
        [string]$Id,
        [hashtable]$Config,
        [object]$HarnessHost,
        [switch]$PassThru
    )
    process {
        try {
            if ($Id -cnotmatch '\A[a-zA-Z0-9_-]+\z' -or $Id -match '(?i)\A(?:con|prn|aux|nul|com[1-9]|lpt[1-9])\z') {
                throw 'Invalid session id. Use one or more ASCII letters, digits, underscores or hyphens.'
            }
            $activeHost = $HarnessHost ? $HarnessHost : (Get-HarnessDefaultHarnessHost)
            $activeConfig = $Config ? $Config : $activeHost.ConfigService.Resolve()
            $sessionDir = Resolve-HarnessFileSystemPath -Path $activeConfig.SessionDirectory -Purpose 'session directory'
            $dirSnapshot = Get-HarnessPathSnapshot -Path $sessionDir -AllowMissing -NoHardLinks
            if (-not $dirSnapshot.Item -or $dirSnapshot.Item -isnot [IO.DirectoryInfo]) {
                throw "Session '$Id' does not exist."
            }
            $sessionFile = Join-Path $sessionDir "$Id.jsonl"
            $snapshot = Get-HarnessPathSnapshot -Path $sessionFile -AllowMissing -NoHardLinks
            if (-not $snapshot.Item) {
                throw "Session '$Id' does not exist."
            }
            if ($snapshot.Item -isnot [IO.FileInfo]) {
                throw 'Session log must be a regular file, not a link, directory or special file.'
            }
            $checkpointFile = Join-Path $sessionDir "$Id.checkpoint.json"
            $checkpointSnapshot = Get-HarnessPathSnapshot -Path $checkpointFile -AllowMissing -NoHardLinks
            if ($PSCmdlet.ShouldProcess($sessionFile, "Remove session '$Id'")) {
                Invoke-HarnessFileRetry -Operation { [IO.File]::Delete($sessionFile) }
                if ($checkpointSnapshot.Item -and $checkpointSnapshot.Item -is [IO.FileInfo]) {
                    Invoke-HarnessFileRetry -Operation { [IO.File]::Delete($checkpointFile) }
                }
                if ($PassThru) {
                    [pscustomobject]@{
                        SessionId = $Id
                        Path      = $sessionFile
                        Removed   = $true
                    }
                }
            }
        }
        catch {
            Invoke-HarnessPublicError -Command $PSCmdlet -Record $_
        }
    }
}
