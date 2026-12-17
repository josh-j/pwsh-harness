#Requires -Version 7.6
function Add-EngineHostMethod {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Store', Justification = 'Captured by GetNewClosure() script methods added to Endpoint.')]
    [CmdletBinding()]
    param($Store, $Endpoint, [hashtable]$Methods)
    foreach ($name in $Methods.Keys) {
        $handler = $Methods[$name]
        $Endpoint.PSObject.Methods.Add([Management.Automation.PSScriptMethod]::new($name, {
                    & $handler $Store @args
                }.GetNewClosure()))
    }
}
function Initialize-EngineHostExtension {
    [CmdletBinding()]
    param($Store, [string[]]$Paths)
    try {
        Import-EngineExtension $Store $Paths
        if (@($Paths).Count -and $Store.Config.ContainsKey('Extensions.Optional') -and @($Store.Config['Extensions.Optional']).Count) {
            Import-EngineOptionalExtension -Store $Store -Names @($Store.Config['Extensions.Optional'])
        }
    }
    catch {
        $failure = $_
        try {
            $Store.Host.Dispose()
        }
        catch {
            Write-Warning 'Partial host cleanup failed; preserving the original startup error.' -WarningAction Continue
        }
        throw $failure
    }
}
function Assert-EngineHostActive {
    [CmdletBinding()]
    param($Store)
    if ($Store.Disposed) {
        throw [ObjectDisposedException]::new('HarnessHost')
    }
}
function New-EngineSessionCancellation {
    [CmdletBinding()]
    param($Session, [Threading.CancellationToken]$Token)
    $scope = @{ Previous = $Session.Cancellation; Current = $Session.Cancellation; Linked = $null }
    try {
        if (-not $scope.Current) {
            $scope.Current = [Threading.CancellationTokenSource]::new()
        }
        $Session.Cancellation = $scope.Current
        $scope.Linked = [Threading.CancellationTokenSource]::CreateLinkedTokenSource($Token, $scope.Current.Token)
        $scope
    }
    catch {
        Close-EngineSessionCancellation $Session $scope
        throw
    }
}
function Close-EngineSessionCancellation {
    [CmdletBinding()]
    param($Session, $Scope)
    try {
        if ($Scope.Linked) {
            $Scope.Linked.Dispose()
        }
        if (-not $Scope.Previous -and $Scope.Current) {
            $Scope.Current.Dispose()
        }
    }
    finally {
        $Session.Cancellation = $Scope.Previous
    }
}
function Remove-EngineHost {
    [CmdletBinding()]
    param($Store)
    $api = $Store.Host
    if ($store.Disposed -or $store['Disposing']) {
        return
    }
    $store.Disposing = $true
    # Cancel active runs and non-agent sends while faults can still be recorded, before marking disposed.
    foreach ($entry in @($store.AgentStates)) {
        $session = $entry.Key
        $agentState = $entry.Value
        $session.Config.Autonomy = 'Approve'
        if ($agentState.Lease) {
            $lease = $agentState.Lease
            try {
                try {
                    $lease.Cancellation.Cancel()
                }
                catch {
                    Write-EngineFault -Store $Store -Extension '<host>' -Point 'AgentCancellation' -Failure 'A cancellation callback failed during host disposal.'
                }
                if ($agentState.Loop) {
                    try {
                        Update-EngineAgentTask -Store $Store -Loop $agentState.Loop -Mode Stop
                    }
                    catch {
                        Write-EngineFault -Store $Store -Extension '<host>' -Point 'AgentTaskCleanup' -Failure $_.Exception.Message
                    }
                }
            }
            finally {
                $lease.Cancellation.Dispose()
                $session.Cancellation = $lease.PreviousCancellation
                $session.Busy = $lease.PreviousBusy
            }
        }
        if ($session.Cancellation) {
            try {
                $session.Cancellation.Cancel()
            }
            catch {
                Write-EngineFault -Store $Store -Extension '<host>' -Point 'SessionCancellation' -Failure 'A cancellation callback failed during host disposal.'
            }
        }
    }
    $store.Disposed = $true
    if ($api) {
        $api.IsDisposed = $true
    }
    $store.AgentStates.Clear()
    $store.AgentTools = $null
    $store.Operations.Clear()
    $store.PendingOperations.Clear()
    if ($store['ExternalApprovals']) {
        $store.ExternalApprovals.Clear()
    }
    if ($store['CompactionArchives']) {
        $store.CompactionArchives.Clear()
    }
    $store.NativeContextPaths.Clear()
    $store.ConfigProfiles.Clear()
    if ($store.RateWindow) {
        $store.RateWindow.Entries.Clear()
        $store.RateWindow.Wait = $null
        $store.RateWindow = $null
    }
    $store.EnvironmentNames.Clear()
    $store.ReloadCheck = $null
    $store.ManifestReader = $null
    foreach ($entry in @($store.Loaded.Values)) {
        Remove-EngineModule $entry.Module
    }
    $store.Loaded.Clear()
    foreach ($point in $store.Points.Values) {
        $point.Clear()
    }
    foreach ($name in @('Known', 'FaultCounts', 'FaultSerials', 'Profiles', 'Calibrations', 'Parameters', 'Config', 'BaseSettings')) {
        $store[$name].Clear()
    }
    $store.SecretPatterns.Clear()
    if ($store['SecretPatternOrder']) {
        $store.SecretPatternOrder.Clear()
    }
    $store.CredentialOrigins.Clear()
    $store.Grants.Clear()
    $store.CredentialScope = $null
    $store['ActiveTiming'] = $null
    $store.Credentials.Clear()
    $store.CredentialPaths.Clear()
    $store.SavedCredentials = $null
    $store.Errors.Clear()
    $store.SelectedLanguage = ''
    $store.SelectedTarget = ''
    $store.Host = $null
}
function Initialize-EngineHostLifecycle {
    [CmdletBinding()]
    param($Store)
    $Store.Host.PSObject.Properties.Add([Management.Automation.PSNoteProperty]::new('Id', $Store.HostId))
    $Store.Host.PSObject.Properties.Add([Management.Automation.PSNoteProperty]::new('IsDisposed', $false))
    Add-EngineHostMethod -Store $Store -Endpoint $Store.Host -Methods @{ Dispose = ${function:Remove-EngineHost} }
    $loader = [pscustomobject]@{}
    Add-EngineHostMethod -Store $Store -Endpoint $loader -Methods @{
        Initialize   = ${function:Initialize-EngineHostExtension}
        Load         = ${function:Import-EngineExtension}
        LoadOptional = ${function:Import-EngineOptionalExtension}
        Unload       = ${function:Remove-EngineExtension}
        Reload       = ${function:Update-EngineExtension}
        Disable      = { param($Store, [string]$Name) Set-EngineExtensionDisabled -Store $Store -Name $Name -Disabled $true }
        Enable       = { param($Store, [string]$Name) Set-EngineExtensionDisabled -Store $Store -Name $Name -Disabled $false }
        Forget       = ${function:Clear-EngineExtensionRecord}
    }
    $Store.Host.PSObject.Properties.Add([Management.Automation.PSNoteProperty]::new('ExtensionLoader', $loader))
}
