#Requires -Version 7.6
function New-HarnessImageReference {
    <#.SYNOPSIS
    An image a user message carries by reference: content SHA-256, media type, byte length and original file name.
    .DESCRIPTION
    References never hold image bytes. Hosts store the bytes once under the hash and providers receive them only on the
    request copy of a message.
    #>
    [CmdletBinding()]
    [OutputType([Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{64}$', Options = 'None')][string]$Sha256,
        [Parameter(Mandatory)][ValidateSet('image/png', 'image/jpeg', 'image/webp', 'image/gif', IgnoreCase = $false)][string]$MediaType,
        [Parameter(Mandatory)][ValidateRange(1, 5242880)][long]$Length,
        [AllowEmptyString()][string]$Name = ''
    )
    [ordered]@{ Sha256 = $Sha256; MediaType = $MediaType; Length = $Length; Name = (ConvertTo-HarnessSafeText ([IO.Path]::GetFileName($Name)) -EscapeControls -MaxLength 255) }
}
