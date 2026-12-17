#Requires -Version 7.6
Import-Module (Join-Path $PSScriptRoot '../../Modules/PwshHarness.ProviderWire/PwshHarness.ProviderWire.psd1') -Scope Local
foreach ($block in Get-ProviderWireScriptBlock -Component Usage) {
    . $block
}
