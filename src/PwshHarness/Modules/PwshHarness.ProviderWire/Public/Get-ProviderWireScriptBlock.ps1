#Requires -Version 7.6
function Get-ProviderWireScriptBlock {
    <#
    .SYNOPSIS
    Return parsed provider-wire helper scriptblocks for dot-sourcing into a provider extension's isolated scope.
    .DESCRIPTION
    Each provider extension dot-sources these compiled blocks into its own module scope so HTTP clients,
    rate windows, clocks, events, replay caches and credential facades remain strictly isolated per host
    and extension instance with no shared mutable state and no cross-extension file paths.
    #>
    [CmdletBinding()]
    [OutputType([scriptblock])]
    param(
        [ValidateSet('Usage', 'Request', 'ToolWire', 'ProviderErrors', 'Sse', 'HttpSupport')]
        [string[]]$Component = @('Usage', 'Request', 'ToolWire', 'ProviderErrors', 'Sse', 'HttpSupport')
    )
    $privateRoot = Join-Path $PSScriptRoot '../Private'
    $paths = @($Component.ForEach({ Join-Path $privateRoot "$_.ps1" }))
    Get-HarnessScriptBlock -Path $paths
}
