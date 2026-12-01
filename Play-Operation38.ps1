param(
    [Parameter(Mandatory = $true)][string]$InstallRoot,
    [switch]$Check,
    [switch]$WarmOnly,
    [switch]$NoFG,
    [switch]$NativeDiagnostic
)
$ErrorActionPreference = 'Stop'
$runner = Join-Path $InstallRoot 'target\operation38\release\victory.exe'
$game = Join-Path (Split-Path $InstallRoot -Parent) 'Game\game_scarlett_master.exe'
$sdk = Join-Path $InstallRoot 'nvidia-sdk\Streamline\bin\x64'
foreach ($path in @($runner, $game, (Join-Path $sdk 'sl.interposer.dll'))) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing dependency: $path" }
}
if ($Check) { Write-Host "Ready: $runner"; return }
if (Get-Process victory -ErrorAction SilentlyContinue) { throw 'Close the existing Victory instance first.' }

$homeRoot = Join-Path $env:LOCALAPPDATA 'victory'
$profile = Join-Path $homeRoot 'operation38'
$seed = Join-Path $homeRoot 'operation37'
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
$menu = Join-Path $profile 'victory-settings.txt'
if (-not (Test-Path -LiteralPath $menu)) {
    @(
        '# ZAYKKO configuration v2',
        'VICTORY_MENU_CONSOLE=series-s',
        'VICTORY_MENU_DLSS=quality',
        'VICTORY_MENU_S_RES=720',
        'VICTORY_MENU_FPS=30',
        'VICTORY_MENU_FRAMEGEN=2',
        'VICTORY_MENU_FG_TYPE=dlss',
        'VICTORY_WATER_LIGHT=0',
        'VICTORY_BVH_BUILDER=0',
        'VICTORY_MFG_UNLOCKER=0',
        'VICTORY_FORCE_MFG_RTX40=0'
    ) | Set-Content -LiteralPath $menu -Encoding ASCII
}

$keys = [Collections.Generic.HashSet[string]]::new()
$critical = [Collections.Generic.HashSet[string]]::new()
foreach ($name in @('operation32-file', 'operation33', 'operation36', 'operation37')) {
    $runs = Join-Path (Join-Path $homeRoot $name) 'runs'
    if (-not (Test-Path -LiteralPath $runs -PathType Container)) { continue }
    $latest = Get-ChildItem -LiteralPath $runs -Directory | Sort-Object Name -Descending | Select-Object -First 1
    if (-not $latest) { continue }
    $logsDir = Join-Path $latest.FullName 'logs'
    if (-not (Test-Path -LiteralPath $logsDir)) { continue }
    foreach ($log in (Get-ChildItem -LiteralPath $logsDir -Filter '*.log' -File)) {
        foreach ($match in (Select-String -LiteralPath $log.FullName -Pattern 'deferred critical PSO pass skipped.*?key=([0-9a-f]{32})|draws dropped for pipelines not made yet.*?keys=((?:[0-9a-f]{32} ?)+)')) {
            foreach ($key in [regex]::Matches($match.Line, '\b[0-9a-f]{32}\b')) {
                [void]$keys.Add($key.Value)
                if ($match.Line.Contains('deferred critical PSO pass skipped')) { [void]$critical.Add($key.Value) }
            }
        }
    }
}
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
foreach ($key in @($keys | Where-Object { -not $known.Contains($_) })) { [void]$keys.Remove($key) }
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
$failure = Join-Path $run 'failure.txt'
$fg = if ($NoFG -or $NativeDiagnostic) { '0' } else { '2' }
$effectiveMenu = $menu
if ($NoFG -or $NativeDiagnostic) {
    $effectiveMenu = Join-Path $run 'diagnostic-settings.txt'
    $diagnostic = @(Get-Content -LiteralPath $menu | Where-Object { $_ -notmatch '^VICTORY_MENU_(FRAMEGEN|DLSS)=' })
    $diagnostic += 'VICTORY_MENU_FRAMEGEN=0'
    if ($NativeDiagnostic) { $diagnostic += 'VICTORY_MENU_DLSS=off' }
    else { $diagnostic += 'VICTORY_MENU_DLSS=quality' }
    $diagnostic | Set-Content -LiteralPath $effectiveMenu -Encoding ASCII
}
$env:VICTORY_MENU_FILE = $effectiveMenu
$arguments = @('play', ('"{0}"' -f $game), '--series-s', '--dlss', 'quality', '--framegen', $fg,
    '--fg-type', 'dlss', '--fps', '30',
    '--set', 'VICTORY_MEMORY_TRACE=1', '--set', 'VICTORY_FILE_BACKED_PAGES=1',
    '--set', 'VICTORY_NATIVE_FILE_BACKED_PAGES=1', '--set', 'VICTORY_XMEM_SECTIONS=1',
    '--set', 'VICTORY_PRELOAD_JOBS=1', '--set', 'VICTORY_WARMUP_RESTART=0',
    '--set', 'VICTORY_LOG=info',
    '--set', ('"VICTORY_COMMIT_WATCHDOG_FILE={0}"' -f $watch),
    '--set', ('"VICTORY_BENCH_CSV={0}"' -f $frames),
    '--set', ('"VICTORY_FAILURE_REPORT={0}"' -f $failure),
    '--set', ('"VICTORY_RECOVERY_KEYS_FILE={0}"' -f $recovery))
if ($WarmOnly) { $arguments += @('--set', 'VICTORY_RECOVERY_WARM_ONLY=1') }
@("HEAD=$(git -C $InstallRoot rev-parse HEAD)", "exe_sha256=$((Get-FileHash -LiteralPath $runner -Algorithm SHA256).Hash)", "FG_requested=$fg", "menu=$menu", "cache=$cache") |
    Set-Content -LiteralPath (Join-Path $run 'manifest.txt') -Encoding UTF8
Copy-Item -LiteralPath $effectiveMenu -Destination (Join-Path $run 'settings.txt')
Write-Host "Known PSOs: $($keys.Count); critical: $($critical.Count). Requested FG: $fg. Logs: $run"
$process = Start-Process -FilePath $runner -ArgumentList $arguments -WorkingDirectory $InstallRoot -PassThru -NoNewWindow `
    -RedirectStandardOutput (Join-Path $run 'stdout.txt') -RedirectStandardError (Join-Path $run 'stderr.txt')
$null = $process.Handle
$processCsv = Join-Path $run 'processes.csv'
do {
    $now = [datetime]::UtcNow.ToString('o')
    Get-Process -Id @($PID, $process.Id) -ErrorAction SilentlyContinue |
        Select-Object @{n='utc';e={$now}}, Id, ProcessName,
            @{n='private_mib';e={[math]::Round($_.PrivateMemorySize64 / 1MB, 1)}},
            @{n='working_mib';e={[math]::Round($_.WorkingSet64 / 1MB, 1)}} |
        Export-Csv -LiteralPath $processCsv -NoTypeInformation -Append
} until ($process.WaitForExit(2000))
$exitCode = $process.ExitCode
Set-Content -LiteralPath (Join-Path $run 'exit-code.txt') -Value $exitCode
Write-Host "Exit $exitCode | Logs: $run"
exit $exitCode
