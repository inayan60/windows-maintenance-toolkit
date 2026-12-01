#requires -Version 7.4
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$root=Split-Path $PSScriptRoot -Parent
$module=Import-Module (Join-Path $root 'Maintenance.psm1') -Force -PassThru
$fixtureText=Get-Content (Join-Path $PSScriptRoot 'fixtures/inventory.json') -Raw
$now=[datetime]'2026-04-01T00:00:00'
$count=0
function Assert($Condition,[string]$Name) {
    if (-not $Condition) { throw "FAIL: $Name" }
    $script:count++
    Write-Output "PASS: $Name"
}
function Inventory {
    $value=$fixtureText | ConvertFrom-Json
    $value.Version=[version]$value.Version
    $value.ReferenceDate=[datetime]$value.ReferenceDate
    foreach ($item in $value.Items) { $item.Modified=[datetime]$item.Modified }
    return $value
}
function Plan($Inventory,[string]$Mode='Cab') {
    New-MaintenancePlan -Inventory $Inventory -Mode $Mode -ExpectedComputer 'endpoint.example.invalid' -Now $now
}
# Fail loudly if any test accidentally crosses the live operating-system/network boundary.
function New-PSSession { throw 'No network in tests.' }
function Invoke-Command { throw 'No remoting in tests.' }
function Get-CimInstance { throw 'No live inventory in tests.' }
function Remove-Item { throw 'No real deletion in tests.' }

$plan=Plan (Inventory)
Assert ($plan.Status -eq 'READY' -and $plan.EligibleFiles -eq 1 -and $plan.RemovedFiles -eq 0) 'CAB filters age, directory, reparse, filename and parent'
$i=Inventory;$i.ComputerName='wrong.example.invalid'
Assert ((Plan $i).Status -eq 'SKIPPED_IDENTITY') 'Identity is explicit'
$i=Inventory;$i.ProductType=3
Assert ((Plan $i).Status -eq 'SKIPPED_OS') 'Server OS excluded'
$i=Inventory;$i.Version=[version]'6.1'
Assert ((Plan $i).Status -eq 'SKIPPED_OS') 'Legacy OS excluded'
$i=Inventory;$i.PathSafe=$false
Assert ((Plan $i).Status -eq 'SKIPPED_PATH') 'Unsafe ancestor blocks maintenance'
$i=Inventory;$i.Items=@()
Assert ((Plan $i).Status -eq 'CLEAN') 'Empty inventory'
$i=Inventory;$i.Items=@($i.Items[0]);$i.Items[0].Modified=$now.AddHours(-24)
Assert ((Plan $i).Status -eq 'CLEAN') 'Exactly 24 hours is preserved'

$cases=@(
    @{Age=5;Code=0;Output='Uninstall Window : 10';Status='SKIPPED_ROLLBACK'},
    @{Age=15;Code=0;Output='Uninstall Window : 30';Status='SKIPPED_ROLLBACK'},
    @{Age=60;Code=0;Output='Uninstall Window : 60';Status='SKIPPED_ROLLBACK'},
    @{Age=61;Code=0;Output='Uninstall Window : 60';Status='READY_MANUAL'},
    @{Age=30;Code=1168;Output='';Status='READY_MANUAL'},
    @{Age=3;Code=1168;Output='';Status='SKIPPED_ROLLBACK'},
    @{Age=30;Code=87;Output='';Status='SKIPPED_ROLLBACK'},
    @{Age=61;Code=50;Output='';Status='READY_MANUAL'},
    @{Age=90;Code=5;Output='';Status='SKIPPED_ROLLBACK_CHECK'},
    @{Age=90;Code=0;Output='invalid';Status='SKIPPED_ROLLBACK_CHECK'},
    @{Age=90;Code=0;Output='Uninstall Window : 61';Status='SKIPPED_ROLLBACK_CHECK'},
    @{Age=90;Code=0;Output='Uninstall Window : 1';Status='SKIPPED_ROLLBACK_CHECK'},
    @{Age=90;Code=0;Output="Uninstall Window : 10`nUninstall Window : 20";Status='SKIPPED_ROLLBACK_CHECK'}
)
foreach ($case in $cases) {
    $i=Inventory;$i.ReferenceDate=$now.AddDays(-$case.Age);$i.RollbackCode=$case.Code;$i.RollbackOutput=$case.Output
    Assert ((Plan $i WindowsOld).Status -eq $case.Status) "Rollback: age=$($case.Age), code=$($case.Code), expected=$($case.Status)"
}
$i=Inventory;$i.OldExists=$false
Assert ((Plan $i WindowsOld).Status -eq 'CLEAN') 'Missing Windows.old is clean'

