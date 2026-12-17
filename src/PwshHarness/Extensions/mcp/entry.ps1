#Requires -Version 7.6
foreach ($block in Get-HarnessScriptBlock -Path @('McpServers', 'McpClient').ForEach({ Join-Path $PSScriptRoot "$_.ps1" })) {
    . $block
}
{
    param($Harness)
    $script:Harness = $Harness
    $script:McpGrants = $null
    $script:McpProcesses = @{}
    $script:McpRestarts = @{}
    # Mcp.Servers is per-user config: name -> { Command, Args, Env (child name -> harness variable NAME), Cwd }. Values are checked at use.
    $Harness.Settings.Declare('Mcp.Servers', [hashtable], @{})
    $Harness.Settings.Declare('Mcp.ToolTimeoutSeconds', [int], 120, { param($v) $v -ge 1 -and $v -le 86400 })
    $Harness.Settings.Declare('Mcp.StartTimeoutSeconds', [int], 30, { param($v) $v -ge 1 -and $v -le 600 })
    # The engine asks this source for tools at each agent run start; it offers only granted servers' tools.
    $Harness.Services.Add('agent.tool-source.mcp', ${function:Get-McpAgentTool})
    $Harness.Commands.Add('mcp', ${function:Invoke-McpCommand}, 'List MCP servers with source, grant, process and tools; /mcp trust|revoke|restart <server>, /mcp auto <server> <tool>.', '/mcp [trust|revoke|restart <server> | auto <server> <tool>]')
    # Host dispose and unload remove this module: its owned server processes stop with it.
    Import-Module -ModuleInfo $ExecutionContext.SessionState.Module -Scope Local -Function @() -Cmdlet @() -Alias @()
    $ExecutionContext.SessionState.Module.OnRemove = { Stop-McpServer -All }
}
