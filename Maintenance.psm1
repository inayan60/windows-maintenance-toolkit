#requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Test-RegularPath {
    param([Parameter(Mandatory)][string]$LiteralPath)
    # Check every ancestor, not only the final file: junctions can redirect a fixed path.
    $current = [IO.Path]::GetFullPath($LiteralPath)
    while ($current) {
        $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
        $parent = [IO.Path]::GetDirectoryName($current)
        if ($parent -eq $current) { break }
        $current = $parent
    }
    return $true
}

function Get-RollbackPolicy {
    param([int]$ExitCode, [string]$Output)
    if ($ExitCode -eq 1168) { return [pscustomobject]@{Safe=$true; Days=10} }
    if ($ExitCode -in 87,50) { return [pscustomobject]@{Safe=$true; Days=60} }
    if ($ExitCode -ne 0) { return [pscustomobject]@{Safe=$false; Days=0} }
    $matches = [regex]::Matches($Output, '(?im)^\s*Uninstall Window\s*:\s*(\d+)\s*$')
    if ($matches.Count -ne 1) { return [pscustomobject]@{Safe=$false; Days=0} }
    $days = [int]$matches[0].Groups[1].Value
    [pscustomobject]@{Safe=($days -ge 2 -and $days -le 60); Days=[Math]::Max(10,$days)}
}

