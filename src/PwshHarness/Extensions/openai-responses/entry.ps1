#Requires -Version 7.6
# Shared helpers execute in this extension's scope: credentials and private caches are never borrowed.
Import-Module (Join-Path $PSScriptRoot '../../Modules/PwshHarness.ProviderWire/PwshHarness.ProviderWire.psd1') -Scope Local
foreach ($block in Get-ProviderWireScriptBlock) {
    . $block
}
foreach ($block in Get-HarnessScriptBlock -Path @('Wire', 'Transport').ForEach({ Join-Path $PSScriptRoot "$_.ps1" })) {
    . $block
}
{
    param($Harness)
    $script:Credentials = $Harness.Credentials
    $script:Clock = $Harness.Clock
    $script:Events = $Harness.Events
    $script:HttpClient = $null
    $Harness.Settings.Declare('OpenAIResponses.ApiKeyEnvironment', [string], 'OPENAI_API_KEY')
    $Harness.RequestMiddleware.Add('OpenAIResponsesEndpoint', {
            param($request)
            if ($request.Config.Provider -ceq 'OpenAIResponses' -and -not $request.Config.BaseUrl) {
                $request.Config.BaseUrl = 'https://api.openai.com'
            }
        }, -1000)
    $Harness.Services.Add('handoff.openai-responses', ${function:Invoke-OpenAIResponsesReplayHandoff})
    $Harness.Providers.Add('OpenAIResponses', {
            param($request, $callback, $token)
            Invoke-OpenAIResponsesProvider -Context $request -OnToken $callback -CancellationToken $token
        }, @{
            Configure    = ${function:Initialize-OpenAIResponsesConnection}
            # The default model id is unverified: no live request was made. It selects the shipped gpt-6-luna profile.
            CoreDefaults = @{ Model = 'gpt-6-luna'; BaseUrlEnvironment = 'OPENAI_BASE_URL' }
            Streaming    = $true
            Usage        = $true
        })
}