# Replace both live inventory and deletion inside the module before exercising Apply.
# No fixture source rewriting; the real cleanup function is never invoked.
$i=Inventory;$i.Items=@($i.Items[0])
& $module {
    param($inventory)
    $script:Fixture=$inventory
    $script:RemovalCalls=0
    $script:InventoryCalls=0
    $script:ChangeDuringApply=$false
    function script:Get-EndpointInventory {
        param($Mode)
        $script:InventoryCalls++
        if ($script:ChangeDuringApply -and $script:InventoryCalls -gt 1) { $script:Fixture.PathSafe=$false }
        $script:Fixture
    }
    function script:Remove-MaintenanceFile { param($LiteralPath);$script:RemovalCalls++ }
} $i
$r=Invoke-EndpointMaintenance -Mode Cab -ExpectedComputer 'endpoint.example.invalid'
Assert ($r.Simulation -and (& $module { $script:RemovalCalls }) -eq 0) 'Simulation is default; no deletion adapter called'
$r=Invoke-EndpointMaintenance -Mode Cab -ExpectedComputer 'endpoint.example.invalid' -Apply -WhatIf
Assert ($r.Simulation -and (& $module { $script:RemovalCalls }) -eq 0) 'WhatIf keeps simulation'
$r=Invoke-EndpointMaintenance -Mode Cab -ExpectedComputer 'endpoint.example.invalid' -Apply -Confirm:$false
Assert ($r.Status -eq 'CLEANED' -and $r.RemovedFiles -eq 1 -and (& $module { $script:RemovalCalls }) -eq 1) 'Apply exercises only fake deletion adapter'
& $module { $script:InventoryCalls=0;$script:ChangeDuringApply=$true;$script:RemovalCalls=0 }
$r=Invoke-EndpointMaintenance -Mode Cab -ExpectedComputer 'endpoint.example.invalid' -Apply -Confirm:$false
Assert ($r.Status -eq 'PARTIAL' -and (& $module { $script:RemovalCalls }) -eq 0) 'Revalidation stops changed safety state'
$blocked=$false
try { Invoke-EndpointMaintenance -Mode WindowsOld -ExpectedComputer 'endpoint.example.invalid' -Apply -Confirm:$false } catch { $blocked=$true }
Assert $blocked 'Windows.old Apply cannot recurse or destroy rollback'

# The third inventory read fails: initial plan, first-file check, then second-file check.
$i=Inventory
$first=$i.Items[0]
$second=$first.PSObject.Copy();$second.Path='C:\Windows\Temp\cab_second';$second.Length=512
$third=$first.PSObject.Copy();$third.Path='C:\Windows\Temp\cab_third';$third.Length=1024
$i.Items=@($first,$second,$third)
& $module {
    param($inventory)
    $script:Fixture=$inventory
    $script:RemovalCalls=0
    $script:InventoryCalls=0
    function script:Get-EndpointInventory {
        param($Mode)
        $script:InventoryCalls++
        if ($script:InventoryCalls -ge 3) { throw 'Synthetic CIM/filesystem inventory failure.' }
        $script:Fixture
    }
} $i
$r=Invoke-EndpointMaintenance -Mode Cab -ExpectedComputer 'endpoint.example.invalid' -Apply -Confirm:$false
Assert ($r.Status -eq 'PARTIAL' -and -not $r.Simulation -and $r.RemovedFiles -eq 1 -and $r.RemovedBytes -eq 256) 'Inventory failure preserves confirmed removal counts'
Assert ((& $module { $script:InventoryCalls }) -eq 3 -and (& $module { $script:RemovalCalls }) -eq 1) 'Inventory failure stops immediately without retry or further deletion'

$orchestrator=Join-Path $root 'Invoke-Maintenance.ps1'
$result=@(& $orchestrator -Targets 'endpoint.example.invalid','endpoint.example.invalid' -Mode Cab)
Assert ($result.Count -eq 1 -and $result[0].Status -eq 'PLANNED_OFFLINE') 'Orchestrator offline default deduplicates exact targets'
$blocked=$false
try { & $orchestrator -Targets '*' -Mode Cab } catch { $blocked=$true }
Assert $blocked 'Wildcard fleet selection rejected'
$blocked=$false
try { & $orchestrator -Targets 'endpoint.example.invalid' -Mode Cab -Apply } catch { $blocked=$true }
Assert $blocked 'Apply requires Connect'
$result=@(& $orchestrator -Targets 'endpoint.example.invalid' -Mode Cab -Connect)
Assert ($result[0].Status -eq 'UNKNOWN') 'Mock remoting failure is unknown, never retried'

# Exercise ancestor guard using a fake file hierarchy only.
$safe=& $module {
    function Get-Item {
        param($LiteralPath,[switch]$Force)
        [pscustomobject]@{Attributes=if($LiteralPath -eq 'C:\Windows'){[IO.FileAttributes]::ReparsePoint}else{[IO.FileAttributes]::Directory}}
    }
    Test-RegularPath 'C:\Windows\Temp'
}
Assert (-not $safe) 'Ancestor reparse point detected without filesystem access'

$files=@('Maintenance.psm1','Invoke-Maintenance.ps1','Demo.ps1','tests/Run-Tests.ps1')
foreach ($file in $files) {
    $tokens=$null;$errors=$null
    [void][Management.Automation.Language.Parser]::ParseFile((Join-Path $root $file),[ref]$tokens,[ref]$errors)
    Assert ($errors.Count -eq 0) "PowerShell AST parses: $file"
}
Write-Output "RESULT: $count assertions passed; no real cleanup, AD, native DISM or network operations."
