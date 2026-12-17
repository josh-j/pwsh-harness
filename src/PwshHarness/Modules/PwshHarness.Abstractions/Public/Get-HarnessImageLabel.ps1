#Requires -Version 7.6
function Get-HarnessImageLabel {
    <#.SYNOPSIS
    The display label of an image reference, such as [image: shot.png, 120 KB]; image bytes are never rendered.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Image)
    $length = [long]$Image.Length
    $size = $length -ge 1MB ? [string]::Format([cultureinfo]::InvariantCulture, '{0:0.0} MB', $length / 1MB) : ($length -ge 1KB ? [string]::Format([cultureinfo]::InvariantCulture, '{0:0} KB', $length / 1KB) : "$length B")
    "[image: $(ConvertTo-HarnessSafeText ([string]$Image.Name) -EscapeControls -MaxLength 255), $size]"
}
