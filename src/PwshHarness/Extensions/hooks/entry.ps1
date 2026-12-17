foreach ($block in Get-HarnessScriptBlock -Path @(Join-Path $PSScriptRoot 'Hooks.ps1')) {
    . $block
}
{
    param($Harness)
    $script:Harness = $Harness
    # Inert until the user configures a hook; project hooks also need /hooks trust.
    $Harness.Settings.Declare('Hooks', [hashtable], @{}, { param($v) $reason = Test-HooksDefinition $v; $reason ? $reason : $true })
    $Harness.ContextSources.Add('Hooks', { param($request) Get-HooksContext $request }, 5)
    $Harness.RunPolicies.Add('hooks', { param($Moment, $View) Invoke-HooksPolicy $Moment $View }, 300, 'User-configured PreToolUse, PostToolUse and Stop hooks.')
    $Harness.Commands.Add('hooks', ${function:Invoke-HooksCommand}, 'List hooks and project hook grants; /hooks trust <sha256> runs this project''s .agents/hooks.json, /hooks revoke stops it.', '/hooks [trust <sha256>|revoke]')
}
