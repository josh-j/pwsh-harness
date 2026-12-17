#Requires -Version 7.6
function Test-HarnessCredentialWindows {
    [CmdletBinding()]
    param()
    $IsWindows
}
function Clear-HarnessCredentialError {
    [CmdletBinding()]
    param([object[]]$Before)
    for ($i = $global:Error.Count - 1; $i -ge 0; $i--) {
        $record = $global:Error[$i]
        if (-not @($Before | Where-Object { [object]::ReferenceEquals($_, $record) }).Count) {
            $global:Error.RemoveAt($i)
        }
    }
}
function Get-HarnessCredentialIdentity {
    [CmdletBinding()]
    param()
    [Security.Principal.WindowsIdentity]::GetCurrent().User
}
function Set-HarnessCredentialAcl {
    [CmdletBinding()]
    param([string]$Path)
    Protect-HarnessPrivateItem ([IO.FileInfo]::new($Path))
}
function Test-HarnessCredentialAcl {
    [CmdletBinding()]
    param([string]$Path)
    $identity = Get-HarnessCredentialIdentity
    $acl = [IO.FileSystemAclExtensions]::GetAccessControl([IO.FileInfo]::new($Path))
    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    $acl.AreAccessRulesProtected -and $acl.GetOwner([Security.Principal.SecurityIdentifier]).Equals($identity) -and
    $rules.Count -eq 1 -and $rules[0].IdentityReference.Equals($identity) -and
    $rules[0].AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
    $rules[0].FileSystemRights -eq [Security.AccessControl.FileSystemRights]::FullControl
}
$script:HarnessCredentialUnixUid = $null
function Get-HarnessCredentialUnixUid {
    [CmdletBinding()]
    param()
    if ($null -ne $script:HarnessCredentialUnixUid) {
        return $script:HarnessCredentialUnixUid
    }
    $uid = $null
    if ([IO.File]::Exists('/proc/self/status')) {
        $match = [regex]::Match([IO.File]::ReadAllText('/proc/self/status'), '(?m)^Uid:\s+\d+\s+(?<euid>\d+)\b')
        $parsed = 0L
        if ($match.Success -and [long]::TryParse($match.Groups['euid'].Value, [ref]$parsed)) {
            $uid = $parsed
        }
    }
    if ($null -eq $uid) {
        $idCommand = Get-Command -Name id -CommandType Application -ErrorAction Ignore | Select-Object -First 1
        if ($idCommand) {
            $raw = (& $idCommand.Source -u 2>$null | Out-String).Trim()
            $parsed = 0L
            if ($LASTEXITCODE -eq 0 -and [long]::TryParse($raw, [ref]$parsed)) {
                $uid = $parsed
            }
        }
    }
    $script:HarnessCredentialUnixUid = $uid
    $uid
}
function Test-HarnessCredentialOwnerMatch {
    [CmdletBinding()]
    param([Nullable[long]]$FileUid, [Nullable[long]]$CurrentUid, [string]$FileUser, [string]$CurrentUser)
    if ($null -ne $FileUid -and $null -ne $CurrentUid) {
        return ($FileUid -eq $CurrentUid)
    }
    if (-not $FileUser -or -not $CurrentUser) {
        return $false
    }
    if ($FileUser -ceq $CurrentUser) {
        return $true
    }
    if ($FileUser.Contains('\') -or $FileUser.Contains('@') -or $CurrentUser.Contains('\') -or $CurrentUser.Contains('@')) {
        $ownerLeaf = ($FileUser -replace '^.*\\', '') -replace '@.*$', ''
        $currentLeaf = ($CurrentUser -replace '^.*\\', '') -replace '@.*$', ''
        return ([bool]$ownerLeaf -and ($ownerLeaf -ceq $currentLeaf))
    }
    $false
}
function Test-HarnessCredentialOwner {
    [CmdletBinding()]
    param([string]$Path)
    # Prefer numeric UID comparison from UnixStat so container UIDs without /etc/passwd entries
    # and domain-qualified accounts (DOMAIN\user, user@realm) still verify exact owner identity.
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    $stat = $item.PSObject.Properties['UnixStat'] ? $item.UnixStat : $null
    $fileUid = if ($stat -and $null -ne $stat.PSObject.Properties['UserId'] -and $null -ne $stat.UserId) {
        [long]$stat.UserId
    }
    else {
        $null
    }
    $currentUid = Get-HarnessCredentialUnixUid
    Test-HarnessCredentialOwnerMatch -FileUid $fileUid -CurrentUid $currentUid -FileUser ([string]$item.User) -CurrentUser ([string][Environment]::UserName)
}
function Protect-HarnessSavedKey {
    [CmdletBinding()]
    param([Security.SecureString]$Key)
    $before = @($global:Error)
    try {
        ConvertFrom-SecureString -SecureString $Key -ErrorAction Stop
    }
    catch {
        Clear-HarnessCredentialError $before; throw (Get-HarnessDpapiUnavailableMessage)
    }
}
function Unprotect-HarnessSavedKey {
    [CmdletBinding()]
    param([string]$Value)
    $before = @($global:Error)
    try {
        ConvertTo-SecureString -String $Value -ErrorAction Stop
    }
    catch {
        Clear-HarnessCredentialError $before; throw (Get-HarnessDpapiUnavailableMessage)
    }
}
function Get-HarnessDpapiUnavailableMessage {
    [CmdletBinding()]
    param()
    'Windows DPAPI credential protection is unavailable for this logon. Use OPENAI_API_KEY, -ApiKey per session, or SecretManagement SecretName. Saving or reading a Windows credential requires DPAPI and a loaded user profile.'
}
function Initialize-HarnessCredentialDirectory {
    [CmdletBinding()]
    param([string]$Directory)
    if (-not [IO.Directory]::Exists($Directory)) {
        if (Test-HarnessCredentialWindows) {
            Protect-HarnessPrivateItem ([IO.Directory]::CreateDirectory($Directory))
        }
        else {
            $null = [IO.Directory]::CreateDirectory($Directory, [IO.UnixFileMode]448)
        }
    }
}
function Assert-HarnessCredentialFileAccess {
    [CmdletBinding()]
    param([string]$Path)
    $attributes = [IO.File]::GetAttributes($Path)
    if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'The credential file must be a regular file, not a link. Remove it and save the credential again.'
    }
    if (Test-HarnessCredentialWindows) {
        if (-not (Test-HarnessCredentialAcl $Path)) {
            throw 'The credential file needs a protected current-user-only ACL. Remove it and save the credential again.'
        }
    }
    elseif (-not (Test-HarnessCredentialOwner $Path) -or ([IO.File]::GetUnixFileMode($Path) -band [IO.UnixFileMode]63)) {
        throw 'The credential file must be owned by the current user with private permissions; run chmod 600 on credentials.json (and restore ownership if needed).'
    }
}
function Test-HarnessCredentialFileExist {
    [CmdletBinding()]
    param([string]$Path)
    try {
        $null = [IO.File]::GetAttributes($Path); return $true
    }
    catch [IO.FileNotFoundException] {
        return $false
    }
    catch [IO.DirectoryNotFoundException] {
        return $false
    }
    catch {
        throw 'Cannot inspect credentials.json. Restore current-user ownership and permissions (chmod 600 on Linux/macOS).'
    }
}
function Read-HarnessCredentialEntry {
    [CmdletBinding()]
    param([string]$Path)
    if (-not (Test-HarnessCredentialFileExist $Path)) {
        return
    }
    try {
        Assert-HarnessCredentialFileAccess $Path
    }
    catch {
        # Permission errors are deliberately free of file contents.
        if ($_.Exception.Message -match '^The credential file') {
            throw $_.Exception.Message
        }
        throw 'Cannot inspect credentials.json. Restore current-user ownership and permissions (chmod 600 on Linux/macOS).'
    }
    $before = @($global:Error)
    $text = $null
    $document = $null
    try {
        $text = Invoke-HarnessFileRetry -Operation { [IO.File]::ReadAllText($Path) } -BeforeRetry {
            Assert-HarnessCredentialFileAccess $Path
        }
        $jsonOptions = [Text.Json.JsonDocumentOptions]::new()
        $jsonOptions.MaxDepth = 8
        $document = [Text.Json.JsonDocument]::Parse($text, $jsonOptions)
        $data = $text | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($data -isnot [hashtable] -or $data.Count -ne 1 -or -not $data.ContainsKey('Entries') -or $data.Entries -isnot [array]) {
            throw 'Invalid credential store schema.'
        }
        $origins = @{}
        foreach ($entry in $data.Entries) {
            if ($entry -isnot [hashtable] -or $entry.Count -ne 4 -or
                -not $entry.ContainsKey('Origin') -or -not $entry.ContainsKey('Provider') -or
                -not $entry.ContainsKey('Protection') -or -not $entry.ContainsKey('Value') -or
                @($entry.Values | Where-Object { $_ -isnot [string] -or -not $_ }).Count -or
                $entry.Origin -cne (Get-HarnessCredentialOrigin $entry.Origin) -or $origins.ContainsKey($entry.Origin) -or
                $entry.Protection -notin @('DPAPI-CurrentUser', 'FilePermissions')) {
                throw 'Invalid credential store entry.'
            }
            $origins[$entry.Origin] = $true
        }
        $data.Entries
    }
    catch {
        Clear-HarnessCredentialError $before
        throw 'Cannot read credentials.json: it is corrupt or unreadable. Restore a valid private file or use Remove-PwshHarnessCredential -All and save again.'
    }
    finally {
        if ($document) {
            $document.Dispose()
        }; $text = $null
    }
}
function Move-HarnessCredentialFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Temporary', Justification = 'Used inside the retried scriptblock.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Path', Justification = 'Used inside the retried scriptblock.')]
    [CmdletBinding()]
    param([string]$Temporary, [string]$Path)
    Invoke-HarnessFileRetry { [IO.File]::Move($Temporary, $Path, $true) }
}
function Write-HarnessCredentialEntry {
    [CmdletBinding()]
    param([string]$Path, [object[]]$Entries)
    $directory = [IO.Path]::GetDirectoryName($Path)
    Initialize-HarnessCredentialDirectory $directory
    $temporary = Join-Path $directory ('.credentials-' + [guid]::NewGuid().ToString('N') + '.tmp')
    $stream = $null
    $before = @($global:Error)
    try {
        $options = [IO.FileStreamOptions]::new()
        $options.Mode = [IO.FileMode]::CreateNew
        $options.Access = [IO.FileAccess]::Write
        $options.Share = [IO.FileShare]::None
        if (-not (Test-HarnessCredentialWindows)) {
            $options.UnixCreateMode = [IO.UnixFileMode]384
        }
        $stream = [IO.FileStream]::new($temporary, $options)
        if (Test-HarnessCredentialWindows) {
            Set-HarnessCredentialAcl $temporary
        }
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes((@{ Entries = @($Entries) } | ConvertTo-Json -Depth 8))
        $stream.Write($bytes)
        $stream.Flush($true)
        $stream.Dispose()
        $stream = $null
        Move-HarnessCredentialFile $temporary $Path
    }
    catch {
        Clear-HarnessCredentialError $before; throw 'Cannot save credentials.json. Check current-user access and private permissions in the config directory.'
    }
    finally {
        if ($stream) {
            $stream.Dispose()
        }
        if ([IO.File]::Exists($temporary)) {
            [IO.File]::Delete($temporary)
        }
    }
}
function Get-HarnessSavedCredential {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingConvertToSecureStringWithPlainText', '', Justification = 'Unix credentials are explicitly stored as plaintext in a private 0600 file; wrap the validated value in SecureString for request-time use.')]
    [CmdletBinding()]
    param($Config, [string]$Path)
    $origin = Get-HarnessCredentialOrigin $Config.BaseUrl
    $entries = @(Read-HarnessCredentialEntry $Path)
    $entry = $entries | Where-Object { $_.Origin -ceq $origin -and $_.Provider -ieq $Config.Provider } | Select-Object -First 1
    if (-not $entry) {
        return $null
    }
    $before = @($global:Error)
    try {
        if (Test-HarnessCredentialWindows) {
            if ($entry.Protection -ne 'DPAPI-CurrentUser') {
                throw 'Wrong protection.'
            }
            Unprotect-HarnessSavedKey $entry.Value
        }
        else {
            if ($entry.Protection -ne 'FilePermissions') {
                throw 'Wrong protection.'
            }
            ConvertTo-SecureString -String $entry.Value -AsPlainText -Force
        }
    }
    catch {
        $dpapiUnavailable = $_.Exception.Message -eq (Get-HarnessDpapiUnavailableMessage)
        Clear-HarnessCredentialError $before
        if ($dpapiUnavailable) {
            throw (Get-HarnessDpapiUnavailableMessage)
        }
        throw 'Cannot unlock the saved credential for the current user. Remove it and save the credential again.'
    }
}
function Save-HarnessCredential {
    [CmdletBinding()]
    param($Config, [Security.SecureString]$Key, [string]$Path)
    $origin = Get-HarnessCredentialOrigin $Config.BaseUrl
    if (-not $Key -or -not $Key.Length) {
        return
    }
    $entries = @(Read-HarnessCredentialEntry $Path | Where-Object { $_.Origin -cne $origin })
    $value = $null
    $before = @($global:Error)
    try {
        if (Test-HarnessCredentialWindows) {
            $value = Protect-HarnessSavedKey $Key
            $protection = 'DPAPI-CurrentUser'
        }
        else {
            $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Key)
            try {
                $value = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
            }
            finally {
                [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
            }
            $protection = 'FilePermissions'
        }
        Write-HarnessCredentialEntry $Path @($entries + @{ Origin = $origin; Provider = $Config.Provider; Protection = $protection; Value = $value })
    }
    catch {
        $dpapiUnavailable = $_.Exception.Message -eq (Get-HarnessDpapiUnavailableMessage)
        Clear-HarnessCredentialError $before
        if ($dpapiUnavailable) {
            throw (Get-HarnessDpapiUnavailableMessage)
        }
        throw 'Cannot save the credential. Check credentials.json ownership, permissions and protection for the current user.'
    }
    finally {
        $value = $null; $entries = $null
    }
}
function Remove-HarnessSavedCredential {
    [CmdletBinding()]
    param($Config, [string]$Path, [bool]$All)
    if (-not (Test-HarnessCredentialFileExist $Path)) {
        return
    }
    if ($All) {
        Assert-HarnessCredentialFileAccess $Path
        [IO.File]::Delete($Path)
        return
    }
    $origin = Get-HarnessCredentialOrigin $Config.BaseUrl
    $entries = @(Read-HarnessCredentialEntry $Path | Where-Object { $_.Origin -cne $origin })
    if ($entries.Count) {
        Write-HarnessCredentialEntry $Path $entries
    }
    else {
        [IO.File]::Delete($Path)
    }
}
function New-HarnessCredentialStore {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'ConfigService', Justification = 'Kept for signature parity with its sibling constructors; removal is tracked in ROADMAP.')]
    [CmdletBinding()]
    param($ConfigService)
    $module = $ExecutionContext.SessionState.Module
    $store = [pscustomobject]@{}
    $store | Add-Member ScriptMethod Get {
        param($Config, [string]$Path)
        $file = Join-Path ([IO.Path]::GetDirectoryName($ConfigService.GetPath($Path))) 'credentials.json'
        & $module { param($c, $p) Get-HarnessSavedCredential $c $p } $Config $file
    }.GetNewClosure()
    $store | Add-Member ScriptMethod Save {
        param($Config, [Security.SecureString]$Key, [string]$Path)
        $file = Join-Path ([IO.Path]::GetDirectoryName($ConfigService.GetPath($Path))) 'credentials.json'
        & $module { param($c, $k, $p) Save-HarnessCredential -Config $c -Key $k -Path $p } $Config $Key $file
    }.GetNewClosure()
    $store | Add-Member ScriptMethod Remove {
        param($Config, [string]$Path, [bool]$All)
        $file = Join-Path ([IO.Path]::GetDirectoryName($ConfigService.GetPath($Path))) 'credentials.json'
        & $module { param($c, $p, $a) Remove-HarnessSavedCredential -Config $c -Path $p -All $a } $Config $file $All
    }.GetNewClosure()
    $store
}
