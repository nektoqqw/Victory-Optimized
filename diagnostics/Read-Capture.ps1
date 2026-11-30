[CmdletBinding()]
param([Parameter(Mandatory)][string]$CaptureDirectory)

$ErrorActionPreference = 'Stop'
$capture = Get-Content -LiteralPath (Join-Path $CaptureDirectory 'capture.json') -Raw | ConvertFrom-Json
$start = [DateTimeOffset]$capture.ApproximateStartUtc
$end = [DateTimeOffset]$capture.ApproximateEndUtc

function Get-Number($Value) {
    $number = 0.0
    if ([double]::TryParse($Value, [Globalization.NumberStyles]::Float,
        [Globalization.CultureInfo]::InvariantCulture, [ref]$number) -and
        -not [double]::IsNaN($number) -and -not [double]::IsInfinity($number)) {
        $number
    }
}

function Get-Stats([double[]]$Values) {
    if (-not $Values.Count) { return $null }
    $ordered = @($Values | Sort-Object)
    $n = $ordered.Count
    $tailCount = [int][Math]::Ceiling($n * .01)
    $tailMean = ($ordered | Select-Object -Last $tailCount | Measure-Object -Average).Average
    $mean = ($ordered | Measure-Object -Average).Average
    $averageFps = if ($mean -gt 0) { [Math]::Round(1000 / $mean, 2) }
    $onePercentLowFps = if ($tailMean -gt 0) { [Math]::Round(1000 / $tailMean, 2) }
    [ordered]@{
        Count = $n
        MeanMs = [Math]::Round($mean, 3)
        P50Ms = $ordered[[int][Math]::Ceiling($n * .5) - 1]
        P95Ms = $ordered[[int][Math]::Ceiling($n * .95) - 1]
        P99Ms = $ordered[[int][Math]::Ceiling($n * .99) - 1]
        AverageFps = $averageFps
        OnePercentLowFps = $onePercentLowFps
    }
}

