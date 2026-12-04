param(
    [Parameter(Mandatory)][ValidateSet('claude','codex','gemini','antigravity')][string]$Agent,
    [Parameter(Mandatory)][string]$Executable,
    [ValidateSet('windows','macos')][string]$Platform = 'windows'
)
$ErrorActionPreference = 'Stop'
if ($Platform -eq 'windows') {
    $script = Join-Path $PSScriptRoot 'Invoke-MosttyAgentHook.ps1'
    if ($script -match '["$`%\r\n]' -or $Executable -match '["$`%\r\n]') { throw 'Use paths without shell expansion characters (quotes, dollar, backtick, percent, newline)' }
    $command = 'pwsh -NoProfile -File "{0}" -Agent {1} -Executable "{2}"' -f $script, $Agent, $Executable
} else {
    if ($Executable.Contains("'")) { throw 'Use a Mostty executable path without apostrophes for shell hooks' }
    $command = "'$Executable' agent hook $Agent"
}
$events = switch ($Agent) {
    'claude' { 'SessionStart','UserPromptSubmit','PreToolUse','PermissionRequest','PostToolUse','Stop','SessionEnd','StopFailure','Notification' }
    'codex' { 'SessionStart','UserPromptSubmit','PreToolUse','PermissionRequest','PostToolUse','Stop','SessionEnd','Interrupt' }
    'gemini' { 'SessionStart','BeforeAgent','BeforeTool','AfterTool','AfterAgent','SessionEnd','Notification' }
    'antigravity' { 'SessionStart','PreInvocation','PreToolUse','PostToolUse','Stop' }
}
$hooks = [ordered]@{}
foreach ($event in $events) {
    $handler = [ordered]@{type='command';command=$command;timeout=3}
    if ($Agent -eq 'claude' -and $Platform -eq 'windows') { $handler.shell = 'powershell' }
    if ($Agent -eq 'antigravity' -and $event -notin @('PreToolUse','PostToolUse')) {
        $hooks[$event] = @($handler)
    } else {
        $group = [ordered]@{hooks=@($handler)}
        if ($event -eq 'Notification') {
            $group.matcher = if ($Agent -eq 'gemini') { 'ToolPermission' } else { 'permission_prompt|elicitation_dialog' }
        }
        $hooks[$event] = @($group)
    }
}
$config = if ($Agent -eq 'antigravity') { @{ 'mostty-status' = $hooks } } else { @{hooks=$hooks} }
$config | ConvertTo-Json -Depth 8
