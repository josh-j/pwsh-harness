#Requires -Version 7.6
function New-HarnessMessage {
    <#
    .SYNOPSIS
    Construct a validated Message data record.
    .DESCRIPTION
    A user message may carry image references (New-HarnessImageReference) as its Images note property.
    #>
    [CmdletBinding()]
    [OutputType([HarnessMessage])]
    param(
        [HarnessRole]$Role = [HarnessRole]::user,
        [string]$Content = '',
        [object[]]$Images = @()
    )
    $message = [HarnessMessage]::new($Role, $Content)
    if ($Images.Count) {
        if ($Role -ne [HarnessRole]::user) {
            throw 'Only user messages carry images.'
        }
        $message | Add-Member NoteProperty Images @(foreach ($image in $Images) {
                New-HarnessImageReference -Sha256 $image.Sha256 -MediaType $image.MediaType -Length $image.Length -Name $image.Name
            })
    }
    $message
}
