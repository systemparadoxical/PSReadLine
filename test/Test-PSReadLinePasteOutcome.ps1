# Run in a fresh noninteractive pwsh from the repo root, before deploying.
# Compiles the actual classifier alone and uses a real, isolated PowerShell
# runspace with AddToHistory enabled. No commands run in your interactive session.
[CmdletBinding()]
param(
    [string]$Repo = (Get-Location).Path,
    [switch]$IncludeWindowsCim
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$source = Join-Path $Repo 'PSReadLine/PasteExecutionClassifier.cs'
if (!(Test-Path -LiteralPath $source -PathType Leaf)) { throw "Missing $source; use the dev worktree containing the classifier." }
if ('Microsoft.PowerShell.PasteExecutionClassifier' -as [type]) {
    throw 'The classifier is already loaded. Run this in a fresh noninteractive pwsh to test the exact source.'
}
Add-Type -Path $source -ErrorAction Stop

function Invoke-Query([string]$Text) {
    $p = $rs.CreatePipeline($Text, $false)
    try { $p.Invoke() } finally { $p.Dispose() }
}
function Get-LastHistory {
    Invoke-Query 'Microsoft.PowerShell.Core\Get-History -Count 1 -ErrorAction Stop'
}
function Get-ErrorSnapshot {
    # Return an array as a single object, including when empty.
    ,([object[]] @($rs.SessionStateProxy.GetVariable('Error')))
}

$missing = 'psrl_missing_' + [Guid]::NewGuid().ToString('N')
$cases = @(
    @{ Name='Success'; Text='Write-Output 42'; Continue=$true },
    @{ Name='Missing process: ordinary error'; Text="Get-Process $missing"; Continue=$false },
    @{ Name='Missing process: SilentlyContinue'; Text="Get-Process $missing -ErrorAction SilentlyContinue"; Continue=$true; Explicit=$true },
    @{ Name='Repeated suppressed error (stale-record check)'; Text="Get-Process $missing -ErrorAction SilentlyContinue"; Continue=$true; Explicit=$true },
    @{ Name='Comment after suppressed error, inherited false status'; Text='# Connectivity through different addresses'; Continue=$true; ForceStatus=$false; ExpectedDecision='ContinueNoOperation' },
    @{ Name='Block comment and whitespace, inherited false status'; Text="<# comment #>`n  "; Continue=$true; ForceStatus=$false; ExpectedDecision='ContinueNoOperation' },
    @{ Name='Blank submission, inherited false status'; Text='   '; Continue=$true; ForceStatus=$false; ExpectedDecision='ContinueNoOperation' },
    @{ Name='Executable input with inherited false status'; Text="Get-Process $missing"; Continue=$false; ForceStatus=$false },
    @{ Name='Suppressed error: alias/colon/quotes'; Text="Get-Process $missing -ea:'SilentlyContinue'"; Continue=$true; Explicit=$true },
    @{ Name='Missing process: explicit Continue'; Text="Get-Process $missing -ErrorAction Continue"; Continue=$true; Explicit=$true },
    @{ Name='Missing process: Ignore'; Text="Get-Process $missing -ErrorAction Ignore"; Continue=$true },
    @{ Name='Missing process: Stop'; Text="Get-Process $missing -ErrorAction Stop"; Continue=$false },
    @{ Name='Suppressed lookup piped to Select-Object'; Text="Get-Process $missing -EA SilentlyContinue |`n    Select-Object Name, Id"; Continue=$true },
    @{ Name='Unsuppressed lookup in pipeline'; Text="Get-Process $missing | Select-Object Name, Id"; Continue=$false },
    @{ Name='Pipeline with unrelated unsuppressed error'; Text="Get-Process -Name '$missing', '$([System.Diagnostics.Process]::GetCurrentProcess().ProcessName)' -EA SilentlyContinue | ForEach-Object { Write-Error 'downstream' }"; Continue=$false },
    @{ Name='Pipeline binding failure'; Text="Get-Process -Id not-an-int -EA SilentlyContinue | Select-Object Name"; Continue=$false },
    @{ Name='Missing drive: SilentlyContinue'; Text="Get-PSDrive -Name $missing -ErrorAction SilentlyContinue"; Continue=$true; Explicit=$true },
    @{ Name='Missing drive: ordinary error'; Text="Get-PSDrive -Name $missing"; Continue=$false },
    @{ Name='Missing drive: Stop'; Text="Get-PSDrive -Name $missing -ErrorAction Stop"; Continue=$false },
    @{ Name='Binding failure with suppression'; Text='Get-Process -Id definitely-not-an-int -ErrorAction SilentlyContinue'; Continue=$false },
    @{ Name='Unknown command with suppression'; Text="${missing}-Command -ErrorAction SilentlyContinue"; Continue=$false },
    @{ Name='Parser error'; Text='!!!!!!~'; Continue=$false },
    @{ Name='Terminating throw'; Text="throw 'psrl test'"; Continue=$false },
    @{ Name='Compound input: unrelated unsuppressed failure'; Text="Get-Process $missing -ErrorAction SilentlyContinue; Get-Process $missing"; Continue=$false },
    @{ Name='Literal text resembling ErrorAction'; Text="Get-Process '-ErrorAction SilentlyContinue'"; Continue=$false },
    @{ Name='Handled failure'; Text="try { throw 'handled' } catch { Write-Output 'handled' }"; Continue=$true },
    @{ Name='Interrupted pipeline'; Text='Start-Sleep -Seconds 20'; Continue=$false; Interrupt=$true }
)
$nativeText = if ($IsWindows) { 'cmd.exe /d /c exit 13' } else { "/bin/sh -c 'exit 13'" }
# Write a real stderr message as well as returning a nonzero exit code.
$nativeStderr = if ($IsWindows) { 'cmd.exe /d /c "echo psrl-test 1>&2 & exit /b 13"' } else { "/bin/sh -c 'echo psrl-test >&2; exit 13'" }
$cases += @(
    @{ Name='Native nonzero exit: preference false'; Text=$nativeText; Continue=$true; NativePreference=$false; Native=$true },
    @{ Name='Native nonzero exit: preference true'; Text=$nativeText; Continue=$false; NativePreference=$true },
    @{ Name='Native stderr: preference false, EAP Stop'; Text=$nativeStderr; Continue=$true; NativePreference=$false; Native=$true; EAP='Stop' },
    @{ Name='Native stderr redirected to null'; Text=($nativeStderr + ' 2>$null'); Continue=$true; NativePreference=$false; Native=$true; EAP='Stop' },
    @{ Name='Native stderr redirected, success tail'; Text=($nativeStderr + ' 2>$null; $null'); Continue=$true; NativePreference=$false; EAP='Stop' },
    @{ Name='Native stderr visible, success tail'; Text=($nativeStderr + '; $null'); Continue=$true; NativePreference=$false; EAP='Stop' },
    @{ Name='Native stderr redirected: preference true'; Text=($nativeStderr + ' 2>$null'); Continue=$false; NativePreference=$true },
    @{ Name='Native stderr redirected: preference true, EAP Stop'; Text=($nativeStderr + ' 2>$null'); Continue=$false; NativePreference=$true; EAP='Stop' }
)

$rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
$results = [Collections.Generic.List[object]]::new()
try {
    $rs.Open()
    # Load the management module in the isolated runspace so the Ignore test
    # can use the same -ListImported check as the console integration.
    $null = Invoke-Query 'Microsoft.PowerShell.Core\Import-Module Microsoft.PowerShell.Management -ErrorAction Stop'
    if ($IncludeWindowsCim) {
        if (!$IsWindows) { throw '-IncludeWindowsCim requires Windows.' }
        # Read-only discovery. Pick a currently unused port and drive letter,
        # never create/remove a listener, volume, partition or PSDrive.
        $ports = @(Invoke-Query 'Get-NetTCPConnection -State Listen -ErrorAction Stop | Select-Object -ExpandProperty LocalPort')
        $unusedPort = 49152..65535 | Where-Object { $_ -notin $ports } | Select-Object -First 1
        if ($null -eq $unusedPort) { throw 'No unused high TCP port for the regression.' }
        $letters = @(Invoke-Query 'Get-Volume -ErrorAction Stop | Select-Object -ExpandProperty DriveLetter')
        $unusedLetter = [char[]]'ZYXWVUTSRQPONMLKJIHGFED' | Where-Object { $_ -notin $letters } | Select-Object -First 1
        if ($null -eq $unusedLetter) { throw 'No unused volume letter for the regression.' }
        $cases += @(
            @{ Name='CIM: missing listener, suppressed'; Text="Get-NetTCPConnection -LocalPort $unusedPort -State Listen -EA SilentlyContinue"; Continue=$true; EAP='Stop' },
            @{ Name='CIM: missing listener, suppressed pipeline'; Text="Get-NetTCPConnection -LocalPort $unusedPort -State Listen -EA SilentlyContinue |`n    Select-Object LocalAddress, LocalPort, OwningProcess"; Continue=$true; EAP='Stop' },
            @{ Name='CIM: missing listener, unsuppressed pipeline'; Text="Get-NetTCPConnection -LocalPort $unusedPort -State Listen | Select-Object LocalPort"; Continue=$false; EAP='Stop' },
            @{ Name='CIM: missing volume, suppressed'; Text="Get-Volume -DriveLetter $unusedLetter -EA SilentlyContinue"; Continue=$true; EAP='Stop' },
            @{ Name='CIM: missing volume, suppressed pipeline'; Text="Get-Volume -DriveLetter $unusedLetter -EA SilentlyContinue | Select-Object DriveLetter, Size"; Continue=$true; EAP='Stop' }
        )
    }
    foreach ($case in $cases) {
        $rs.SessionStateProxy.SetVariable('ErrorActionPreference', $(if ($case.ContainsKey('EAP')) { $case.EAP } else { 'Continue' }))
        $prior = Get-LastHistory
        $priorId = if ($null -eq $prior) { [long]0 } else { [long]$prior.Id }
        $ignoreCmdlet = $null
        $candidate = [Microsoft.PowerShell.PasteExecutionClassifier]::GetIgnoreCandidate($case.Text)
        if ($candidate) {
            $resolved = Invoke-Query "Microsoft.PowerShell.Core\Get-Command -Name '$candidate' -ListImported -ErrorAction Ignore"
            if ($resolved -is [System.Management.Automation.CmdletInfo]) { $ignoreCmdlet = $resolved }
        }
        $nativePreference = $null
        $nativeCommand = $null
        if ($case.ContainsKey('NativePreference')) {
            $nativePreference = $case.NativePreference
            $rs.SessionStateProxy.SetVariable('PSNativeCommandUseErrorActionPreference', $nativePreference)
            $nativeName = [Microsoft.PowerShell.PasteExecutionClassifier]::GetNativeCandidate($case.Text)
            if ($nativeName) {
                $resolvedNative = Invoke-Query "Microsoft.PowerShell.Core\Get-Command -Name '$nativeName' -ListImported -ErrorAction Ignore"
                if ($resolvedNative -is [System.Management.Automation.ApplicationInfo]) { $nativeCommand = $resolvedNative }
            }
        }
        $before = Get-ErrorSnapshot
        $p = $null
        $state = 'NoPipeline'
        $invokeException = $null
        try {
            $p = $rs.CreatePipeline($case.Text, $true)
            if ($case.ContainsKey('Interrupt')) {
                $p.Input.Close()
                $p.InvokeAsync()
                $deadline = [DateTime]::UtcNow.AddSeconds(5)
                while ($p.PipelineStateInfo.State -eq 'NotStarted' -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 10 }
                Start-Sleep -Milliseconds 150
                $p.Stop()
                if ($p.PipelineStateInfo.State -ne 'Stopped') { throw 'Failed to simulate a stopped pipeline.' }
            } else {
                $null = $p.Invoke()
            }
        } catch {
            $invokeException = $_.Exception.GetType().Name
        } finally {
            if ($p) { $state = [string]$p.PipelineStateInfo.State; $p.Dispose() }
        }
        # The query is a non-history pipeline, preserving the runspace's $?;
        # capture the status before running any other query.
        $status = Invoke-Query '$?'
        if ($status -isnot [bool]) { throw "Unexpected status result: $status" }
        $after = Get-ErrorSnapshot
        $history = Get-LastHistory
        $nativeExit = $rs.SessionStateProxy.GetVariable('LASTEXITCODE')
        # The isolated runspace may reset $? for a comment when ConsoleHost
        # does not. Explicitly reproduce that observed host input.
        $classifierStatus = if ($case.ContainsKey('ForceStatus')) { $case.ForceStatus } else { $status }
        $decision = [Microsoft.PowerShell.PasteExecutionClassifier]::Classify(
            $case.Text, $priorId, $classifierStatus, $history, $before, $after, $ignoreCmdlet,
            $nativePreference, $nativeCommand, $nativeExit)
        $continued = ![Microsoft.PowerShell.PasteExecutionClassifier]::ShouldDiscard($decision)
        $pass = $continued -eq $case.Continue
        if ($case.ContainsKey('ExpectedDecision')) {
            $pass = $pass -and $decision.ToString() -eq $case.ExpectedDecision
        }
        if ($case.ContainsKey('Explicit')) {
            $pass = $pass -and !$status -and $decision.ToString() -eq 'ContinueExplicitErrorAction'
        }
        if ($case.ContainsKey('Native')) {
            $pass = $pass -and !$status -and $decision.ToString() -eq 'ContinueNativeExit'
        }
        if ($case.ContainsKey('Interrupt')) {
            $pass = $pass -and $state -eq 'Stopped' -and $decision.ToString() -eq 'StopInterrupted'
        }
        $latest = if ($after.Count) { $after[0] } else { $null }
        $results.Add([pscustomobject]@{
            Test = $case.Name; Pass = $pass; Status = $classifierStatus; Pipeline = $state
            History = if ($history) { "$($history.Id):$($history.ExecutionStatus)" } else { 'None' }
            Decision = [string]$decision
            ErrorId = if ($latest -is [System.Management.Automation.ErrorRecord]) { $latest.FullyQualifiedErrorId } else { $null }
            ErrorHistoryId = if ($latest -is [System.Management.Automation.ErrorRecord] -and $latest.InvocationInfo) { $latest.InvocationInfo.HistoryId } else { $null }
            ErrorHasStack = if ($latest -is [System.Management.Automation.ErrorRecord]) { [bool]$latest.Exception.StackTrace } else { $null }
            InvocationException = $invokeException
        })
    }
} finally { $rs.Dispose() }
$results | Format-Table Test, Pass, Status, Pipeline, Decision -AutoSize
$failed = @($results | Where-Object { !$_.Pass })
if ($failed.Count) {
    $failed | Format-List *
    throw "$($failed.Count) classifier case(s) failed. Do not deploy yet."
}
Write-Host "Passed all $($results.Count) real-runspace classifier cases." -ForegroundColor Green
