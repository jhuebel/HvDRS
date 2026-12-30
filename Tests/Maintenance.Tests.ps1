BeforeAll {
    . "$PSScriptRoot\Helpers\New-TestObjects.ps1"

    # Stub every cluster/Hyper-V cmdlet these functions call so tests run without
    # FailoverClusters/Hyper-V installed — mirrors the stubbing pattern used in
    # Tests/Invoke-HvDRS.Tests.ps1.
    # Loaded first for its evacuation-order/affinity-companion helpers; the
    # Find-EvacuationDestination stub below then replaces the real selector.
    . "$PSScriptRoot\..\Functions\Private\Find-EvacuationDestination.ps1"
    function Get-HvDRSDataRoot { 'TestDrive:\' }
    function Get-Cluster { [PSCustomObject]@{ Name = 'TEST-CLUSTER' } }
    function Get-AffinityRuleSet { param($Path, $ClusterName) ,@() }
    function Get-ClusterSnapshot { param($ClusterName, $SampleCount, $SampleIntervalSeconds) New-Snapshot }
    function Find-EvacuationDestination {
        param($VM, $Snapshot, $ExcludeNode, $RuleSet, $CpuWeight, $MemoryWeight,
              $MaxDestinationNetworkUtil, $DestinationMemoryReserveMB,
              $SoftRuleViolationPenalty, $RuleComplianceBonus, $ClusterName)
    }
    function Move-ClusterVirtualMachineRole { param($Cluster, $Name, $Node, $MigrationType) }
    function Suspend-ClusterNode { param($Cluster, $Name) }
    function Resume-ClusterNode { param($Cluster, $Name) }
    function Get-ClusterNode { param($Cluster) }
    function Get-ClusterGroup { param($Cluster) @() }

    . "$PSScriptRoot\..\Functions\Public\Maintenance.ps1"
}

Describe 'Enter-HvDRSNodeMaintenance' {

    It 'reports no VMs to evacuate and pauses the node when it is already empty' {
        Mock Get-ClusterSnapshot { New-Snapshot -Nodes @(New-HostMetrics -Name 'NODE1') -VMs @() }
        Mock Suspend-ClusterNode { }

        $result = Enter-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE1' -Confirm:$false

        $result.AllPlaced  | Should -BeTrue
        $result.NodePaused | Should -BeTrue
        $result.Evacuated.Count | Should -Be 0
        Should -Invoke Suspend-ClusterNode -Times 1
    }

    It 'migrates each VM on the node to its found destination and pauses the node' {
        $vm1 = New-VmMetrics -Name 'VM1' -HostNode 'NODE1'
        Mock Get-ClusterSnapshot { New-Snapshot -Nodes @(New-HostMetrics -Name 'NODE1'), (New-HostMetrics -Name 'NODE2') -VMs @($vm1) }
        Mock Find-EvacuationDestination { [PSCustomObject]@{ VMName = 'VM1'; DestinationNode = 'NODE2'; ProjectedScore = 90.0 } }
        Mock Move-ClusterVirtualMachineRole { }
        Mock Suspend-ClusterNode { }

        $result = Enter-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE1' -Confirm:$false

        $result.AllPlaced  | Should -BeTrue
        $result.NodePaused | Should -BeTrue
        $result.Evacuated[0].Succeeded       | Should -BeTrue
        $result.Evacuated[0].DestinationNode | Should -Be 'NODE2'
        Should -Invoke Move-ClusterVirtualMachineRole -Times 1 -ParameterFilter { $Name -eq 'VM1' -and $Node -eq 'NODE2' }
        Should -Invoke Suspend-ClusterNode -Times 1
    }

    It 'does NOT pause the node when a VM has no valid destination' {
        $vm1 = New-VmMetrics -Name 'VM1' -HostNode 'NODE1'
        Mock Get-ClusterSnapshot { New-Snapshot -Nodes @(New-HostMetrics -Name 'NODE1') -VMs @($vm1) }
        Mock Find-EvacuationDestination { $null }
        Mock Suspend-ClusterNode { }

        $result = Enter-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE1' -WarningAction SilentlyContinue

        $result.AllPlaced  | Should -BeFalse
        $result.NodePaused | Should -BeFalse
        $result.Evacuated[0].Succeeded | Should -BeFalse
        Should -Invoke Suspend-ClusterNode -Times 0
    }

    It 'does NOT pause the node when a migration fails' {
        $vm1 = New-VmMetrics -Name 'VM1' -HostNode 'NODE1'
        Mock Get-ClusterSnapshot { New-Snapshot -Nodes @(New-HostMetrics -Name 'NODE1'), (New-HostMetrics -Name 'NODE2') -VMs @($vm1) }
        Mock Find-EvacuationDestination { [PSCustomObject]@{ VMName = 'VM1'; DestinationNode = 'NODE2'; ProjectedScore = 90.0 } }
        Mock Move-ClusterVirtualMachineRole { throw 'live migration failed' }
        Mock Suspend-ClusterNode { }

        $result = Enter-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE1' -WarningAction SilentlyContinue -Confirm:$false

        $result.AllPlaced  | Should -BeFalse
        $result.NodePaused | Should -BeFalse
        Should -Invoke Suspend-ClusterNode -Times 0
    }

    It '-WhatIf previews without migrating or pausing' {
        $vm1 = New-VmMetrics -Name 'VM1' -HostNode 'NODE1'
        Mock Get-ClusterSnapshot { New-Snapshot -Nodes @(New-HostMetrics -Name 'NODE1'), (New-HostMetrics -Name 'NODE2') -VMs @($vm1) }
        Mock Find-EvacuationDestination { [PSCustomObject]@{ VMName = 'VM1'; DestinationNode = 'NODE2'; ProjectedScore = 90.0 } }
        Mock Move-ClusterVirtualMachineRole { }
        Mock Suspend-ClusterNode { }

        $result = Enter-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE1' -WhatIf

        Should -Invoke Move-ClusterVirtualMachineRole -Times 0
        Should -Invoke Suspend-ClusterNode -Times 0
    }
}

Describe 'Enter-HvDRSNodeMaintenance maintenance lock' {

    BeforeEach {
        Mock Get-ClusterSnapshot { New-Snapshot -Nodes @(New-HostMetrics -Name 'NODE1') -VMs @() }
        Mock Suspend-ClusterNode { }
    }

    It 'enables and disables the HVDRS maintenance lock around a real evacuation' {
        Mock Get-HvDRSMaintenanceStatus { [PSCustomObject]@{ MaintenanceActive = $false } }
        Mock Enable-HvDRSMaintenance { }
        Mock Disable-HvDRSMaintenance { }

        Enter-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE1' -Confirm:$false | Out-Null

        Should -Invoke Enable-HvDRSMaintenance -Times 1
        Should -Invoke Disable-HvDRSMaintenance -Times 1
    }

    It 'leaves an already-active maintenance window alone (neither enables nor disables it)' {
        Mock Get-HvDRSMaintenanceStatus { [PSCustomObject]@{ MaintenanceActive = $true } }
        Mock Enable-HvDRSMaintenance { }
        Mock Disable-HvDRSMaintenance { }

        Enter-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE1' -Confirm:$false | Out-Null

        Should -Invoke Enable-HvDRSMaintenance -Times 0
        Should -Invoke Disable-HvDRSMaintenance -Times 0
    }

    It 'never actually creates the lock under -WhatIf, so nothing is released afterward' {
        Mock Get-HvDRSMaintenanceStatus { [PSCustomObject]@{ MaintenanceActive = $false } }
        Mock Enable-HvDRSMaintenance { }
        Mock Disable-HvDRSMaintenance { }

        Enter-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE1' -WhatIf | Out-Null

        Should -Invoke Enable-HvDRSMaintenance -ParameterFilter { $WhatIf -eq $true }
        Should -Invoke Disable-HvDRSMaintenance -Times 0
    }

    It 'still releases the lock it created even if evacuation throws unexpectedly' {
        Mock Get-HvDRSMaintenanceStatus { [PSCustomObject]@{ MaintenanceActive = $false } }
        Mock Enable-HvDRSMaintenance { }
        Mock Disable-HvDRSMaintenance { }
        Mock Get-ClusterSnapshot { throw 'cluster unreachable' }

        { Enter-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE1' -Confirm:$false } | Should -Throw

        Should -Invoke Disable-HvDRSMaintenance -Times 1
    }
}

Describe 'Enter-HvDRSNodeMaintenance other cluster roles' {

    It 'reports a non-VM role left on the node without blocking the pause' {
        Mock Get-ClusterSnapshot { New-Snapshot -Nodes @(New-HostMetrics -Name 'NODE1') -VMs @() }
        Mock Suspend-ClusterNode { }
        Mock Get-ClusterGroup {
            @([PSCustomObject]@{ Name = 'File Share Witness'; OwnerNode = [PSCustomObject]@{ Name = 'NODE1' }; GroupType = 'GenericService' })
        }

        $result = Enter-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE1' -Confirm:$false -WarningAction SilentlyContinue

        $result.NodePaused | Should -BeTrue
        $result.OtherRolesOnNode.Count | Should -Be 1
        $result.OtherRolesOnNode[0].Name | Should -Be 'File Share Witness'
    }

    It 'does not report a VM role this call already evacuated' {
        $vm1 = New-VmMetrics -Name 'VM1' -HostNode 'NODE1'
        Mock Get-ClusterSnapshot { New-Snapshot -Nodes @(New-HostMetrics -Name 'NODE1'), (New-HostMetrics -Name 'NODE2') -VMs @($vm1) }
        Mock Find-EvacuationDestination { [PSCustomObject]@{ VMName = 'VM1'; DestinationNode = 'NODE2'; ProjectedScore = 90.0 } }
        Mock Move-ClusterVirtualMachineRole { }
        Mock Suspend-ClusterNode { }
        Mock Get-ClusterGroup {
            @([PSCustomObject]@{ Name = 'Virtual Machine VM1'; OwnerNode = [PSCustomObject]@{ Name = 'NODE1' }; GroupType = 'VirtualMachine' })
        }

        $result = Enter-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE1' -Confirm:$false

        $result.OtherRolesOnNode.Count | Should -Be 0
    }

    It 'reports an empty list (not an error) when Get-ClusterGroup is unavailable' {
        Mock Get-ClusterSnapshot { New-Snapshot -Nodes @(New-HostMetrics -Name 'NODE1') -VMs @() }
        Mock Suspend-ClusterNode { }
        Mock Get-ClusterGroup { throw 'cluster service unreachable' }

        $result = Enter-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE1' -Confirm:$false -Verbose 4>$null

        $result.OtherRolesOnNode.Count | Should -Be 0
        $result.NodePaused | Should -BeTrue
    }
}

Describe 'Exit-HvDRSNodeMaintenance' {

    It 'calls Resume-ClusterNode for the specified node' {
        Mock Resume-ClusterNode { }

        Exit-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE1'

        Should -Invoke Resume-ClusterNode -Times 1 -ParameterFilter { $Name -eq 'NODE1' -and $Cluster -eq 'TEST-CLUSTER' }
    }

    It '-WhatIf does not call Resume-ClusterNode' {
        Mock Resume-ClusterNode { }

        Exit-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE1' -WhatIf

        Should -Invoke Resume-ClusterNode -Times 0
    }
}

Describe 'Get-HvDRSNodeMaintenanceStatus' {

    It 'reports all nodes when -NodeName is omitted' {
        Mock Get-ClusterNode {
            @(
                [PSCustomObject]@{ Name = 'NODE1'; State = 'Up' },
                [PSCustomObject]@{ Name = 'NODE2'; State = 'Paused' }
            )
        }

        $result = @(Get-HvDRSNodeMaintenanceStatus -ClusterName 'TEST-CLUSTER')

        $result.Count | Should -Be 2
        ($result | Where-Object NodeName -eq 'NODE2').Paused | Should -BeTrue
        ($result | Where-Object NodeName -eq 'NODE1').Paused | Should -BeFalse
    }

    It 'filters to a single node when -NodeName is specified' {
        Mock Get-ClusterNode {
            @(
                [PSCustomObject]@{ Name = 'NODE1'; State = 'Up' },
                [PSCustomObject]@{ Name = 'NODE2'; State = 'Paused' }
            )
        }

        $result = @(Get-HvDRSNodeMaintenanceStatus -ClusterName 'TEST-CLUSTER' -NodeName 'NODE2')

        $result.Count      | Should -Be 1
        $result[0].NodeName | Should -Be 'NODE2'
        $result[0].Paused   | Should -BeTrue
    }
}

Describe 'Enter-HvDRSNodeMaintenance never pauses a node that still has VMs' {

    BeforeEach {
        $script:a = New-VmMetrics -Name 'A' -HostNode 'NODE1'
        $script:b = New-VmMetrics -Name 'B' -HostNode 'NODE1'
        Mock Get-ClusterSnapshot { New-Snapshot -Nodes @((New-HostMetrics -Name 'NODE1'), (New-HostMetrics -Name 'NODE2')) -VMs @($a, $b) }
        Mock Find-EvacuationDestination { $VM.HostNode = 'NODE2'; [PSCustomObject]@{ VMName = $VM.VMName; DestinationNode = 'NODE2'; ProjectedScore = 90.0 } }
        Mock Suspend-ClusterNode { }
    }

    It 'throws, without pausing, when the snapshot has no data for the node' {
        { Enter-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE9' -Confirm:$false } |
            Should -Throw -ExpectedMessage '*No metrics were collected*'
        Should -Invoke Suspend-ClusterNode -Times 0
        Test-Path 'TestDrive:\HvDRS\maintenance.lock' | Should -BeFalse
    }

    It 'keeps affinity companions together when the first one fails to move' {
        Mock Get-AffinityRuleSet { [PSCustomObject]@{ Name = 'Pair'; Type = 'VmVmAffinity'; Enforced = $true; VMs = @('A', 'B'); Hosts = @() } }
        Mock Move-ClusterVirtualMachineRole { throw 'boom' }

        $result = Enter-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE1' -Confirm:$false -WarningAction SilentlyContinue

        Should -Invoke Move-ClusterVirtualMachineRole -Times 1 -Exactly
        $result.AllPlaced | Should -BeFalse
        $result.Evacuated[1].Message | Should -BeLike 'Skipped: affinity companion*'
        Should -Invoke Suspend-ClusterNode -Times 0
    }

    It 'does not report evacuated VMs as other roles when the role is named after the VM' {
        Mock Get-ClusterGroup { [PSCustomObject]@{ Name = 'A'; OwnerNode = [PSCustomObject]@{ Name = 'NODE1' }; GroupType = 'VirtualMachine' } }
        $result = Enter-HvDRSNodeMaintenance -ClusterName 'TEST-CLUSTER' -NodeName 'NODE1' -WhatIf
        $result.OtherRolesOnNode.Count | Should -Be 0
    }
}
