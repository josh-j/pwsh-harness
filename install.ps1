#Requires -Version 7.6
<#
.SYNOPSIS
Install this release for CurrentUser or AllUsers without changing profiles or PATH.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Destination,
    [ValidateSet('CurrentUser', 'AllUsers')][string]$Scope = 'CurrentUser',
    [switch]$Uninstall,
    [switch]$CleanOldVersions
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
function Get-HarnessModuleRoot {
    [CmdletBinding()]
    param([ValidateSet('CurrentUser', 'AllUsers')][string]$InstallScope = 'CurrentUser')
    if ($InstallScope -ceq 'AllUsers') {
        if ($IsWindows) {
            return (Join-Path $env:ProgramFiles 'PowerShell/Modules')
        }
        return '/usr/local/share/powershell/Modules'
    }
    if ($IsWindows) {
        Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PowerShell/Modules'
    }
    else {
        $data = if ($env:XDG_DATA_HOME) {
            $env:XDG_DATA_HOME
        }
        else {
            Join-Path $HOME '.local/share'
        }
        Join-Path $data 'powershell/Modules'
    }
}
function Assert-HarnessInstallPathSafe {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path)
    for ($current = $full; $current; $current = [IO.Path]::GetDirectoryName($current)) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.LinkTarget) {
                throw "Destination path cannot contain symbolic links or junctions: $current"
            }
        }
    }
}
function Move-HarnessDirectoryWithRetry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$TargetPath,
        [ValidateRange(1, 12)][int]$MaxAttempts = 6,
        [bool]$Windows = $IsWindows
    )
    for ($attempt = 1; ; $attempt++) {
        try {
            [IO.Directory]::Move($SourcePath, $TargetPath)
            return
        }
        catch [IO.IOException], [UnauthorizedAccessException] {
            if (-not $Windows -or $attempt -ge $MaxAttempts -or ($_.Exception.HResult -band 0xFFFF) -notin @(5, 32, 33, 1175)) {
                throw
            }
            [Threading.Thread]::Sleep(50 * [Math]::Pow(2, $attempt - 1))
        }
    }
}
function Test-HarnessInstalledModule {
    param([string]$ManifestPath)
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = Join-Path $PSHOME $(if ($IsWindows) {
            'pwsh.exe' 
        }
        else {
            'pwsh' 
        })
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $encodedPath = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($ManifestPath))
    $command = @'