$result = [ordered]@{ Profile = $capture.Profile; ApproximateStartUtc = $start; ApproximateEndUtc = $end }
$csv = Join-Path $CaptureDirectory 'presentmon.csv'
if (Test-Path -LiteralPath $csv) {
    $rows = @(Import-Csv -LiteralPath $csv)
    if ($rows.Count) {
        $chains = @($rows | Group-Object SwapChainAddress | Sort-Object Count -Descending)
        $main = $chains[0].Group
        $result.SwapChainsByPresentCount = @($chains | Select-Object Name,Count)
        $result.PresentIntervals = Get-Stats @($main | Select-Object -Skip 1 | ForEach-Object {
            $column = if ($_.PSObject.Properties['FrameTime']) { $_.FrameTime } else { $_.msBetweenPresents }
            $interval = Get-Number $column
            if ($interval -gt 0) { $interval }
        })
        $gpu = @($main | ForEach-Object { Get-Number $_.GPUBusy })
        if ($gpu.Count) {
            $result.PresentMonGpuBusyMs = ($gpu | Measure-Object -Average -Maximum | Select-Object Average,Maximum)
        }
    }
}
$memory = @(Import-Csv -LiteralPath (Join-Path $CaptureDirectory 'memory.csv') | Where-Object {
    $now = [DateTimeOffset]::Parse($_.Utc)
    $now -ge $start -and $now -le $end
})
if ($memory.Count) {
    $result.MemoryBytes = [ordered]@{}
    foreach ($key in 'CommitBytes','CommitLimitBytes','AvailableRamBytes','WorkingSetBytes','PrivateBytes','SystemPeakCommitBytes') {
        if (-not $memory[0].PSObject.Properties[$key]) { continue }
        $result.MemoryBytes[$key] = $memory | ForEach-Object { [uint64]$_.$key } |
            Measure-Object -Minimum -Maximum | Select-Object Minimum,Maximum
    }
}
if ($capture.RunnerLog -and (Test-Path -LiteralPath $capture.RunnerLog)) {
    $window = @(Get-Content -LiteralPath $capture.RunnerLog | Where-Object {
        if ($_ -match '^(\d{4}-\d\d-\d\dT\S+)') {
            $now = [DateTimeOffset]::Parse($Matches[1])
            $now -ge $start -and $now -le $end
        }
    })
    $result.RunnerLogEventsInWindow = [ordered]@{
        LoggedPsoFailureKeys = @($window -match 'host pipeline failed \(logged once per key\)').Count
        LoggedScreenPsoTimeouts = @($window -match 'a pass over the screen was waited for .*ms=10000 made=false').Count
        LoggedTranslationEvents = @($window -match 'shader translated stage=').Count
        LoggedDrawDropEventsForPendingPso = @($window -match 'draws dropped for pipelines not made yet').Count
    }
    $renderRates = @($window | ForEach-Object {
        if ($_ -match 'victory_gpu::host: ([0-9.]+) fps, [0-9.]+ ms/frame') { Get-Number $Matches[1] }
    })
    if ($renderRates.Count) {
        $result.RenderedFpsPerRunnerReport = $renderRates | Measure-Object -Average -Minimum -Maximum |
            Select-Object Count,Average,Minimum,Maximum
    }
    $fgReports = @($window | ForEach-Object {
        if ($_ -match 'DLSS Frame Generation: (\d+) presents with it on, (\d+) off, (\d+) frames shown by it \(status (0x[0-9a-f]+)\)') {
            [pscustomobject]@{
                On = [long]$Matches[1]
                Off = [long]$Matches[2]
                ShownByStreamline = [long]$Matches[3]
                Status = $Matches[4]
            }
        }
    })
    if ($fgReports.Count) {
        $result.StreamlineObservedFrames = [ordered]@{
            OnPresents = ($fgReports | Measure-Object On -Sum).Sum
            OffPresents = ($fgReports | Measure-Object Off -Sum).Sum
            SdkReportedShownFrames = ($fgReports | Measure-Object ShownByStreamline -Sum).Sum
            Status = @($fgReports.Status | Sort-Object -Unique)
        }
    }
    $counters = @($window -match 'PSO recovery counters')
    if ($counters.Count -gt 1) {
        $result.RecoveryCounterDeltas = [ordered]@{}
        foreach ($key in 'commit_deferrals','driver_out_of_memory','pso_retries','pso_successes_after_retry','pso_terminal_failures','pso_wait_total_us','pso_wait_count','deferred_critical_passes_skipped') {
            $pattern = '\b' + $key + '=(\d+)'
            if ($counters[0] -match $pattern) { $first = [long]$Matches[1] } else { continue }
            if ($counters[-1] -match $pattern) { $result.RecoveryCounterDeltas[$key] = [long]$Matches[1] - $first }
        }
    }
    $compileSamples = @($window | ForEach-Object {
        $line = $_
        if ($line -match 'compiles: \d+ running \(most at once (\d+)\), (\d+) started, (\d+) finished, \d+ waited to start \(\d+ ms in all\), (\d+) put off') {
            $peak = [int]$Matches[1]
            $started = [long]$Matches[2]
            $finished = [long]$Matches[3]
            $deferred = [long]$Matches[4]
            if ($line -match '^(\S+)') {
                [pscustomobject]@{ Utc = [DateTimeOffset]::Parse($Matches[1]); Peak = $peak; Started = $started; Finished = $finished; Deferred = $deferred }
            }
        }
    })
    if ($compileSamples.Count -gt 1) {
        $first = $compileSamples[0]
        $last = $compileSamples[-1]
        $span = ($last.Utc - $first.Utc).TotalSeconds
        if ($span -gt 0) {
            $result.CompileSampleWindow = [ordered]@{
                Seconds = $span
                Starts = $last.Started - $first.Started
                Completions = $last.Finished - $first.Finished
                CompletionsPerSecond = [Math]::Round(($last.Finished - $first.Finished) / $span, 3)
                GuardDeferrals = $last.Deferred - $first.Deferred
                PeakConcurrentCompilesSinceProcessStart = $last.Peak
            }
        }
    }
    $window | Where-Object {
        $_ -match "fps, .*ms/frame|nothing of ours queued|video memory as the system counts it|memory now:|pipeline failures:|memory guard: a compile is put off|draws dropped for pipelines not made yet|a pass over the screen was waited for|DLSS Frame Generation:|PSO recovery counters|compile memory|pipeline workers"
    } | Set-Content -LiteralPath (Join-Path $CaptureDirectory 'runner-telemetry.txt')
}
$result | ConvertTo-Json -Depth 6 | Tee-Object -FilePath (Join-Path $CaptureDirectory 'summary.json')
