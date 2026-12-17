#Requires -Version 7.6
function Resolve-HarnessAgentSelection {
    [CmdletBinding()]
    param([hashtable]$Options, [hashtable]$BoundParameters)
    $Options = $Options.Clone()
    $source = if ($BoundParameters.ContainsKey('Autonomy')) {
        'Parameter'
    }
    else {
        'Options'
    }
    $mode = if ($source -ceq 'Parameter') {
        $BoundParameters['Autonomy']
    }
    elseif ($Options.ContainsKey('Autonomy')) {
        $Options.Autonomy
    }
    else {
        $null
    }
    $Options.Remove('Autonomy')
    if ($mode) {
        # Mode names are case-insensitive input; everything after this compares the canonical name.
        $mode = @(@('Approve', 'Auto', 'ReadOnly') | Where-Object { $_ -eq [string]$mode }) + @([string]$mode) | Select-Object -First 1
    }
    if ($BoundParameters.ContainsKey('SaveConfig') -and $BoundParameters['SaveConfig'] -and $mode -ceq 'Auto') {
        throw 'Autonomy=Auto cannot be persisted; select it explicitly for each conversation.'
    }
    if ($BoundParameters.ContainsKey('Agent')) {
        $Options['Agent.Enabled'] = [bool]$BoundParameters['Agent']
    }
    if ($mode -cin @('Auto', 'ReadOnly')) {
        $Options['Agent.Enabled'] = $true
    }
    [pscustomobject]@{ Mode = $mode; Source = $source; Options = $Options }
}
function Merge-HarnessCliFlagOption {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][hashtable]$Options, [Parameter(Mandatory)][hashtable]$BoundParameters)
    $merged = $Options.Clone()
    if ($BoundParameters.ContainsKey('MaxSteps')) {
        $merged['Agent.MaxSteps'] = [int]$BoundParameters['MaxSteps']
    }
    if ($BoundParameters.ContainsKey('TimeoutSeconds')) {
        $timeout = [int]$BoundParameters['TimeoutSeconds']
        $merged['TimeoutSeconds'] = $timeout
        $merged['Agent.MaxRunSeconds'] = $timeout
    }
    if ($BoundParameters.ContainsKey('SystemPrompt')) {
        $merged['SystemPrompt'] = [string]$BoundParameters['SystemPrompt']
    }
    if ($BoundParameters.ContainsKey('AllowedTools')) {
        $tools = @([string[]]$BoundParameters['AllowedTools'] | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $merged['Agent.AllowedTools'] = [string[]]$tools
    }
    if ($BoundParameters.ContainsKey('OptionalExtensions')) {
        $optional = @([string[]]$BoundParameters['OptionalExtensions'] | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $merged['Extensions.Optional'] = [string[]]$optional
    }
    $merged
}
