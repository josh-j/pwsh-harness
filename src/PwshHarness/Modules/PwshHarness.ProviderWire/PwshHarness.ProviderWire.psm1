#Requires -Version 7.6
Set-StrictMode -Version Latest
$script:ContractsManifest = Join-Path $PSScriptRoot '../PwshHarness.Abstractions/PwshHarness.Abstractions.psd1'
$script:ContractsModule = Import-Module $script:ContractsManifest -PassThru
$files = (Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'Public') -Filter '*.ps1' | Sort-Object Name).FullName
foreach ($block in Get-HarnessScriptBlock -Path $files) {
    . $block
}
Export-ModuleMember -Function Get-ProviderWireScriptBlock
