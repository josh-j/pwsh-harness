#Requires -Version 7.6
function ConvertTo-HarnessDecimal {
    <#.SYNOPSIS
    Convert a number or its invariant text to the decimal it was written as; null converts to 0, as a cast does.
    .DESCRIPTION
    .NET 11 (PowerShell 7.7) converts a double to the decimal nearest its binary value, so 0.02 becomes
    0.0200000000000000004163336342, and PowerShell's casts, binding and mixed arithmetic follow, even from text. A double, or
    a decimal that is exactly such a conversion, becomes its shortest round-trip text parsed as a decimal, so money compares
    and adds the same on every runtime.
    #>
    [CmdletBinding()]
    [OutputType([decimal])]
    param([Parameter(Position = 0)]$Value)
    $invariant = [cultureinfo]::InvariantCulture
    if ($Value -is [string]) {
        return [decimal]::Parse($Value.Trim(), [Globalization.NumberStyles]::Float, $invariant)
    }
    # Above 2^53 every double is an integer, which converts exactly.
    $binary = $Value -is [double] -or ($Value -is [decimal] -and [decimal]::Abs($Value) -lt 9007199254740992 -and [decimal][double]$Value -eq $Value)
    if (-not $binary) {
        return [decimal]$Value
    }
    if (-not [double]::IsFinite($Value)) {
        throw 'A decimal needs a finite number.'
    }
    [decimal]::Parse(([double]$Value).ToString('R', $invariant), [Globalization.NumberStyles]::Float, $invariant)
}
