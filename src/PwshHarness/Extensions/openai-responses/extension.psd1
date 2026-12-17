@{
    Name              = 'openai-responses'
    Version           = '1.0.0'
    HarnessApiVersion = '1.0'
    EntryPoint        = 'entry.ps1'
    Requires          = @('openai-compatible')
    Description       = 'Native OpenAI Responses API coding transport.'
    Capabilities      = @('Credentials')
    CredentialOrigins = @('https://api.openai.com')
}
