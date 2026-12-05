param([Parameter(Mandatory)][string]$OutputPath, [Parameter(Mandatory)][string]$Value)
$ErrorActionPreference = 'Stop'
if (!$env:OSC7577_TOKEN) { throw 'Resume probe requires a standard-user Mostty pane with OSC7577_TOKEN' }
$previous = if (Test-Path -LiteralPath $OutputPath) { Get-Content -Raw -LiteralPath $OutputPath | ConvertFrom-Json } else { $null }
$count = if ($previous) { $previous.count + 1 } else { 1 }
@{count=$count;value=$Value;cwd=(Get-Location).Path} | ConvertTo-Json | Set-Content -LiteralPath $OutputPath -Encoding utf8
$argv = @((Get-Process -Id $PID).Path, '-NoLogo', '-NoProfile', '-File', $PSCommandPath, '-OutputPath', $OutputPath, '-Value', $Value)
$encoded = @($argv | ForEach-Object { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($_)) }) -join ','
$cwd = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((Get-Location).Path))
$body = "pid=$PID`:time=$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()):argv=$encoded`:cwd=$cwd"
$hash = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("$body`:$env:OSC7577_TOKEN"))
$mac = [Convert]::ToHexString($hash).ToLowerInvariant()
[Console]::Write("$([char]27)]7577;$body`:mac=$mac$([char]27)\")
# A real reporting program must remove the token before starting restricted children.
Remove-Item Env:OSC7577_TOKEN
while ($true) { Start-Sleep -Milliseconds 250 }
