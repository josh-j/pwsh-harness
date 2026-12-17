@{
    RootModule           = 'PwshHarness.psm1'
    NestedModules        = @(
        'Modules/PwshHarness.Abstractions/PwshHarness.Abstractions.psd1'
        'Modules/PwshHarness.Engine/PwshHarness.Engine.psd1'
        'Modules/PwshHarness.Tui/PwshHarness.Tui.psd1'
    )
    ModuleVersion        = '1.0.0'
    CompatiblePSEditions = @('Core')
    GUID                 = '9c66a28c-326b-4b47-957b-076bfaee2d16'
    Author               = 'PwshHarness contributors'
    Copyright            = '(c) PwshHarness contributors. All rights reserved.'
    Description          = 'Instance-based terminal assistant with transactional language packs.'
    PowerShellVersion    = '7.6'
    FunctionsToExport    = @(
        'Get-HarnessUsageCounter', 'New-HarnessUsage', 'ConvertTo-HarnessDecimal', 'New-HarnessNativeBatch', 'Get-HarnessSha256', 'Get-HarnessPathSnapshot', 'Read-HarnessTextFile',
        'ConvertTo-HarnessSafeText', 'Get-HarnessSecretPattern', 'Get-HarnessSecretSuffixLength', 'Protect-HarnessText', 'Test-HarnessSecretName',
        'Get-HarnessCredentialOrigin', 'New-HarnessToolCall', 'Assert-HarnessToolCall',
        'New-HarnessToolResult', 'Assert-HarnessToolResult', 'Get-HarnessToolModelData',
        'New-HarnessAgentRun', 'Assert-HarnessAgentRun',
        'New-HarnessAgentRunSummary', 'Assert-HarnessAgentRunSummary',
        'New-HarnessPreparedOperation', 'Assert-HarnessPreparedOperation',
        'New-HarnessHost',
        'Remove-HarnessHost',
        'Invoke-PwshHarness',
        'Start-PwshHarness',
        'Set-PwshHarnessConfig',
        'Remove-PwshHarnessCredential',
        'Get-HarnessSession',
        'Export-HarnessSession',
        'Remove-HarnessSession',
        'Test-HarnessCode',
        'New-HarnessMessage',
        'Assert-HarnessMessage',
        'New-HarnessChatRequest',
        'Assert-HarnessChatRequest',
        'New-HarnessChatChunk',
        'Assert-HarnessChatChunk',
        'New-HarnessChatResponse',
        'Assert-HarnessChatResponse',
        'New-HarnessCodeBlock',
        'Assert-HarnessCodeBlock',
        'New-HarnessDiagnostic',
        'Assert-HarnessDiagnostic',
        'New-HarnessChunk', 'Assert-HarnessChunk',
        'New-HarnessContextItem',
        'Assert-HarnessContextItem',
        'New-HarnessTurnResult',
        'Assert-HarnessTurnResult',
        'New-HarnessModelProfile',
        'Assert-HarnessModelProfile',
        'New-HarnessExtensionManifest',
        'Assert-HarnessExtensionManifest',
        'New-HarnessFixResult',
        'Assert-HarnessFixResult',
        'New-HarnessFrozen', 'New-HarnessTargetProfile',
        'Assert-HarnessTargetProfile'
    )
    VariablesToExport    = @('HarnessApiVersion')
    CmdletsToExport      = @()
    AliasesToExport      = @('pwsh-harness')
    PrivateData          = @{
        PSData = @{
            Tags         = @('PowerShell', 'AI', 'Assistant', 'Terminal', 'TUI', 'CLI', 'Agent', 'PSEdition_Core')
            ProjectUri   = 'https://github.com/josh-j/pwsh-harness'
            ReleaseNotes = 'Instance-based PowerShell 7.6+ terminal assistant with headless CLI, NDJSON streaming, session management, and transactional extensions.'
        }
    }
}
