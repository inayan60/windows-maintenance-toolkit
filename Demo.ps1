#requires -Version 7.4
# Offline demonstration: deserialize only synthetic data; never query this endpoint.
$ErrorActionPreference='Stop'
Import-Module (Join-Path $PSScriptRoot 'Maintenance.psm1') -Force
$inventory=Get-Content (Join-Path $PSScriptRoot 'tests/fixtures/inventory.json') -Raw | ConvertFrom-Json
$inventory.Version=[version]$inventory.Version
$inventory.ReferenceDate=[datetime]$inventory.ReferenceDate
foreach ($item in $inventory.Items) { $item.Modified=[datetime]$item.Modified }
foreach ($mode in 'Cab','WindowsOld') {
    New-MaintenancePlan -Inventory $inventory -Mode $mode -ExpectedComputer 'endpoint.example.invalid' -Now ([datetime]'2026-04-01') |
        Select-Object ComputerName,Mode,Status,Simulation,EligibleFiles,RollbackDays,RemovedFiles
}
