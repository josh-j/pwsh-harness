#Requires -Version 7.6
function New-HarnessPreparedOperation {
    <#
    .SYNOPSIS
    Construct language-neutral candidate data; preparation does not authorize a side effect.
    #>
    [CmdletBinding()]
    [OutputType([HarnessPreparedOperation])]
    param(
        [string]$Id,
        [string]$Kind,
        [AllowEmptyString()][string]$Source = '',
        [string]$ContextRoot,
        [object[]]$Targets = @(),
        [Collections.IDictionary]$CapturedSettings = @{},
        [object[]]$Files = @(),
        [Collections.IDictionary]$Command,
        [Nullable[datetime]]$DeadlineUtc,
        [string[]]$Risks = @(),
        [Nullable[bool]]$AutoAuthorizable = $null
    )
    $allowAuto = $null -ne $AutoAuthorizable ? [bool]$AutoAuthorizable : ($Kind -cin @('write', 'edit', 'rename', 'pwsh'))
    $value = [HarnessPreparedOperation]::new($Id, $Kind, $Source, (Get-HarnessSha256 -Text $Source), $ContextRoot, (New-HarnessFrozen $Targets),
        (New-HarnessFrozen $CapturedSettings), (New-HarnessFrozen $Files), (New-HarnessFrozen $Command), $DeadlineUtc, (New-HarnessFrozen $Risks), $allowAuto)
    Assert-HarnessPreparedOperation -Value $value
    $value
}
