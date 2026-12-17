@{
    Name              = 'web-fetch'
    Version           = '1.0.0'
    HarnessApiVersion = '1.0'
    EntryPoint        = 'entry.ps1'
    Requires          = @('agent')
    Capabilities      = @('AgentRuntime')
    Description       = 'Built-in bounded public HTTP/HTTPS web_fetch tool with SSRF protection, optional domain allowlist and proxy'
}
