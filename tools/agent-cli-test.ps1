param([string]$Executable = (Join-Path (Split-Path $PSScriptRoot -Parent) 'tmp/agent-build/bin/Mostty.exe'))
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$runRoot = Join-Path $root ('tmp/agent-cli-' + [Guid]::NewGuid().ToString('N'))
$profile = Join-Path $runRoot 'profile/Mostty'
$null = New-Item -ItemType Directory -Force -Path $profile
$pwsh = (Get-Command pwsh).Source
@('renderer = d3d11', 'confirm-close-surface = false', "launcher = test | `"$pwsh`" -NoLogo -NoProfile") |
    Set-Content -LiteralPath (Join-Path $profile 'config') -Encoding utf8
$apps = [Collections.Generic.List[Diagnostics.Process]]::new()
$control = Join-Path $root 'resources/mostty/Invoke-Mostty.ps1'
function Launch {
    $start = [Diagnostics.ProcessStartInfo]::new($Executable)
    $start.UseShellExecute = $false
    $start.WindowStyle = 'Hidden'
    $start.WorkingDirectory = $runRoot
    $start.Environment['LOCALAPPDATA'] = Split-Path $profile -Parent
    $start.Environment['APPDATA'] = Split-Path $profile -Parent
    $app = [Diagnostics.Process]::Start($start)
    $apps.Add($app)
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        if ($app.HasExited) { throw 'Test instance exited during startup' }
        try { $ready = (& $control -Executable $Executable -TargetProcess $app.Id -Request @{action='list'}).terminals.Count -gt 0 } catch { $ready = $false }
        if (!$ready) { Start-Sleep -Milliseconds 100 }
    } while (!$ready -and $watch.Elapsed.TotalSeconds -lt 20)
    if (!$ready) { throw 'Control did not become ready' }
    return $app
}
function Invoke-AgentCli([string[]]$Arguments, [switch]$Fail) {
    $start = [Diagnostics.ProcessStartInfo]::new($Executable)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($start)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit(15000)) { $process.Kill(); throw 'CLI timed out' }
        $output = $stdout.GetAwaiter().GetResult()
        $diagnostics = $stderr.GetAwaiter().GetResult()
        if ($Fail) {
            if ($process.ExitCode -eq 0) { throw "Expected failure: $Arguments" }
            return $output + $diagnostics
        }
        if ($process.ExitCode -ne 0) { throw "CLI failed: $Arguments $output $diagnostics" }
        return $output
    } finally { $process.Dispose() }
}
function Assert($Condition, [string]$Rule) {
    if (!$Condition) { throw $Rule }
    Write-Output "PASS: $Rule"
}
function Wait-For([scriptblock]$Condition) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        if (& $Condition) { return }
        Start-Sleep -Milliseconds 100
    } while ($watch.Elapsed.TotalSeconds -lt 15)
    if ($first) { Write-Host (Invoke-AgentCli @('pane','read',$first)) }
    throw 'Timed out waiting for terminal behavior'
}
try {
    $app = Launch
    $prefix = @('--target-process', [string]$app.Id)
    $panes = (Invoke-AgentCli ($prefix + @('pane','list')) | ConvertFrom-Json).items
    $first = $panes[0].id
    $firstTab = $panes[0].tab_id
    Wait-For { (Invoke-AgentCli @('pane','get',$first) | ConvertFrom-Json).terminal.at_prompt }
    $null = & $control -Executable $Executable -TargetProcess $app.Id -Request @{action='split';id=$first;direction='right'}
    $null = & $control -Executable $Executable -TargetProcess $app.Id -Request @{action='new_tab'}
    $tabs = (Invoke-AgentCli ($prefix + @('tab','list','--json')) | ConvertFrom-Json).items
    Assert ($tabs.Count -eq 2 -and @($tabs.id | Select-Object -Unique).Count -eq 2) 'Tabs have distinct IDs independent of their panes'
    $siblings = (Invoke-AgentCli ($prefix + @('pane','list','--tab',$firstTab)) | ConvertFrom-Json).items
    Assert ($siblings.Count -eq 2 -and !$siblings[0].tab_active) 'Pane listing filters by tab and includes hidden panes'
    $second = @($siblings | Where-Object id -ne $first)[0].id
    Wait-For { (Invoke-AgentCli @('pane','get',$second) | ConvertFrom-Json).terminal.at_prompt }
    $null = Invoke-AgentCli @('pane','run',$first,"Write-Output ('agent-' + '中文😀')")
    $null = Invoke-AgentCli @('pane','run',$second,"Write-Output ('other-' + 'pane')")
    Wait-For { (Invoke-AgentCli @('pane','read',$first)) -match '(?m)^agent-中文😀\r?$' }
    Wait-For { (Invoke-AgentCli @('pane','read',$second)) -match '(?m)^other-pane\r?$' }
    Assert ((Invoke-AgentCli @('pane','read',$second)) -notmatch '(?m)^agent-中文😀\r?$') 'Unicode output stays in the addressed hidden pane'
    $read = Invoke-AgentCli @('pane','read',$first,'--lines','2','--json') | ConvertFrom-Json
    Assert ($read.terminal.id -eq $first -and ($read.text -split "`n").Count -le 2) 'JSON read identifies its pane and honors the line limit'
    $file = Join-Path $runRoot "literal-'中文.txt"
    $quoted = $file.Replace("'", "''")
    $null = Invoke-AgentCli @('pane','send-text',$first,"[IO.File]::WriteAllText('$quoted', 'exact')")
    Start-Sleep -Milliseconds 300
    Assert (!(Test-Path -LiteralPath $file)) 'send-text does not implicitly submit the command'
    $null = Invoke-AgentCli @('pane','send-keys',$first,'enter')
    Wait-For { Test-Path -LiteralPath $file }
    Assert ([IO.File]::ReadAllText($file) -ceq 'exact') 'Enter submits the literal command with quotes and Unicode preserved'
    $agents = Invoke-AgentCli ($prefix + @('agent','list')) | ConvertFrom-Json
    Assert (@($agents.items | Where-Object state -eq 'unknown').Count -eq 3) 'Unhooked panes start unknown rather than being guessed idle'
    $envFile = Join-Path $runRoot 'pane-identity.txt'
    $null = Invoke-AgentCli @('pane','run',$first,"[IO.File]::WriteAllText('$envFile', `$env:MOSTTY_PANE_ID)")
    Wait-For { Test-Path -LiteralPath $envFile }
    Assert ([IO.File]::ReadAllText($envFile) -ceq $first) 'The child shell inherits its own stable pane ID'
    $quotedExe = $Executable.Replace("'", "''")
    $hookScript = (Join-Path $root 'resources/mostty/Invoke-MosttyAgentHook.ps1').Replace("'", "''")
    function Send-Hook([string]$Event, [string]$Agent = 'claude', [hashtable]$Payload) {
        if (!$Payload) { $Payload = @{hook_event_name=$Event;session_id='hook-test'} }
        $payloadJson = $Payload | ConvertTo-Json -Compress
        $null = Invoke-AgentCli @('pane','run',$first,"'$payloadJson' | & '$pwsh' -NoProfile -File '$hookScript' -Agent $Agent -Executable '$quotedExe' 2> '$runRoot/hook-error.txt'; Start-Sleep -Seconds 2")
    }
    function Agent-State {
        (Invoke-AgentCli ($prefix + @('agent','list')) | ConvertFrom-Json).items | Where-Object id -eq $first
    }
    Send-Hook 'SessionStart'
    Wait-For { (Agent-State).state -eq 'idle' }
    Send-Hook 'UserPromptSubmit'
    Wait-For { (Agent-State).state -eq 'working' }
    Send-Hook 'PermissionRequest'
    Wait-For { (Agent-State).state -eq 'blocked' }
    Send-Hook 'PostToolUse'
    Wait-For { (Agent-State).state -eq 'working' }
    Send-Hook 'Stop'
    Wait-For { (Agent-State).state -eq 'done' }
    Assert ((Agent-State).name -eq 'claude') 'Native hooks locate their pane and track work, permissions and completion'
    $watchStart = [Diagnostics.ProcessStartInfo]::new($Executable)
    $watchStart.UseShellExecute = $false
    $watchStart.CreateNoWindow = $true
    $watchStart.RedirectStandardOutput = $true
    $watchStart.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    foreach ($argument in ($prefix + @('agent','watch'))) { $watchStart.ArgumentList.Add($argument) }
    $watch = [Diagnostics.Process]::Start($watchStart)
    try {
        $snapshot = $watch.StandardOutput.ReadLineAsync()
        Assert ($snapshot.Wait(5000) -and ($snapshot.Result | ConvertFrom-Json).items.Count -eq 3) 'Watch begins with a complete state snapshot'
        $nextEvent = $watch.StandardOutput.ReadLineAsync()
        Send-Hook 'SessionEnd'
        Assert ($nextEvent.Wait(5000) -and ($nextEvent.Result | ConvertFrom-Json).removed) 'Watch delivers protocol record removals as NDJSON'
    } finally { if (!$watch.HasExited) { $watch.Kill(); $watch.WaitForExit() }; $watch.Dispose() }
    Send-Hook 'SessionStart' 'codex'
    Wait-For { (Agent-State).name -eq 'codex' }
    Send-Hook 'Stop' 'codex'
    Wait-For { (Agent-State).state -eq 'done' }
    Assert ((Agent-State).name -eq 'codex') 'Codex lifecycle payloads use the same hook entry point'
    foreach ($agentName in 'pi','omp','opencode') {
        Send-Hook 'SessionStart' $agentName
        Wait-For { (Agent-State).name -eq $agentName }
        Send-Hook 'Stop' $agentName
        Wait-For { (Agent-State).state -eq 'done' }
        Assert ((Agent-State).name -eq $agentName) "$agentName extension reports reach the pane state store"
    }
    Send-Hook 'SessionStart' 'gemini'
    Wait-For { (Agent-State).name -eq 'gemini' }
    Send-Hook 'BeforeAgent' 'gemini'
    Wait-For { (Agent-State).state -eq 'working' }
    Send-Hook 'Notification' 'gemini' @{hook_event_name='Notification';session_id='hook-test';notification_type='ToolPermission'}
    Wait-For { (Agent-State).state -eq 'blocked' }
    Send-Hook 'AfterAgent' 'gemini'
    Wait-For { (Agent-State).state -eq 'done' }
    Assert ((Agent-State).name -eq 'gemini') 'Gemini native events map permission waits and turn completion'
    Send-Hook '' 'antigravity' @{hookEventName='SessionStart';conversationId='agy-test'}
    Wait-For { (Agent-State).name -eq 'antigravity' }
    Send-Hook '' 'antigravity' @{hookEventName='Stop';conversationId='agy-test';fullyIdle=$false}
    Wait-For { (Agent-State).state -eq 'working' }
    Send-Hook '' 'antigravity' @{hookEventName='Stop';conversationId='agy-test';fullyIdle=$true}
    Wait-For { (Agent-State).state -eq 'done' }
    Assert ((Agent-State).name -eq 'antigravity') 'Antigravity completion waits for fullyIdle rather than a model invocation'
    $revision = (Invoke-AgentCli ($prefix + @('agent','list')) | ConvertFrom-Json).revision
    $null = & $control -Executable $Executable -TargetProcess $app.Id -Request @{action='close';id=$second}
    Wait-For { (Invoke-AgentCli ($prefix + @('agent','list')) | ConvertFrom-Json).items.Count -eq 2 }
    $closed = & $control -Executable $Executable -TargetProcess $app.Id -Request @{action='agent';agent=@{action='events';since=$revision}}
    Assert (@($closed.agent.events | Where-Object { $_.removed -and $_.agent.id -eq $second }).Count -eq 1) 'Closing a pane removes its state and publishes an exit event'
    $null = Launch
    $failure = Invoke-AgentCli @('pane','list') -Fail
    Assert ($failure.Contains('MultipleWindowsSpecifyTargetProcess')) 'Ambiguous discovery fails instead of selecting an arbitrary instance'
    Assert ((Invoke-AgentCli @('pane','get',$first) | ConvertFrom-Json).terminal.id -eq $first) 'Pane ID routes to its owning process with multiple instances'
    $stale = $first -replace ':\d+$', ':4294967294'
    Assert ((Invoke-AgentCli @('pane','send-text',$stale,'wrong') -Fail).Contains('InvalidTerminal')) 'Stale pane ID fails without redirecting input'
    Assert ((Invoke-AgentCli @('pane','read',$first,'--lines','0') -Fail).Contains('InvalidLineCount')) 'Invalid limits produce a visible CLI error'
    Assert ((Invoke-AgentCli @('pane','send-keys',$first,'oops') -Fail).Contains('UnknownKey')) 'Unsupported keys fail instead of sending unintended input'
    $resumeOutput = Join-Path $runRoot 'resumed.json'
    $probe = (Join-Path $PSScriptRoot 'ResumeProbe.ps1').Replace("'", "''")
    $literal = 'literal $(throw "must remain data"); 中文 '' quoted \\ end'
    $escapedLiteral = $literal.Replace("'", "''")
    $null = Invoke-AgentCli @('pane','run',$first,"& '$pwsh' -NoLogo -NoProfile -File '$probe' -OutputPath '$resumeOutput' -Value '$escapedLiteral'")
    $resumeFolder = Join-Path $profile 'Resume'
    Wait-For { @(Get-ChildItem -LiteralPath $resumeFolder -Filter '*.resume' -ErrorAction SilentlyContinue).Count -eq 1 }
    Assert ((Get-Content -Raw -LiteralPath $resumeOutput | ConvertFrom-Json).count -eq 1) 'Authenticated program resume is saved while the program runs'
    $app.Kill(); $app.WaitForExit()
    $app = Launch
    Wait-For { (Get-Content -Raw -LiteralPath $resumeOutput | ConvertFrom-Json).count -eq 2 }
    $resumed = Get-Content -Raw -LiteralPath $resumeOutput | ConvertFrom-Json
    Assert ($resumed.value -ceq $literal -and $resumed.cwd -eq $runRoot) 'Restart executes argv literally and restores the authenticated working directory'
    $restoredPane = (Invoke-AgentCli @('--target-process',[string]$app.Id,'pane','list') | ConvertFrom-Json).items[0].id
    Wait-For { @(Get-ChildItem -LiteralPath $resumeFolder -Filter '*.resume' -ErrorAction SilentlyContinue).Count -eq 1 }
    $null = & $control -Executable $Executable -TargetProcess $app.Id -Request @{action='close';id=$restoredPane}
    Wait-For { @(Get-ChildItem -LiteralPath $resumeFolder -Filter '*.resume' -ErrorAction SilentlyContinue).Count -eq 0 }
    Assert $true 'Intentionally closing the restored pane deletes its crash record'
} finally {
    foreach ($app in $apps) {
        if (!$app.HasExited) { $app.Kill(); $app.WaitForExit() }
        $app.Dispose()
    }
}
