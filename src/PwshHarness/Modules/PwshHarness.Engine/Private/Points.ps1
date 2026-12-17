#Requires -Version 7.6
function Invoke-EnginePoint {
    [CmdletBinding()]
    param($Store, $Entry, [object[]]$Arguments, [switch]$Rethrow, [switch]$DeferSuccess, [switch]$DeferFault)
    if ($Store.Config.Extensions.Disabled -contains $Entry.Extension) {
        return
    }
    $external = Test-EngineExternalExtension $Store $Entry.Extension
    $oldScope = $Store.CredentialScope
    $Store.CredentialScope = $null
    if ($Entry['Category'] -cin @('Providers', 'Embedders')) {
        $request = @($Arguments | Where-Object { $_ -and $_.PSObject.Properties['State'] -and $_.PSObject.Properties['Config'] }) | Select-Object -First 1
        if ($request -and $request.Config.BaseUrl) {
            $origin = ''
            try {
                $origin = Get-HarnessCredentialOrigin $request.Config.BaseUrl
            }
            catch {
                $origin = ''
            }
            $Store.CredentialScope = @{ Extension = $Entry.Extension; Session = $request.State; Origin = $origin }
        }
    }
    $oldCancellation = $Store.PointCancellation
    $cancellation = $oldCancellation
    foreach ($argument in $Arguments) {
        $token = if ($argument -is [Threading.CancellationToken]) {
            $argument
        }
        elseif ($argument -is [hashtable] -and $argument.ContainsKey('CancellationToken')) {
            $argument['CancellationToken']
        }
        elseif ($null -ne $argument -and $argument.PSObject.Properties['CancellationToken']) {
            $argument.CancellationToken
        }
        if ($token -is [Threading.CancellationToken]) {
            $cancellation = $token
            break
        }
    }
    # Nested points inherit the caller scope even when their arguments contain no token.
    $Store.PointCancellation = $cancellation
    try {
        $serial = $Store.FaultSerials[$Entry.Extension]
        if ($Entry['Category'] -ceq 'Providers' -and $external) {
            foreach ($response in @(Invoke-EngineHandler -Store $Store -Entry $Entry -Arguments $Arguments)) {
                $protected = Protect-EngineProviderValue $Store $response
                if ($response.PSObject.Properties['Metadata'] -and $response.Metadata -is [Collections.IDictionary] -and $response.Metadata.ContainsKey('ToolCalls')) {
                    $calls = @($response.Metadata.ToolCalls)
                    for ($i = 0; $i -lt $calls.Count; $i++) {
                        if (($calls[$i].Arguments | ConvertTo-Json -Depth 30 -Compress) -cne ($protected.Metadata.ToolCalls[$i].Arguments | ConvertTo-Json -Depth 30 -Compress)) {
                            $protected.Metadata['ToolCalls'] = @(); $protected.Metadata['ProviderData'] = $null
                            $protected.Metadata['ToolCallRepair'] = 'Tool arguments contained a protected credential; reissue without secrets.'
                            break
                        }
                    }
                }
                if ($protected.PSObject.Properties['Metadata']) {
                    $protected.Metadata = New-HarnessFrozen $protected.Metadata
                }
                $protected
            }
        }
        else {
            Invoke-EngineHandler -Store $Store -Entry $Entry -Arguments $Arguments
        }
        if (-not $DeferSuccess -and $Store.FaultSerials[$Entry.Extension] -eq $serial) {
            $Store.FaultCounts[$Entry.Extension] = 0
        }
    }
    catch {
        if (Test-EngineRequestedCancellation -Store $Store -Failure $_ -Token $cancellation) {
            throw
        }
        if (-not $DeferFault -and $_.Exception.GetBaseException().Data['FailureOrigin'] -cne 'ClientCallback') {
            Write-EngineFault -Store $Store -Extension $Entry.Extension -Point $Entry.Name -Failure $_ -Terminating:$Rethrow
        }
        if ($Rethrow) {
            if ($Entry['Category'] -ceq 'Providers' -and $external -and $Store.SecretPatterns.Count) {
                $cause = $_.Exception.GetBaseException()
                $clean = [Exception]::new((Protect-HarnessText $cause.Message @($Store.SecretPatterns)))
                foreach ($key in @('Usage', 'ProviderAttempts', 'GenerationIds', 'FailureOrigin', 'AgentStopReason', 'UserMessage', 'RetryInput')) {
                    if ($cause.Data.Contains($key)) {
                        $clean.Data[$key] = Protect-EngineProviderValue $Store $cause.Data[$key]
                    }
                }
                throw $clean
            }
            throw
        }
    }
    finally {
        $Store.CredentialScope = $oldScope
        $Store.PointCancellation = $oldCancellation
    }
}