$ErrorActionPreference = 'Stop'
$p = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PATH__'))
$m = Import-Module -Name $p -PassThru -ErrorAction Stop
if (-not $m -or (Get-Alias pwsh-harness -ErrorAction Stop).Definition -ne 'Start-PwshHarness') {
    throw 'Module or command export could not be verified.'
}
'@
    $command = $command.Replace('__PATH__', $encodedPath)
    foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand',
            [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command)))) {
        $start.ArgumentList.Add($argument)
    }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    try {
        $null = $process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(60000)) {
            $process.Kill($true)
            throw 'Installed module import check timed out after 60 seconds.'
        }
        $null = $stdout.GetAwaiter().GetResult()
        $details = $stderr.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) {
            throw "Installed module import check failed: $details"
        }
    }
    finally {
        $process.Dispose()
    }
}
$temporary = $null
$backup = $null
$target = $null
$swapped = $false
try {
    $source = Join-Path $PSScriptRoot 'src/PwshHarness'
    if (-not (Test-Path -LiteralPath $source)) {
        $source = Join-Path $PSScriptRoot 'PwshHarness'
    }
    $checkout = Test-Path -LiteralPath (Join-Path $source 'PwshHarness.psd1')
    if (-not $checkout) {
        $versions = @(Get-ChildItem -LiteralPath $source -Directory | Where-Object {
                Test-Path -LiteralPath (Join-Path $_.FullName 'PwshHarness.psd1')
            })
        if ($versions.Count -ne 1) {
            throw 'Release package must contain exactly one PwshHarness module version.'
        }
        $source = $versions[0].FullName
    }
    $manifest = Import-PowerShellDataFile -LiteralPath (Join-Path $source 'PwshHarness.psd1')
    $version = ([version]$manifest.ModuleVersion).ToString()
    if (-not $Destination) {
        $Destination = Get-HarnessModuleRoot -InstallScope $Scope
    }
    $resolvedDestination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
    Assert-HarnessInstallPathSafe -Path $resolvedDestination
    if ([IO.File]::Exists($resolvedDestination)) {
        throw 'Destination must be a directory, not a file.'
    }
    $moduleRoot = Join-Path $resolvedDestination 'PwshHarness'
    Assert-HarnessInstallPathSafe -Path $moduleRoot
    $target = Join-Path $moduleRoot $version
    Assert-HarnessInstallPathSafe -Path $target
    $relative = [IO.Path]::GetRelativePath($source, $target)
    if (-not [IO.Path]::IsPathRooted($relative) -and $relative -notmatch '^\.\.([/\\]|$)') {
        throw 'Destination must be outside the source module directory.'
    }
    if ($Uninstall) {
        if (Test-Path -LiteralPath $target) {
            if ($PSCmdlet.ShouldProcess($target, "Uninstall PwshHarness $version")) {
                Remove-Item -LiteralPath $target -Recurse -Force
                if ([IO.Directory]::Exists($moduleRoot) -and -not @(Get-ChildItem -LiteralPath $moduleRoot -Force).Count) {
                    Remove-Item -LiteralPath $moduleRoot -Force
                }
            }
        }
        return
    }
    if (-not $PSCmdlet.ShouldProcess($target, "Install PwshHarness $version")) {
        return
    }
    $null = [IO.Directory]::CreateDirectory($moduleRoot)
    $id = [guid]::NewGuid().ToString('N')
    $temporary = Join-Path $moduleRoot ".$version-$id.tmp"
    $backup = Join-Path $moduleRoot ".$version-$id.bak"
    $null = [IO.Directory]::CreateDirectory($temporary)
    foreach ($entry in Get-ChildItem -LiteralPath $source -Force) {
        Copy-Item -LiteralPath $entry.FullName -Destination $temporary -Recurse -Force
    }
    if ($checkout) {
        foreach ($name in @('bench', 'docs')) {
            $resource = Join-Path $PSScriptRoot $name
            if (Test-Path -LiteralPath $resource) {
                Copy-Item -LiteralPath $resource -Destination (Join-Path $temporary $name) -Recurse -Force
            }
        }
        $null = [IO.Directory]::CreateDirectory((Join-Path $temporary 'tools'))
        foreach ($name in @('Export-HarnessCommandCatalog.ps1', 'Invoke-HarnessBenchmark.ps1')) {
            $tool = Join-Path $PSScriptRoot "tools/$name"
            if (Test-Path -LiteralPath $tool) {
                Copy-Item -LiteralPath $tool -Destination (Join-Path $temporary 'tools') -Force
            }
        }
        foreach ($name in @('README.md', 'LICENSE')) {
            $resource = Join-Path $PSScriptRoot $name
            if (Test-Path -LiteralPath $resource) {
                Copy-Item -LiteralPath $resource -Destination $temporary -Force
            }
        }
    }
    if ($IsWindows) {
        # A downloaded release carries the internet zone mark, which RemoteSigned refuses to import.
        Get-ChildItem -LiteralPath $temporary -Recurse -File -Force | Unblock-File
    }
    # Verify staging before touching the installed version, then verify the final path.
    Test-HarnessInstalledModule (Join-Path $temporary 'PwshHarness.psd1')
    if (Test-Path -LiteralPath $target) {
        Move-HarnessDirectoryWithRetry -SourcePath $target -TargetPath $backup
    }
    Move-HarnessDirectoryWithRetry -SourcePath $temporary -TargetPath $target
    $swapped = $true
    Test-HarnessInstalledModule (Join-Path $target 'PwshHarness.psd1')
    if (Test-Path -LiteralPath $backup) {
        Remove-Item -LiteralPath $backup -Recurse -Force
    }
    if ($CleanOldVersions) {
        foreach ($entry in @(Get-ChildItem -LiteralPath $moduleRoot -Directory -Force)) {
            $parsed = $null
            if ($entry.FullName -ne $target -and [version]::TryParse($entry.Name, [ref]$parsed) -and
                -not (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $entry.LinkTarget)) {
                if ($PSCmdlet.ShouldProcess($entry.FullName, "Remove old PwshHarness version $($entry.Name)")) {
                    Remove-Item -LiteralPath $entry.FullName -Recurse -Force
                }
            }
        }
    }
    Write-Output "Installed PwshHarness $version at $target"
    Write-Output 'Open a new PowerShell process before launching; an already loaded module keeps its previous code.'
    Write-Output 'pwsh-harness -BaseUrl https://gw.example -Model gemini-3.8-flash'
    Write-Output 'Set-PwshHarnessConfig -BaseUrl https://gw.example -Model gemini-3.8-flash'
}
catch {
    if ($swapped -and (Test-Path -LiteralPath $target)) {
        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction Continue
    }
    if ($backup -and (Test-Path -LiteralPath $backup)) {
        Move-HarnessDirectoryWithRetry -SourcePath $backup -TargetPath $target
    }
    Write-Error "PwshHarness installation failed: $($_.Exception.Message)" -ErrorAction Continue
    exit 1
}
finally {
    if ($temporary -and (Test-Path -LiteralPath $temporary)) {
        Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction Continue
    }
}
