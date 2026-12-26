# Runs the UI tests in several processes at once. Every shard has its own browser and its own sample site.
#
# Test classes are never split between shards and each class runs in exactly one of them.
param(
    # Built DotVVM.Samples.Tests.dll. seleniumconfig.json is expected next to it.
    [Parameter(Mandatory)][string] $testAssembly,
    # Port of the sample site in seleniumconfig.json.
    [Parameter(Mandatory)][int] $samplesPort,
    # Shard N uses the site on port $samplesPort + N.
    [Parameter(Mandatory)][int] $shardCount,
    [Parameter(Mandatory)][string] $filter,
    [Parameter(Mandatory)][string] $resultsDir,
    [Parameter(Mandatory)][string] $trxName,
    # Number of the first X display, shard N uses $firstDisplay + N. Leave empty when there is no X server.
    [string] $firstDisplay = "",
    # All shards are killed after this time, so their logs get printed before the job itself times out.
    [int] $timeoutMinutes = 45)

$ErrorActionPreference = "Stop"

# Hot reload tests edit a view, which reloads the page in all browsers, so they run after everything else.
$exclusiveClasses = @("DotVVM.Samples.Tests.Feature.HotReloadTests")

# Approximate duration in seconds of the classes that wait a lot. The others are estimated from their test count.
# It only affects how evenly the shards are loaded.
$knownDurations = @{
    "DotVVM.Samples.Tests.Feature.PostbackConcurrencyTests" = 80
    "DotVVM.Samples.Tests.Control.TimerTests" = 70
    "DotVVM.Samples.Tests.Feature.RedirectTests" = 30
    "DotVVM.Samples.Tests.Feature.PostBackTests" = 28
    "DotVVM.Samples.Tests.Control.UpdateProgressTests" = 26
    "DotVVM.Samples.Tests.Feature.DataSetTests" = 25
    "DotVVM.Samples.Tests.Feature.ApiTests" = 23
    "DotVVM.Samples.Tests.Control.GridViewTests" = 21
}
$secondsPerTest = 0.6

