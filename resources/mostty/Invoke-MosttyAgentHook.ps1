param(
    [Parameter(Mandatory)][ValidateSet('claude','codex','gemini','antigravity','pi','omp','opencode')][string]$Agent,
    [string]$Executable
)
$ErrorActionPreference = 'Stop'
if (!$env:MOSTTY_PANE_ID) { exit 0 }
try {
    if (!$Executable) {
        $prefix = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
        $Executable = Join-Path $prefix 'Mostty.exe'
        if (!(Test-Path -LiteralPath $Executable)) { $Executable = Join-Path $prefix 'bin/Mostty.exe' }
    }
    $start = [Diagnostics.ProcessStartInfo]::new($Executable)
    $start.Arguments = "agent hook $Agent"
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    $process = [Diagnostics.Process]::Start($start)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $inputBytes = [Text.Encoding]::UTF8.GetBytes([Console]::In.ReadToEnd())
        $process.StandardInput.BaseStream.Write($inputBytes, 0, $inputBytes.Length)
        $process.StandardInput.Close()
        if (!$process.WaitForExit(10000)) { $process.Kill(); throw 'Mostty hook timed out; do not retry automatically' }
        if ($process.ExitCode -ne 0) { throw ($stderr.GetAwaiter().GetResult() + $stdout.GetAwaiter().GetResult()) }
        $report = $stdout.GetAwaiter().GetResult()
        if ($report) {
            $tty = [IO.File]::Open('CONOUT$', [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
            try {
                $bytes = [Text.Encoding]::UTF8.GetBytes($report)
                $tty.Write($bytes, 0, $bytes.Length)
            } finally { $tty.Dispose() }
        }
    } finally { $process.Dispose() }
} catch {
    [Console]::Error.WriteLine("Mostty hook: $_")
    exit 1
}
