#Requires -Version 7.6
function Get-HarnessImageMediaType {
    <#.SYNOPSIS
    The media type the leading bytes declare: image/png, image/jpeg, image/webp or image/gif, or '' for anything else.
    .DESCRIPTION
    Detection uses magic bytes, never a file name extension; SVG and other text formats are not images here.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)
    $head = [Convert]::ToHexString($Bytes, 0, [Math]::Min(12, $Bytes.Length))
    if ($head.StartsWith('89504E470D0A1A0A')) {
        'image/png'
    }
    elseif ($head.StartsWith('FFD8FF')) {
        'image/jpeg'
    }
    elseif ($head.StartsWith('474946383761') -or $head.StartsWith('474946383961')) {
        'image/gif'
    }
    elseif ($head.Length -eq 24 -and $head.StartsWith('52494646') -and $head.EndsWith('57454250')) {
        'image/webp'
    }
    else {
        ''
    }
}