function Get-EndpointInventory {
    param([ValidateSet('Cab','WindowsOld')][string]$Mode)
    if (-not $IsWindows) { throw 'Windows endpoint required.' }
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    $root = [IO.Path]::GetFullPath($env:SystemRoot).TrimEnd('\')
    if ($root -notmatch '^[A-Za-z]:\\Windows$') { throw 'Unsupported Windows root.' }
    $inventory = [ordered]@{
        ComputerName=$env:COMPUTERNAME; Version=[version]$os.Version; ProductType=[int]$os.ProductType
        SystemRoot=$root; PathSafe=$true; Items=@(); OldExists=$false
        ReferenceDate=[datetime]$os.InstallDate; RollbackCode=-1; RollbackOutput=''
    }
    if ($Mode -eq 'Cab') {
        $path = Join-Path $root 'Temp'
        $inventory.PathSafe = Test-RegularPath $path
        if ($inventory.PathSafe) {
            $inventory.Items = @(Get-ChildItem -LiteralPath $path -Filter 'cab_*' -Force -ErrorAction Stop |
                ForEach-Object { [pscustomobject]@{Path=$_.FullName; IsDirectory=$_.PSIsContainer;
                    Reparse=(($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)
                    Modified=$_.LastWriteTime; Length=if($_.PSIsContainer){0}else{$_.Length}} })
        }
    } else {
        $path = Join-Path ([IO.Path]::GetPathRoot($root)) 'Windows.old'
        $inventory.OldExists = Test-Path -LiteralPath $path
        if ($inventory.OldExists) {
            $inventory.PathSafe = Test-RegularPath $path
            $item = Get-Item -LiteralPath $path -Force
            $inventory.PathSafe = $inventory.PathSafe -and $item.PSIsContainer
            if ($item.CreationTime -gt $inventory.ReferenceDate) { $inventory.ReferenceDate=$item.CreationTime }
            # Read-only DISM query; never changes the uninstall context.
            $dism = Join-Path $root 'System32\dism.exe'
            $output = & $dism /Online /Get-OSUninstallWindow /English 2>&1
            $inventory.RollbackCode = $LASTEXITCODE
            $inventory.RollbackOutput = $output -join "`n"
        }
    }
    [pscustomobject]$inventory
}

function New-MaintenancePlan {
    param(
        [Parameter(Mandatory)]$Inventory,
        [Parameter(Mandatory)][ValidateSet('Cab','WindowsOld')][string]$Mode,
        [Parameter(Mandatory)][string]$ExpectedComputer,
        [datetime]$Now = (Get-Date)
    )
    $result = [ordered]@{ComputerName=$Inventory.ComputerName; Mode=$Mode; Status='CLEAN';
        Simulation=$true; Found=0; EligibleFiles=0; RemovedFiles=0; RemovedBytes=[long]0;
        RollbackDays=0; Items=@(); Detail=''}
    if ($Inventory.ComputerName -ine $ExpectedComputer) { $result.Status='SKIPPED_IDENTITY' }
    elseif ($Inventory.ProductType -ne 1 -or $Inventory.Version.Major -lt 10) { $result.Status='SKIPPED_OS' }
    elseif (-not $Inventory.PathSafe) { $result.Status='SKIPPED_PATH' }
    elseif ($Mode -eq 'Cab') {
        $result.Found = @($Inventory.Items).Count
        $temp = Join-Path $Inventory.SystemRoot 'Temp'
        $result.Items = @($Inventory.Items | Where-Object {
            -not $_.IsDirectory -and -not $_.Reparse -and $_.Modified -lt $Now.AddHours(-24) -and
            [IO.Path]::GetDirectoryName($_.Path) -ieq $temp -and [IO.Path]::GetFileName($_.Path) -like 'cab_*'
        })
        $result.EligibleFiles = $result.Items.Count
        if ($result.EligibleFiles) { $result.Status='READY' }
    } elseif ($Inventory.OldExists) {
        $result.Found=1
        $policy = Get-RollbackPolicy $Inventory.RollbackCode $Inventory.RollbackOutput
        $result.RollbackDays = $policy.Days
        if (-not $policy.Safe) { $result.Status='SKIPPED_ROLLBACK_CHECK' }
        elseif (($Now - $Inventory.ReferenceDate).TotalDays -le $policy.Days) { $result.Status='SKIPPED_ROLLBACK' }
        else {
            $result.Status='READY_MANUAL'
            $result.Detail='Rollback age gate passed; removal remains an operator task using Windows storage tools.'
        }
    }
    [pscustomobject]$result
}

function Remove-MaintenanceFile {
    param([Parameter(Mandatory)][string]$LiteralPath)
    Remove-Item -LiteralPath $LiteralPath -Force -ErrorAction Stop
    if (Test-Path -LiteralPath $LiteralPath) { throw 'File remains after deletion.' }
}

function Invoke-EndpointMaintenance {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact='High')]
    param(
        [Parameter(Mandatory)][ValidateSet('Cab','WindowsOld')][string]$Mode,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_.-]{0,252}$')][string]$ExpectedComputer,
        [switch]$Apply
    )
    if ($Apply -and $Mode -eq 'WindowsOld') { throw 'Windows.old is assessment-only; use Windows storage tools after approval.' }
    $mutex = [Threading.Mutex]::new($false, 'Local\PublicMaintenanceToolkit')
    $owned = $false
    try {
        $owned = $mutex.WaitOne(0)
        if (-not $owned) { throw 'Another maintenance call is running; no retry was started.' }
        $plan = New-MaintenancePlan -Inventory (Get-EndpointInventory $Mode) -Mode $Mode -ExpectedComputer $ExpectedComputer
        if (-not $Apply -or $plan.Status -ne 'READY') { return $plan }
        if (-not $PSCmdlet.ShouldProcess($ExpectedComputer, 'Permanently remove eligible cab_* files older than 24 hours')) { return $plan }
        $plan.Simulation=$false
        $plan.Status='CLEANED'
        foreach ($candidate in $plan.Items) {
            try {
                # Re-enumerate all guards immediately before each deletion. Never recurse or rewrite ACLs.
                $current = New-MaintenancePlan -Inventory (Get-EndpointInventory $Mode) -Mode $Mode -ExpectedComputer $ExpectedComputer
                if ($current.Status -ne 'READY') { $plan.Status='PARTIAL'; $plan.Detail='Safety state changed; stopped.'; break }
                $same = @($current.Items | Where-Object { $_.Path -ceq $candidate.Path -and $_.Modified -eq $candidate.Modified -and $_.Length -eq $candidate.Length })
                if ($same.Count -ne 1) { $plan.Status='PARTIAL'; $plan.Detail='File changed; stopped.'; break }
                Remove-MaintenanceFile -LiteralPath $candidate.Path
                $plan.RemovedFiles++
                $plan.RemovedBytes += $candidate.Length
            } catch {
                $plan.Status='PARTIAL'; $plan.Detail='Revalidation or deletion failed; confirmed removal counts retained; reconcile before retrying.'; break
            }
        }
        return $plan
    } finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

Export-ModuleMember -Function Get-RollbackPolicy, New-MaintenancePlan, Invoke-EndpointMaintenance
