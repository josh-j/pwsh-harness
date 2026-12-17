#Requires -Version 7.6
function Read-HarnessImageFile {
    <#.SYNOPSIS
    Read a PNG, JPEG, WebP or GIF file of at most 5 MiB as an image reference and its bytes.
    .DESCRIPTION
    The type comes from the file's magic bytes. Directories, links and special files are refused; a refusal is a short
    reason after the file name.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path)
    $full = [IO.Path]::GetFullPath($Path)
    $item = [IO.FileInfo]::new($full)
    $bytes = $null; $type = ''
    # Path.Exists is true for a dangling link, which the link check then refuses.
    $reason = if (-not [IO.Path]::Exists($full)) {
        'was not found'
    }
    elseif ([IO.Directory]::Exists($full)) {
        'is a directory'
    }
    elseif (Test-HarnessLinkItem $item) {
        'is a link'
    }
    if (-not $reason) {
        try {
            if ($item.Length -gt 5MB) {
                $reason = 'is larger than 5 MiB'
            }
            else {
                $bytes = (Read-HarnessFileByte -Path $full -MaximumBytes 5MB).Bytes
                $type = Get-HarnessImageMediaType $bytes
            }
        }
        catch {
            $reason = $_.Exception.Message -ceq 'File exceeds its byte limit.' ? 'is larger than 5 MiB' : 'is a link or special file, or changed while reading'
        }
    }
    if (-not $reason -and -not $type) {
        $reason = 'is not a PNG, JPEG, WebP or GIF image'
    }
    if ($reason) {
        throw "$(ConvertTo-HarnessSafeText $item.Name -EscapeControls -MaxLength 255) $reason."
    }
    @{ Image = (New-HarnessImageReference -Sha256 (Get-HarnessSha256 $bytes) -MediaType $type -Length $bytes.Length -Name $item.Name); Bytes = $bytes }
}
