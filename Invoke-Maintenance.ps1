#requires -Version 7.4
[CmdletBinding(SupportsShouldProcess, ConfirmImpact='High')]
param(
    [Parameter(Mandatory)][ValidateCount(1,20)][string[]]$Targets,
    [Parameter(Mandatory)][ValidateSet('Cab','WindowsOld')][string]$Mode,
    [switch]$Connect,
    [switch]$Apply
)
$ErrorActionPreference='Stop'
if ($Apply -and -not $Connect) { throw '-Apply requires explicit -Connect.' }
if ($Apply -and $Mode -eq 'WindowsOld') { throw 'Windows.old is assessment-only.' }
foreach ($target in $Targets) {
    if ($target -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,62}(\.[A-Za-z0-9][A-Za-z0-9-]{0,62})*$') { throw 'Use explicit DNS/computer names; no wildcards, AD discovery or address ranges.' }
}
$selected = @($Targets | Sort-Object -Unique)
if (-not $Connect) {
    foreach ($target in $selected) {
        [pscustomobject]@{Target=$target;Mode=$Mode;Status='PLANNED_OFFLINE';Simulation=$true;RemovedFiles=0}
    }
    return
}
$moduleText = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Maintenance.psm1') -Raw
foreach ($target in $selected) {
    if ($Apply -and -not $PSCmdlet.ShouldProcess($target, 'Connect and apply irreversible CAB cleanup')) { continue }
    $session = $null
    try {
        # Kerberos requires configured Windows remoting; never alter TrustedHosts or bypass TLS.
        $session = New-PSSession -ComputerName $target -Authentication Kerberos -ConfigurationName PowerShell.7 -ErrorAction Stop
        $result = Invoke-Command -Session $session -ArgumentList $moduleText,$Mode,($target.Split('.')[0]),([bool]$Apply) -ScriptBlock {
            param($text,$mode,$expected,$apply)
            Import-Module (New-Module -ScriptBlock ([scriptblock]::Create($text))) -Force
            Invoke-EndpointMaintenance -Mode $mode -ExpectedComputer $expected -Apply:$apply -Confirm:$false
        } -ErrorAction Stop
        $result | Select-Object ComputerName,Mode,Status,Simulation,Found,EligibleFiles,RemovedFiles,RemovedBytes,RollbackDays,Detail
    } catch {
        # Remoting errors may follow execution: never declare failure-to-start or retry automatically.
        [pscustomobject]@{Target=$target;Mode=$Mode;Status='UNKNOWN';Simulation=(-not $Apply);RemovedFiles=$null;Detail='Reconcile remote state before retrying.'}
    } finally {
        if ($session) { Remove-PSSession $session }
    }
}
