param(
    [Parameter(Mandatory = $true)][string]$InstallRoot,
    [switch]$Check,
    [switch]$WarmOnly
)
$ErrorActionPreference = 'Stop'
$runner = Join-Path $InstallRoot 'target\operation35\diag\victory.exe'
$game = Join-Path (Split-Path $InstallRoot -Parent) 'Game\game_scarlett_master.exe'
$sdk = Join-Path $InstallRoot 'nvidia-sdk\Streamline\bin\x64'
foreach ($path in @($runner, $game, (Join-Path $sdk 'sl.interposer.dll'))) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing dependency: $path" }
}
if ($Check) { Write-Host 'Operation 35 Release, title and Streamline available'; return }
if (Get-Process victory -ErrorAction SilentlyContinue) { throw 'Close the existing Victory instance first.' }

$homeRoot = Join-Path $env:LOCALAPPDATA 'victory'
$profile = Join-Path $homeRoot 'operation35'
$seed = Join-Path $homeRoot 'operation34'
$cache = Join-Path $profile 'cache'
[void][IO.Directory]::CreateDirectory($cache)
foreach ($name in @('pipelines', 'shaders', 'images')) {
    $target = Join-Path $cache $name
    if (-not (Test-Path -LiteralPath $target)) {
        $source = Join-Path (Join-Path $seed 'cache') $name
        if (-not (Test-Path -LiteralPath $source -PathType Container)) { throw "Missing cache: $source" }
        Copy-Item -LiteralPath $source -Destination $target -Recurse
    }
}
$data = Join-Path $profile 'data'
if (-not (Test-Path -LiteralPath $data)) {
    Copy-Item -LiteralPath (Join-Path $seed 'data') -Destination $data -Recurse
}

$keys = [Collections.Generic.HashSet[string]]::new()
$critical = [Collections.Generic.HashSet[string]]::new()
foreach ($name in @('operation32-file', 'operation33', 'operation34')) {
    $runs = Join-Path (Join-Path $homeRoot $name) 'runs'
    $latest = Get-ChildItem -LiteralPath $runs -Directory | Sort-Object Name -Descending | Select-Object -First 1
    if (-not $latest) { throw "No recorded run in $runs" }
    $logs = Get-ChildItem -LiteralPath (Join-Path $latest.FullName 'logs') -Filter '*.log' -File
    foreach ($log in $logs) {
        foreach ($match in (Select-String -LiteralPath $log.FullName -Pattern 'deferred critical PSO pass skipped.*?key=([0-9a-f]{32})|draws dropped for pipelines not made yet.*?keys=((?:[0-9a-f]{32} ?)+)')) {
            foreach ($key in [regex]::Matches($match.Line, '\b[0-9a-f]{32}\b')) {
                [void]$keys.Add($key.Value)
                if ($match.Line.Contains('deferred critical PSO pass skipped')) { [void]$critical.Add($key.Value) }
            }
        }
    }
}
if ($keys.Count -eq 0) { throw 'No recorded pipeline keys.' }
$book = Join-Path (Join-Path $cache 'pipelines') 'known-pipelines.bin'
$known = [Collections.Generic.HashSet[string]]::new()
$stream = [IO.File]::OpenRead($book)
$reader = [IO.BinaryReader]::new($stream)
try {
    while ($stream.Length - $stream.Position -ge 4) {
        $size = $reader.ReadUInt32()
        if ($size -lt 16 -or $size -gt $stream.Length - $stream.Position) { break }
        $id = [BitConverter]::ToString($reader.ReadBytes(16)).Replace('-', '').ToLowerInvariant()
        [void]$known.Add($id)
        $stream.Seek($size - 16, [IO.SeekOrigin]::Current) | Out-Null
    }
} finally { $reader.Dispose() }
$missingCritical = @($critical | Where-Object { -not $known.Contains($_) })
if ($missingCritical.Count) { throw "Critical PSOs lack saved recipes: $($missingCritical -join ', ')" }
$unrecorded = @($keys | Where-Object { -not $known.Contains($_) })
foreach ($key in $unrecorded) { [void]$keys.Remove($key) }
$recovery = Join-Path $profile 'recovery-pso.txt'
$keys | Sort-Object | Set-Content -LiteralPath $recovery -Encoding ASCII

