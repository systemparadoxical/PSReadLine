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
            $pasteHistory = Microsoft.PowerShell.Core\Get-History -Count 1 -ErrorAction Stop
            [Microsoft.PowerShell.PSConsoleReadLine]::AssessPasteSubmission(
                $host.Runspace, $lastRunStatus, $pasteHistory, $pasteErrors)
        }
        catch
        {
            # The old false-status guard remains active if classification fails.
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
            [Microsoft.PowerShell.PSConsoleReadLine]::RememberPasteSubmission(
                $host.Runspace, $line, $pasteHistory, [object[]] @($global:Error), $ignoreCmdlet)
        }
        catch
        {
            # No snapshot: the original fail-closed behavior applies.
            [Microsoft.PowerShell.PSConsoleReadLine]::RememberPasteSubmission(
                $null, $line, $null, $null, $null)
        }
    }
    return $line
}
