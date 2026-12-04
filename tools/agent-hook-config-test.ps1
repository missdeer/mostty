$ErrorActionPreference = 'Stop'
$generator = Join-Path (Split-Path $PSScriptRoot -Parent) 'resources/mostty/Get-MosttyHookConfig.ps1'
foreach ($agent in 'claude','codex','gemini','antigravity') {
    foreach ($platform in 'windows','macos') {
        $config = & $generator -Agent $agent -Executable 'C:/Program Files/Mostty/Mostty.exe' -Platform $platform | ConvertFrom-Json -AsHashtable
        $events = if ($agent -eq 'antigravity') { $config['mostty-status'] } else { $config.hooks }
        if (!$events.SessionStart) { throw 'Every integration must establish session ownership before reporting work' }
        foreach ($event in $events.Keys) {
            $handlers = if ($agent -eq 'antigravity' -and $event -notin 'PreToolUse','PostToolUse') { $events[$event] } else { $events[$event][0].hooks }
            foreach ($handler in $handlers) {
                if ($handler.type -ne 'command' -or $handler.timeout -ne 3 -or !$handler.command.Contains($agent)) { throw 'Invalid hook command or timeout' }
                if ($handler.Contains('async')) { throw 'Lifecycle reports must preserve synchronous ordering' }
                if ($platform -eq 'windows' -and !$handler.command.Contains('Invoke-MosttyAgentHook.ps1')) { throw 'Windows hooks require explicit stdin forwarding' }
            }
        }
        Write-Output "PASS: $agent $platform hook configuration"
    }
}
