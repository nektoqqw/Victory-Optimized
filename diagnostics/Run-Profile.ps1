[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('A','B','C','D','E','A2','W2','W4','W6','W8','X0','X','O','V2Quality','V2Balanced','V2Target')][string]$Profile,
    [ValidateRange(30,600)][int]$Seconds = 90,
    [switch]$Preview
)

$ErrorActionPreference = 'Stop'
$game = Join-Path (Split-Path $PSScriptRoot) 'Game'
$runner = Join-Path $game 'victory.exe'
$title = Join-Path $game 'game_scarlett_master.exe'
$profileDir = Join-Path $PSScriptRoot "profiles\$Profile"
$v2 = $Profile -like 'V2*'
$cacheProfile = if ($v2) { Join-Path $PSScriptRoot 'profiles\V2' } else { $profileDir }
$isolated = $v2 -or $Profile -in 'X0','X','O'
$original = Join-Path $env:LOCALAPPDATA 'victory'
$presentMon = Join-Path $env:ProgramFiles 'NVIDIA Corporation\FrameViewSDK\bin\PresentMon_x64.exe'
$streamline = Join-Path $original 'nvidia-sdk\Streamline\bin\x64'
$expectedHash = '853765913A8A6C1CA32C00F6C35A56742F657BE4AE5F620DC41B594D92CB9721'
if ($v2 -or $Profile -in 'X','O') {
    $release = if ($v2) { 'optimized-v2' } elseif ($Profile -eq 'O') { 'optimized' } else { 'experimental' }
    $runner = Join-Path $PSScriptRoot "$release\victory.exe"
    $hashFile = Join-Path $PSScriptRoot "$release\sha256.txt"
    if (-not (Test-Path -LiteralPath $hashFile)) { throw 'Experimental release has not been staged.' }
    $expectedHash = (Get-Content -LiteralPath $hashFile -Raw).Trim()
}