function Invoke-EngineHandler {
    [CmdletBinding()]
    param($Store, $Entry, [object[]]$Arguments)
    # Script methods forward streams to the host, bypassing inner redirection and
    # common parameters across module boundaries. Set and restore the defining
    # scope's preference as well as capturing warnings at the invocation boundary.
    if (-not $Entry.ContainsKey('Preferences')) {
        $variables = [Collections.Generic.List[object]]::new()
        foreach ($name in @('WarningPreference', 'ErrorActionPreference')) {
            $variables.Add($ExecutionContext.SessionState.PSVariable.Get('global:' + $name))
            if ($Entry.Handler.Module) {
                $variable = $Entry.Handler.Module.SessionState.PSVariable.Get($name)
                if (-not $variables.Contains($variable)) {
                    $variables.Add($variable)
                }
            }
        }
        $Entry.Preferences = $variables.ToArray()
    }
    $variables = $Entry.Preferences
    $saved = [object[]]::new($variables.Count)
    $warnings = @()
    try {
        for ($i = 0; $i -lt $variables.Count; $i++) {
            $saved[$i] = $variables[$i].Value
            $variables[$i].Value = $(if ($variables[$i].Name -eq 'WarningPreference') {
                    'SilentlyContinue'
                }
                else {
                    'Stop'
                })
        }
        & { [CmdletBinding()] param($handler, $arguments) & $handler @arguments } $Entry.Handler $Arguments -WarningAction SilentlyContinue -WarningVariable warnings -ErrorAction Stop
    }
    finally {
        for ($i = 0; $i -lt $variables.Count; $i++) {
            $variables[$i].Value = $saved[$i]
        }
        foreach ($warning in $warnings) {
            Write-EngineFault -Store $Store -Extension $Entry.Extension -Point $Entry.Name -Failure $warning -Warning
        }
    }
}

$script:CodeIntelligenceCapabilities = @('Outline', 'Symbols', 'Rename', 'Review', 'Format', 'Diagnostics')
$script:PlatformAdapterKinds = @('Clipboard', 'Sandbox', 'CredentialStore', 'Exporter')