function Get-TestClasses {
    $output = dotnet test $testAssembly --list-tests
    if ($LASTEXITCODE -ne 0) {
        throw "Listing the tests failed:`n$($output -join "`n")"
    }
    # test names are the indented lines
    $tests = @($output | Where-Object { $_ -match '^\s{4}\S' } | ForEach-Object { $_.Trim() })
    $classes = @{}
    foreach ($test in $tests) {
        if ($test -notmatch '^(?<class>DotVVM\.Samples\.Tests\.[\w.+]+)\.\w+(\(.*)?$') {
            throw "Cannot find the class of test '$test'."
        }
        $classes[$Matches["class"]]++
    }
    if ($classes.Count -eq 0) {
        throw "No tests found in '$testAssembly'."
    }
    return $classes
}

function Start-Shard([int] $index, [string] $name, [string[]] $classes) {
    $shardDir = Join-Path $workDir $name
    Copy-Item -Recurse (Split-Path $testAssembly) $shardDir

    $configPath = Join-Path $shardDir "seleniumconfig.json"
    $config = Get-Content -Raw $configPath
    if (-not $config.Contains("localhost:$samplesPort/")) {
        throw "'$configPath' does not use port $samplesPort."
    }
    $config.Replace("localhost:$samplesPort/", "localhost:$($samplesPort + $index)/") | Set-Content $configPath

    # The dot at the end prevents matching classes which only start with the same name
    $classFilter = ($classes | ForEach-Object { "FullyQualifiedName~$_." }) -join "|"
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new("dotnet")
    foreach ($argument in @(
        "test", (Join-Path $shardDir (Split-Path -Leaf $testAssembly)),
        "--filter", "($filter)&($classFilter)",
        "--logger", "trx;LogFileName=$name.trx",
        "--logger", "console;verbosity=normal",
        "--results-directory", $workDir,
        # The Selenium library runs one test at a time anyway. When xUnit starts several classes at once,
        # they sometimes fail with a NullReferenceException while the library is being initialized.
        "--", "xUnit.ParallelizeTestCollections=false")) {
        $startInfo.ArgumentList.Add($argument)
    }
    $startInfo.WorkingDirectory = $shardDir
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    if ($firstDisplay) {
        $startInfo.Environment["DISPLAY"] = ":$([int]$firstDisplay + $index)"
    }

    # Written to files, so there is something to print even if a leftover browser process keeps the streams open
    $process = [System.Diagnostics.Process]::Start($startInfo)
    $logs = @("out", "err" | ForEach-Object {
        [System.IO.FileStream]::new((Join-Path $workDir "$name.$_.log"), "Create", "Write", "ReadWrite", 1)
    })
    return @{
        Name = $name
        Process = $process
        Logs = $logs
        Copying = [System.Threading.Tasks.Task[]]@(
            $process.StandardOutput.BaseStream.CopyToAsync($logs[0]),
            $process.StandardError.BaseStream.CopyToAsync($logs[1]))
        Trx = Join-Path $workDir "$name.trx"
    }
}

# Prints the output of the shard. Returns an error message if some of its tests did not run.
# Failed tests are not an error here, they are reported from the TRX file.
function Wait-Shard($shard) {
    $remaining = [Math]::Max(0, ($deadline - [datetime]::UtcNow).TotalMilliseconds)
    $timedOut = -not $shard.Process.WaitForExit([int]$remaining)
    if ($timedOut) {
        Stop-Shard $shard
    }
    # Reads the rest of the output. This does not finish while a leftover browser process has the streams open,
    # but everything written by the exited test process is read almost immediately.
    [System.Threading.Tasks.Task]::WaitAll($shard.Copying, 1000) > $null
    $shard.Logs | ForEach-Object { $_.Flush() }

    Write-Host "::group::UI tests ($($shard.Name))"
    $shard.Logs | ForEach-Object { Get-Content $_.Name | Write-Host }
    Write-Host "::endgroup::"

    if ($timedOut) {
        return "Shard '$($shard.Name)' did not finish in $timeoutMinutes minutes."
    }
    $exitCode = $shard.Process.ExitCode
    if (-not (Test-Path $shard.Trx)) {
        return "Shard '$($shard.Name)' did not produce any results (exit code $exitCode)."
    }
    # When the test host crashes, the TRX file only contains the tests finished before the crash
    $summary = ([xml](Get-Content -Raw $shard.Trx)).TestRun.ResultSummary
    $aborted = @($summary.RunInfos.RunInfo | Where-Object { $_.Text -match "test run was aborted" })
    if ($aborted.Count -gt 0 -or ($exitCode -ne 0 -and [int]$summary.Counters.failed -eq 0)) {
        return "Shard '$($shard.Name)' crashed (exit code $exitCode)."
    }
}

function Stop-Shard($shard) {
    try {
        $shard.Process.Kill($true)
        $shard.Process.WaitForExit(10000) > $null
    }
    catch {
        Write-Host "Could not stop shard '$($shard.Name)': $_"
    }
}

# Merges the results into one file, so there is one report for the whole job.
function Merge-Trx([string[]] $paths, [string] $target) {
    $documents = @($paths | ForEach-Object { [xml](Get-Content -Raw $_) })
    $merged = $documents[0]
    $run = $merged.TestRun
    foreach ($document in ($documents | Select-Object -Skip 1)) {
        foreach ($section in "Results", "TestDefinitions", "TestEntries") {
            # the sections are missing when no tests were executed
            $source = $document.TestRun.GetElementsByTagName($section)[0]
            if (-not $source) {
                continue
            }
            $targetSection = $run.GetElementsByTagName($section)[0]
            if (-not $targetSection) {
                $targetSection = $merged.CreateElement($section, $run.NamespaceURI)
                $run.InsertBefore($targetSection, $run.GetElementsByTagName("ResultSummary")[0]) > $null
            }
            foreach ($node in $source.ChildNodes) {
                $targetSection.AppendChild($merged.ImportNode($node, $true)) > $null
            }
        }
        foreach ($attribute in $document.TestRun.ResultSummary.Counters.Attributes) {
            $counters = $run.ResultSummary.Counters
            $counters.SetAttribute($attribute.Name, [int]$counters.GetAttribute($attribute.Name) + [int]$attribute.Value)
        }
        if ($document.TestRun.ResultSummary.outcome -eq "Failed") {
            $run.ResultSummary.SetAttribute("outcome", "Failed")
        }
        if ([datetime]$document.TestRun.Times.finish -gt [datetime]$run.Times.finish) {
            $run.Times.SetAttribute("finish", $document.TestRun.Times.finish)
        }
    }
    $merged.Save($target)
    Write-Host "Merged $($run.ResultSummary.Counters.total) test results into '$target'."
}

New-Item -ItemType Directory -Force $resultsDir > $null
$resultsDir = (Resolve-Path $resultsDir).Path
$workDir = Join-Path $resultsDir "shards"
if (Test-Path $workDir) {
    Remove-Item -Recurse -Force $workDir
}
New-Item -ItemType Directory $workDir > $null

$testClasses = Get-TestClasses

# Longest first, always to the least loaded shard
$shards = @(1..$shardCount | ForEach-Object { @{ Load = 0.0; Classes = @() } })
$testClasses.Keys |
    Where-Object { $_ -notin $exclusiveClasses } |
    ForEach-Object { @{ Name = $_; Duration = $knownDurations[$_] ?? ($testClasses[$_] * $secondsPerTest) } } |
    Sort-Object -Property @{ Expression = { $_.Duration }; Descending = $true }, @{ Expression = { $_.Name } } |
    ForEach-Object {
        $shard = $shards | Sort-Object -Stable -Property { $_.Load } | Select-Object -First 1
        $shard.Load += $_.Duration
        $shard.Classes += $_.Name
    }

$running = @()
$problems = @()
$deadline = [datetime]::UtcNow.AddMinutes($timeoutMinutes)
try {
    for ($i = 0; $i -lt $shardCount; $i++) {
        Write-Host "Shard ${i}: $($shards[$i].Classes.Count) classes, estimated $([int]$shards[$i].Load) s"
        $running += Start-Shard $i "shard-$i" $shards[$i].Classes
    }
    $problems += $running | ForEach-Object { Wait-Shard $_ }

    if ([datetime]::UtcNow -lt $deadline) {
        $exclusive = Start-Shard 0 "exclusive" $exclusiveClasses
        $running += $exclusive
        $problems += Wait-Shard $exclusive
    }
    else {
        $problems += "There was no time left for $($exclusiveClasses -join ", ")."
    }
}
finally {
    $running | Where-Object { -not $_.Process.HasExited } | ForEach-Object { Stop-Shard $_ }
    $running | ForEach-Object { $_.Logs } | ForEach-Object { $_.Dispose() }
}

$trxFiles = @($running | ForEach-Object { $_.Trx } | Where-Object { Test-Path $_ })
if ($trxFiles.Count -gt 0) {
    Merge-Trx $trxFiles (Join-Path $resultsDir $trxName)
}

if ($problems) {
    throw "Some UI tests did not run. $($problems -join " ")"
}
