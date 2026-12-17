#Requires -Version 7.6
$script:CompletionCache = @{}
function Get-GitContextCompletionPath {
    # Read-only editor completion list: tracked and unignored files, minus secret files, links and .agentsignore matches. Never reads file contents; cached for a few seconds per root.
    [CmdletBinding()]
    param([string]$Root, [int]$Limit = 0, [long]$Now = [Environment]::TickCount64)
    if ($Limit -lt 1) {
        $Limit = 5000
    }
    $full = [IO.Path]::GetFullPath($Root)
    $cached = $script:CompletionCache[$full]
    if ($cached -and $Now - $cached.At -lt 3000) {
        return $cached.Paths
    }
    $paths = @()
    if ([IO.Directory]::Exists($full) -and -not (Get-GitContextRootReason $full) -and (Test-GitContextRepositoryCandidate $full $null)) {
        $top = Invoke-GitContextGit $full @('rev-parse', '--show-toplevel') -Request $null
        if ($top) {
            $top = [IO.Path]::GetFullPath($top)
            $listed = Invoke-GitContextGit $top @('ls-files', '--cached', '--others', '--exclude-standard', '-z') -Request $null -RawOutput
            $linked = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            foreach ($entry in (Invoke-GitContextGit $top @('ls-files', '--stage', '-z') -Request $null -RawOutput) -split "`0" | Where-Object { $_.StartsWith('120000 ') }) {
                $null = $linked.Add($entry.Substring($entry.IndexOf("`t") + 1))
            }
            $hidden = @(Get-GitContextAgentsIgnore $top | ForEach-Object { @{ Prefix = $_.TrimEnd('/') + '/'; Matcher = (New-HarnessContextPathPattern -Pattern $_ -Root $top) } })
            $paths = @($listed -split "`0" | Where-Object {
                    $_ -and -not $linked.Contains($_) -and
                    -not (Test-GitContextSecretPath $_) } |
                    Where-Object { $name = $_; -not @($hidden | Where-Object { $_.Matcher.IsMatch($name) -or $name.StartsWith($_.Prefix, [StringComparison]::Ordinal) }).Count } |
                    Sort-Object -Unique -CaseSensitive | Select-Object -First $Limit)
        }
    }
    $script:CompletionCache[$full] = @{ At = $Now; Paths = $paths }
    $paths
}