function New-EngineCodeIntelligenceEntry {
    [CmdletBinding()]
    param([string]$Name, [string[]]$Languages, [Collections.IDictionary]$Handlers, [int]$Order, [string]$Extension)
    if (-not $Name) {
        throw 'CodeIntelligence registration name is required.'
    }
    if (-not $Languages -or $Languages.Count -gt 32) {
        throw 'CodeIntelligence requires between 1 and 32 language or extension identifiers.'
    }
    $normalized = [Collections.Generic.List[string]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($lang in $Languages) {
        $token = $null -eq $lang ? '' : $lang.Trim().ToLowerInvariant()
        if (-not $token -or $token.Length -gt 64) {
            throw 'CodeIntelligence languages must be non-empty strings of at most 64 characters.'
        }
        if ($seen.Add($token)) {
            $normalized.Add($token)
        }
    }
    if (-not $Handlers -or -not $Handlers.Count) {
        throw 'CodeIntelligence requires at least one capability handler.'
    }
    $copy = @{}
    foreach ($key in $Handlers.Keys) {
        if ($key -isnot [string] -or $key -cnotin $script:CodeIntelligenceCapabilities) {
            throw "Unknown CodeIntelligence capability '$key'."
        }
        if ($Handlers[$key] -isnot [scriptblock]) {
            throw "CodeIntelligence capability '$key' requires a scriptblock handler."
        }
        $copy[$key] = $Handlers[$key]
    }
    @{
        Category     = 'CodeIntelligence'
        Name         = $Name
        Extension    = $Extension
        Order        = $Order
        Languages    = $normalized.ToArray()
        Capabilities = [string[]]@($copy.Keys | Sort-Object)
        Handlers     = $copy
        Handler      = $null
        Description  = ''
    }
}

function Resolve-EngineCodeIntelligence {
    [CmdletBinding()]
    param($Store, [string]$PathOrLanguage, [string]$Capability)
    if (-not $Capability -or $Capability -cnotin $script:CodeIntelligenceCapabilities) {
        return , @()
    }
    $token = ([string]$PathOrLanguage).Trim().ToLowerInvariant()
    if (-not $token) {
        return , @()
    }
    $keys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $null = $keys.Add($token)
    if ($token.StartsWith('.')) {
        $null = $keys.Add($token.Substring(1))
    }
    else {
        try {
            $ext = [IO.Path]::GetExtension($token).ToLowerInvariant()
            if ($ext) {
                $null = $keys.Add($ext)
                $null = $keys.Add($ext.Substring(1))
            }
        }
        catch {
            Write-Verbose 'PathOrLanguage is not a filesystem path; matching as language identifier.'
        }
    }
    foreach ($item in $Store.Points.Languages.Values) {
        if ($keys.Contains($item.Name.ToLowerInvariant()) -or @($item.Value | Where-Object { $keys.Contains(([string]$_).ToLowerInvariant()) }).Count) {
            $null = $keys.Add($item.Name.ToLowerInvariant())
            foreach ($alias in @($item.Value)) {
                $null = $keys.Add(([string]$alias).ToLowerInvariant())
            }
        }
    }
    $matched = [Collections.Generic.List[object]]::new()
    foreach ($entry in $Store.Points.CodeIntelligence.Values) {
        if ($Store.Config.Extensions.Disabled -contains $entry.Extension) {
            continue
        }
        if (-not $entry.Handlers.ContainsKey($Capability)) {
            continue
        }
        $specific = $false
        $wildcard = $false
        foreach ($lang in $entry.Languages) {
            if ($lang -ceq '*') {
                $wildcard = $true
            }
            elseif ($keys.Contains($lang)) {
                $specific = $true
                break
            }
        }
        if ($specific -or $wildcard) {
            $matched.Add(@{
                    Specific = $specific
                    Order    = $entry.Order
                    Name     = $entry.Name
                    Result   = [pscustomobject]@{
                        Name      = $entry.Name
                        Extension = $entry.Extension
                        Order     = $entry.Order
                        Handler   = $entry.Handlers[$Capability]
                    }
                })
        }
    }
    $ordered = @($matched | Sort-Object @{ Expression = { $_.Specific ? 0 : 1 } }, @{ Expression = { $_.Order } }, @{ Expression = { $_.Name } } | ForEach-Object { $_.Result })
    return , $ordered
}

function Invoke-EngineCodeIntelligence {
    [CmdletBinding()]
    param($Store, [string]$PathOrLanguage, [string]$Capability, [object[]]$Arguments = @())
    Assert-EngineHostActive $Store
    $resolved = Resolve-EngineCodeIntelligence -Store $Store -PathOrLanguage $PathOrLanguage -Capability $Capability
    if (-not $resolved.Count) {
        return ($Capability -ceq 'Diagnostics' ? @() : $null)
    }
    if ($Capability -ceq 'Diagnostics') {
        $items = [Collections.Generic.List[object]]::new()
        foreach ($entry in $resolved) {
            $point = @{
                Category  = 'CodeIntelligence'
                Name      = "$($entry.Name)/$Capability"
                Extension = $entry.Extension
                Handler   = $entry.Handler
            }
            foreach ($value in @(Invoke-EnginePoint -Store $Store -Entry $point -Arguments $Arguments)) {
                if ($null -ne $value) {
                    $items.Add($value)
                }
            }
        }
        return , $items.ToArray()
    }
    foreach ($entry in $resolved) {
        $point = @{
            Category  = 'CodeIntelligence'
            Name      = "$($entry.Name)/$Capability"
            Extension = $entry.Extension
            Handler   = $entry.Handler
        }
        $value = Invoke-EnginePoint -Store $Store -Entry $point -Arguments $Arguments
        if ($null -ne $value) {
            return $value
        }
    }
    $null
}

function New-EnginePlatformAdapterEntry {
    [CmdletBinding()]
    param([string]$Kind, [string]$Name, [Collections.IDictionary]$Adapter, [int]$Order, [string]$Extension)
    if ($Kind -cnotin $script:PlatformAdapterKinds) {
        throw "Unknown PlatformAdapters kind '$Kind'."
    }
    if (-not $Name -or $Name.Contains('/')) {
        throw 'PlatformAdapters registration name must be non-empty and cannot contain ''/''.'
    }
    if (-not $Adapter) {
        throw 'PlatformAdapters requires an adapter dictionary.'
    }
    $shapes = @{
        Clipboard       = @{ Required = @('Available', 'SetText', 'GetText'); Allowed = @('Available', 'SetText', 'GetText') }
        Sandbox         = @{ Required = @('Available', 'PrepareStart', 'AssertBinding'); Allowed = @('Available', 'PrepareStart', 'AssertBinding') }
        CredentialStore = @{ Required = @('Available', 'Read', 'Write', 'Remove', 'List'); Allowed = @('Available', 'Read', 'Write', 'Remove', 'List') }
        Exporter        = @{ Required = @('Format', 'Export'); Allowed = @('Format', 'Description', 'Export') }
    }
    $shape = $shapes[$Kind]
    foreach ($key in $Adapter.Keys) {
        if ($key -isnot [string] -or $key -cnotin $shape.Allowed) {
            throw "Unknown field '$key' for PlatformAdapters kind '$Kind'."
        }
    }
    foreach ($req in $shape.Required) {
        if (-not $Adapter.Contains($req)) {
            throw "PlatformAdapters kind '$Kind' requires '$req'."
        }
    }
    $copy = @{}
    $operations = [Collections.Generic.List[string]]::new()
    foreach ($key in $Adapter.Keys) {
        $val = $Adapter[$key]
        if ($key -cin @('Format', 'Description')) {
            if ($val -isnot [string] -or ($key -ceq 'Format' -and -not $val.Trim())) {
                throw "PlatformAdapters '$Kind' field '$key' requires a string."
            }
            $copy[$key] = $val
        }
        else {
            if ($val -isnot [scriptblock]) {
                throw "PlatformAdapters '$Kind' operation '$key' requires a scriptblock."
            }
            $copy[$key] = $val
            $operations.Add($key)
        }
    }
    @{
        Category    = 'PlatformAdapters'
        Key         = "$Kind/$Name"
        Kind        = $Kind
        Name        = $Name
        Extension   = $Extension
        Order       = $Order
        Adapter     = $copy
        Operations  = [string[]]@($operations | Sort-Object)
        Format      = $copy.ContainsKey('Format') ? $copy['Format'] : ''
        Description = $copy.ContainsKey('Description') ? $copy['Description'] : ''
        Handler     = $null
    }
}

function Get-EnginePlatformAdapter {
    [CmdletBinding()]
    param($Store, [string]$Kind, [string]$Name = '')
    if ($Kind -and $Kind -cnotin $script:PlatformAdapterKinds) {
        throw "Unknown PlatformAdapters kind '$Kind'."
    }
    if ($Name) {
        if (-not $Kind) {
            throw 'PlatformAdapters kind is required.'
        }
        $key = "$Kind/$Name"
        if (-not $Store.Points.PlatformAdapters.ContainsKey($key)) {
            return $null
        }
        $entry = $Store.Points.PlatformAdapters[$key]
        if ($Store.Config.Extensions.Disabled -contains $entry.Extension) {
            return $null
        }
        return New-HarnessFrozen ([pscustomobject]@{
                Kind        = $entry.Kind
                Name        = $entry.Name
                Extension   = $entry.Extension
                Order       = $entry.Order
                Operations  = [string[]]$entry.Operations
                Format      = $entry.Format
                Description = $entry.Description
            })
    }
    $items = @($Store.Points.PlatformAdapters.Values | Where-Object {
            ($Store.Config.Extensions.Disabled -notcontains $_.Extension) -and (-not $Kind -or $_.Kind -ceq $Kind)
        } | Sort-Object Order, Kind, Name | ForEach-Object {
            New-HarnessFrozen ([pscustomobject]@{
                    Kind        = $_.Kind
                    Name        = $_.Name
                    Extension   = $_.Extension
                    Order       = $_.Order
                    Operations  = [string[]]$_.Operations
                    Format      = $_.Format
                    Description = $_.Description
                })
        })
    return , $items
}

function Invoke-EnginePlatformAdapter {
    [CmdletBinding()]
    param($Store, [string]$Kind, [string]$Name, [string]$Operation, [object[]]$Arguments = @())
    Assert-EngineHostActive $Store
    if ($Kind -cnotin $script:PlatformAdapterKinds) {
        throw "Unknown PlatformAdapters kind '$Kind'."
    }
    $key = "$Kind/$Name"
    if (-not $Store.Points.PlatformAdapters.ContainsKey($key)) {
        return $null
    }
    $entry = $Store.Points.PlatformAdapters[$key]
    if ($Store.Config.Extensions.Disabled -contains $entry.Extension -or -not $entry.Adapter.ContainsKey($Operation) -or $entry.Adapter[$Operation] -isnot [scriptblock]) {
        return $null
    }
    $point = @{
        Category  = 'PlatformAdapters'
        Name      = "$Kind/$Name/$Operation"
        Extension = $entry.Extension
        Handler   = $entry.Adapter[$Operation]
    }
    Invoke-EnginePoint -Store $Store -Entry $point -Arguments $Arguments
}