function Join-WindowsArguments([string[]]$Items) {
    ($Items | ForEach-Object { '"' + (($_ -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"' }) -join ' '
}

$start = [Diagnostics.ProcessStartInfo]::new($runner)
$start.UseShellExecute = $false
$start.WorkingDirectory = $game
foreach ($key in @($start.EnvironmentVariables.Keys)) {
    if ($key -like 'VICTORY_*') { $start.EnvironmentVariables.Remove($key) }
}
$start.EnvironmentVariables['VICTORY_HOME'] = $profileDir
$start.EnvironmentVariables['VICTORY_CACHE_DIR'] = if ($isolated) {
    Join-Path $cacheProfile 'cache'
} else { Join-Path $original 'cache' }
$start.EnvironmentVariables['VICTORY_DATA_DIR'] = Join-Path $original 'data'
$start.EnvironmentVariables['VICTORY_STREAMLINE_DIR'] = $streamline
$arguments = @('play', $title, '--res', '1440', '--dlss', 'quality', '--fg-type', 'auto', '--fps', '1000')
$skipScreenWait = $Profile -in 'B','C','D','E','W2','W4','W6','W8'
if ($skipScreenWait) { $arguments += '--set','VICTORY_SCREEN_WAIT_MS=0' }
if ($Profile -eq 'D') { $arguments += '--set','VICTORY_TEXTURE_ROOM_PERCENT=80' }
$requestedWorkers = if ($Profile -match '^W([2468])$') { [int]$Matches[1] }
if ($requestedWorkers) { $arguments += '--set',"VICTORY_PIPELINE_WORKERS=$requestedWorkers" }
if ($v2 -or $Profile -eq 'O') { $arguments += '--set','VICTORY_LOG=info' }
$start.Arguments = Join-WindowsArguments $arguments

if ((Get-FileHash -LiteralPath $runner).Hash -ne $expectedHash) {
    throw 'The runner SHA-256 does not match the profile manifest.'
}
if ($Preview) {
    $arguments | ConvertTo-Json
    $start.EnvironmentVariables.GetEnumerator() | Where-Object Key -Like 'VICTORY_*' | Sort-Object Key
    Get-Content -LiteralPath (Join-Path $profileDir 'victory-settings.txt')
    return
}

foreach ($file in @($title, (Join-Path $streamline 'sl.interposer.dll'), $presentMon)) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing: $file" }
}
if (Get-Process -Name 'victory','game_scarlett_master' -ErrorAction SilentlyContinue) {
    throw 'Close the current game and runner before starting the next profile.'
}
if ($isolated -and -not (Test-Path -LiteralPath (Join-Path $cacheProfile 'cache-seed.txt'))) {
    throw "The isolated cache for profile $Profile is missing its staging marker."
}
$captureDir = Join-Path $profileDir ('captures\' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
New-Item -ItemType Directory -Path $captureDir | Out-Null

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class VictoryCommit {
    [StructLayout(LayoutKind.Sequential)]
    public struct Info {
        public uint Size;
        public UIntPtr Commit, Limit, Peak, Physical, Available, Cache, Kernel, Paged, NonPaged, Page;
        public uint Handles, Processes, Threads;
    }
    [DllImport("psapi.dll", SetLastError=true)]
    private static extern bool GetPerformanceInfo(out Info data, uint size);
    public static ulong[] Read() {
        Info data;
        if (!GetPerformanceInfo(out data, (uint)Marshal.SizeOf<Info>()))
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        ulong page = data.Page.ToUInt64();
        return new ulong[] { data.Commit.ToUInt64()*page, data.Limit.ToUInt64()*page, data.Available.ToUInt64()*page, data.Peak.ToUInt64()*page };
    }
}
'@

$process = [Diagnostics.Process]::Start($start)
Write-Host "Profile $Profile, runner PID $($process.Id). Wait for the agreed scene and camera starting point."
$null = Read-Host 'Press Enter, then return focus to the game. Capture starts in 8 seconds'
if ($process.HasExited) { throw 'The runner exited before the capture.' }

$pm = [Diagnostics.ProcessStartInfo]::new($presentMon)
$pm.UseShellExecute = $false
$pmArgs = @('--process_id', "$($process.Id)", '--delay', '8', '--timed', "$Seconds",
    '--terminate_after_timed', '--terminate_on_proc_exit', '--no_console_stats',
    '--date_time', '--session_name', "Victory-$($process.Id)", '--output_file',
    (Join-Path $captureDir 'presentmon.csv'))
$pm.Arguments = Join-WindowsArguments $pmArgs
$collector = [Diagnostics.Process]::Start($pm)
$captureStart = [DateTime]::UtcNow.AddSeconds(8)
$nvidiaSmi = Join-Path $env:SystemRoot 'System32\nvidia-smi.exe'
$samples = [Collections.Generic.List[object]]::new()
$timer = [Diagnostics.Stopwatch]::StartNew()
try {
    while (-not $collector.HasExited -and -not $process.HasExited -and $timer.Elapsed.TotalSeconds -lt ($Seconds + 20)) {
        $process.Refresh()
        $memory = [VictoryCommit]::Read()
        $gpu = if (Test-Path -LiteralPath $nvidiaSmi) {
            & $nvidiaSmi --query-gpu=utilization.gpu,memory.used,clocks.gr,power.draw --format=csv,noheader,nounits
        }
        $samples.Add([pscustomobject]@{
            Utc = [DateTime]::UtcNow.ToString('o')
            SecondsSinceRequest = [math]::Round($timer.Elapsed.TotalSeconds, 2)
            CommitBytes = $memory[0]
            CommitLimitBytes = $memory[1]
            AvailableRamBytes = $memory[2]
            SystemPeakCommitBytes = $memory[3]
            WorkingSetBytes = $process.WorkingSet64
            PrivateBytes = $process.PrivateMemorySize64
            NvidiaSystemWide = $gpu -join '; '
        })
        Start-Sleep -Seconds 2
    }
} finally {
    $samples | Export-Csv -LiteralPath (Join-Path $captureDir 'memory.csv') -NoTypeInformation
    if (-not $collector.HasExited) { $null = $collector.WaitForExit(15000) }
}
$log = Get-ChildItem -LiteralPath (Join-Path $profileDir 'logs') -File -Filter "*-$($process.Id).log" -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
if ($log) {
    $header = Get-Content -LiteralPath $log.FullName -TotalCount 1
    $header | Set-Content -LiteralPath (Join-Path $captureDir 'effective-switches.txt')
}
[pscustomobject]@{
    Profile = $Profile
    RunnerPid = $process.Id
    RunnerLog = $log.FullName
    ApproximateStartUtc = $captureStart.ToString('o')
    ApproximateEndUtc = $captureStart.AddSeconds($Seconds).ToString('o')
} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $captureDir 'capture.json')
if ($collector.HasExited -and $collector.ExitCode -ne 0) {
    Write-Warning "PresentMon exit code $($collector.ExitCode). Check ETW access and the CSV."
}
Write-Host "Capture: $captureDir"
Write-Host "Runner log: $($log.FullName)"
if ($skipScreenWait -and $log -and $header -notmatch '(?:^| )VICTORY_SCREEN_WAIT_MS=0(?: |$)') {
    Write-Warning 'Runner did not confirm the effective PSO wait override. Treat this capture as invalid.'
}
if ($requestedWorkers -and $log -and -not (Select-String -LiteralPath $log.FullName -Pattern "pipeline workers workers=$requestedWorkers\b" -Quiet)) {
    Write-Warning 'The log did not confirm the requested PSO worker count.'
}
$summary = Join-Path $PSScriptRoot 'Read-Capture.ps1'
if (Test-Path -LiteralPath (Join-Path $captureDir 'memory.csv')) {
    & $summary -CaptureDirectory $captureDir
}