$run = Join-Path $profile ('runs\' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
[void][IO.Directory]::CreateDirectory($run)
$env:VICTORY_HOME = $run
$env:VICTORY_DATA_DIR = $data
$env:VICTORY_CACHE_DIR = $cache
$env:VICTORY_STREAMLINE_DIR = $sdk
$watch = Join-Path $run 'commit.csv'
$frames = Join-Path $run 'frames.csv'
$capture = Join-Path $run 'capture'
[void][IO.Directory]::CreateDirectory($capture)
Get-FileHash -LiteralPath $runner -Algorithm SHA256 | Export-Csv (Join-Path $run 'executable.csv') -NoTypeInformation
Get-ChildItem -LiteralPath $sdk -Filter '*.dll' | ForEach-Object {
    [pscustomobject]@{name=$_.Name; version=$_.VersionInfo.FileVersion; sha256=(Get-FileHash $_.FullName -Algorithm SHA256).Hash}
} | Export-Csv (Join-Path $run 'sdk.csv') -NoTypeInformation
$arguments = @('play', ('"{0}"' -f $game), '--series-s', '--dlss', 'quality', '--no-framegen-ready',
    '--set', 'VICTORY_FRAMEGEN=0', '--set', 'VICTORY_FRAMEGEN_X=0', '--set', 'VICTORY_MENU_FRAMEGEN=0',
    '--set', 'VICTORY_TEXTURE_ROOM_PERCENT=72', '--set', 'VICTORY_MEMORY_TRACE=1',
    '--set', 'VICTORY_FILE_BACKED_PAGES=1', '--set', 'VICTORY_NATIVE_FILE_BACKED_PAGES=1',
    '--set', 'VICTORY_XMEM_SECTIONS=1', '--set', 'VICTORY_LOG=info',
    '--set', ('"VICTORY_COMMIT_WATCHDOG_FILE={0}"' -f $watch),
    '--set', ('"VICTORY_BENCH_CSV={0}"' -f $frames),
    '--set', ('"VICTORY_RECOVERY_KEYS_FILE={0}"' -f $recovery))
if ($WarmOnly) { $arguments += @('--set', 'VICTORY_RECOVERY_WARM_ONLY=1') }
$arguments += @('--set', ('"VICTORY_CAPTURE={0}"' -f $capture),
    '--set', 'VICTORY_CAPTURE_ON_REQUEST=1', '--set', 'VICTORY_CAPTURE_REQUEST_ONLY=1',
    '--set', 'VICTORY_DUMP_TARGETS=1')
$arguments | Set-Content (Join-Path $run 'arguments.txt')
Write-Host "Recorded PSOs: $($keys.Count) known; $($unrecorded.Count) without recipes; $($critical.Count) critical | Run logs: $run"
$process = Start-Process -FilePath $runner -ArgumentList $arguments -WorkingDirectory $InstallRoot -PassThru -NoNewWindow `
    -RedirectStandardOutput (Join-Path $run 'stdout.txt') -RedirectStandardError (Join-Path $run 'stderr.txt')
$null = $process.Handle
$processCsv = Join-Path $run 'processes.csv'
$captured = $false
do {
    $now = [datetime]::UtcNow.ToString('o')
    Get-Process -Id @($PID, $process.Id) -ErrorAction SilentlyContinue |
        Select-Object @{n='utc';e={$now}}, Id, ProcessName,
            @{n='private_mib';e={[math]::Round($_.PrivateMemorySize64 / 1MB, 1)}},
            @{n='working_mib';e={[math]::Round($_.WorkingSet64 / 1MB, 1)}} |
        Export-Csv -LiteralPath $processCsv -NoTypeInformation -Append
    if (-not $captured -and (Test-Path -LiteralPath $frames)) {
        $last = Get-Content -LiteralPath $frames -Tail 1
        $values = $last -split ','
        if ($values.Count -eq 4 -and $values[3] -match '^\d+$' -and [int]$values[3] -ge 500) {
            [IO.File]::WriteAllText((Join-Path $capture 'next-frame.request'), '')
            $captured = $true
            Write-Host 'World commands detected. Capturing one upcoming frame and its targets.'
        }
    }
} until ($process.WaitForExit(2000))
$exitCode = $process.ExitCode
Set-Content -LiteralPath (Join-Path $run 'exit-code.txt') -Value $exitCode
Write-Host "Exit $exitCode | Logs: $run"
exit $exitCode
