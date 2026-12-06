function PSConsoleHostReadLine
{
    [System.Diagnostics.DebuggerHidden()]
    param()

    ## Get the execution status of the last accepted user input.
    ## This needs to be done as the first thing because any script run will flush $?.
    $lastRunStatus = $?
    Microsoft.PowerShell.Core\Set-StrictMode -Off
    if ([Microsoft.PowerShell.PSConsoleReadLine]::HasPendingPasteSubmission)
    {
        try
        {
            # Snapshot before any diagnostic cmdlet changes automatic variables.
            $pasteErrors = [object[]] @($global:Error)
            $nativeExit = if ($global:LASTEXITCODE -is [int]) { $global:LASTEXITCODE } else { $null }
            $pasteHistory = Microsoft.PowerShell.Core\Get-History -Count 1 -ErrorAction Stop
            [Microsoft.PowerShell.PSConsoleReadLine]::AssessPasteSubmission(
                $host.Runspace, $lastRunStatus, $pasteHistory, $pasteErrors, $nativeExit)
        }
        catch
        {
            # The old false-status guard remains active if classification fails.
            [Microsoft.PowerShell.PSConsoleReadLine]::ReportPasteEvidenceFailure(
                'Assess', $_.Exception.GetType().Name)
        }
    }

    $line = [Microsoft.PowerShell.PSConsoleReadLine]::ReadLine($host.Runspace, $ExecutionContext, $lastRunStatus)
    if ([Microsoft.PowerShell.PSConsoleReadLine]::HasPendingPasteSubmission)
    {
        try
        {
            $pasteHistory = Microsoft.PowerShell.Core\Get-History -Count 1 -ErrorAction Stop
            $ignoreCmdlet = $null
            $ignoreName = [Microsoft.PowerShell.PasteExecutionClassifier]::GetIgnoreCandidate($line)
            if ($ignoreName)
            {
                # No discovery/autoload of modules just to classify a paste.
                $resolved = Microsoft.PowerShell.Core\Get-Command -Name $ignoreName -ListImported -ErrorAction Ignore
                if ($resolved -is [System.Management.Automation.CmdletInfo]) { $ignoreCmdlet = $resolved }
            }
            $nativePreference = if ($global:PSNativeCommandUseErrorActionPreference -is [bool]) {
                $global:PSNativeCommandUseErrorActionPreference
            } else { $null }
            $nativeCommand = $null
            if ($nativePreference -eq $false) {
                $nativeName = [Microsoft.PowerShell.PasteExecutionClassifier]::GetNativeCandidate($line)
                if ($nativeName) {
                    $resolved = Microsoft.PowerShell.Core\Get-Command -Name $nativeName -ListImported -ErrorAction Ignore
                    if ($resolved -is [System.Management.Automation.ApplicationInfo]) { $nativeCommand = $resolved }
                }
            }
            [Microsoft.PowerShell.PSConsoleReadLine]::RememberPasteSubmission(
                $host.Runspace, $line, $pasteHistory, [object[]] @($global:Error), $ignoreCmdlet,
                $nativePreference, $nativeCommand)
        }
        catch
        {
            # No snapshot: the original fail-closed behavior applies.
            [Microsoft.PowerShell.PSConsoleReadLine]::ReportPasteEvidenceFailure(
                'Remember', $_.Exception.GetType().Name)
            [Microsoft.PowerShell.PSConsoleReadLine]::RememberPasteSubmission(
                $null, $line, $null, $null, $null, $null, $null)
        }
    }
    return $line
}
