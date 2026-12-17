@{
    Model                    = 'gpt-6-luna'
    ContextWindowTokens      = 1050000
    MaxOutputTokens          = 65536
    Temperature              = 0.2
    MergeSystemMessages      = $true
    # Prefer the higher observed completion rate; callers may explicitly select Agent.StepReasoning=low.
    ReasoningEffort          = 'medium'
    'Agent.MaxSteps'         = 256
    'Agent.MaxRunSeconds'    = 3600
    'Agent.MaxToolCalls'     = 1024
    'Agent.MaxTotalTokens'   = 10000000
    # OpenRouter doubles the price of a request above 272k prompt tokens.
    'Agent.InputTokenBudget' = 272000
    'Agent.MaxReadBytes'     = 46080
    # Cached input costs a tenth of uncached, so keeping the prefix stable beats compacting early.
    'Agent.CompactTokens'    = 181000
    FenceLanguages           = @('powershell', 'pwsh', 'ps1')
    PromptAddendum           = ''
    Presentation             = ''
}
