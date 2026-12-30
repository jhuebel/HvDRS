function Get-HvDRSAffinityCompanion {
    <#
    .SYNOPSIS
        Names of the VMs on -NodeName that enforced VmVmAffinity rules tie to
        -VMName, directly or through another member. Excludes -VMName itself.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$VMName,
        [Parameter(Mandatory)] [PSCustomObject]$Snapshot,
        [Parameter(Mandatory)] [string]$NodeName,
        [PSCustomObject[]]$RuleSet = @()
    )

    $affinityRules = @($RuleSet | Where-Object { $_.Enforced -and $_.Type -eq 'VmVmAffinity' })
    $onNode        = @($Snapshot.VMs | Where-Object { $_.HostNode -eq $NodeName } | ForEach-Object { $_.VMName })

    $found = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    [void]$found.Add($VMName)
    do {
        $before = $found.Count
        foreach ($rule in $affinityRules) {
            if (-not @($rule.VMs | Where-Object { $found.Contains($_) })) { continue }
            foreach ($member in $onNode) {
                if ($rule.VMs -contains $member) { [void]$found.Add($member) }
            }
        }
    } while ($found.Count -gt $before)

    $onNode | Where-Object { $_ -ne $VMName -and $found.Contains($_) }
}

function Get-HvDRSEvacuationOrder {
    <#
    .SYNOPSIS
        The VMs on -NodeName, with enforced-affinity companions next to each other
        so no unrelated VM takes the capacity a group needs halfway through its move.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [PSCustomObject]$Snapshot,
        [Parameter(Mandatory)] [string]$NodeName,
        [PSCustomObject[]]$RuleSet = @()
    )

    $onNode = @($Snapshot.VMs | Where-Object { $_.HostNode -eq $NodeName })
    $done   = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($vm in $onNode) {
        if (-not $done.Add($vm.VMName)) { continue }
        $vm
        $companions = @(Get-HvDRSAffinityCompanion -VMName $vm.VMName -Snapshot $Snapshot -NodeName $NodeName -RuleSet $RuleSet)
        foreach ($other in $onNode) {
            if ($companions -contains $other.VMName -and $done.Add($other.VMName)) { $other }
        }
    }
}

function Find-EvacuationDestination {
    <#
    .SYNOPSIS
        Chooses the best destination node for a single VM that must move off a
        specific node (e.g. entering maintenance), regardless of any happiness
        improvement threshold — a destination is required, not merely preferred.

    .DESCRIPTION
        Applies the same destination-filtering rules Find-MigrationCandidates uses
        (possible-owner constraints, the Network-Aware NIC utilization gate, the
        post-migration memory reserve, and hard/soft affinity-rule impact via
        Get-MigrationRuleImpact) but with no minimum-improvement gate, since the VM
        must be placed somewhere rather than only when it would help.

        VMs on the same node tied together by an enforced VmVmAffinity rule are
        treated as a group: a destination qualifies only if every member still on
        the node may go there and fits, because moving the first member alone
        would otherwise always look like breaking the rule. Once a member has
        left, the others prefer its new node. Process the VMs in
        Get-HvDRSEvacuationOrder order so the group's capacity stays available.

        Side effect: when a destination is found, this function updates the chosen
        destination node's simulated CpuUtilization/AvailableMemoryMB in place on
        -Snapshot.Nodes, and sets -VM.HostNode to the chosen destination. This lets
        a caller evacuating multiple VMs off the same node call this repeatedly in
        a loop without a second VM landing on a destination the first VM's move has
        already filled — the same greedy state-update pattern Find-MigrationCandidates
        applies after each planned migration. No state is mutated when no valid
        destination is found.

    .OUTPUTS
        PSCustomObject (VMName, VMId, SourceNode, DestinationNode, ProjectedScore,
        CpuHappinessAfter, MemHappinessAfter) if a destination is found; $null if no
        candidate satisfies every constraint.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [PSCustomObject]$VM,

        [Parameter(Mandatory)]
        [PSCustomObject]$Snapshot,

        [Parameter(Mandatory)]
        [string]$ExcludeNode,

        [PSCustomObject[]]$RuleSet = @(),

        [float]$CpuWeight    = 0.5,
        [float]$MemoryWeight = 0.5,

        [float]$MaxDestinationNetworkUtil   = 70.0,
        [int]  $DestinationMemoryReserveMB = 512,

        [float]$SoftRuleViolationPenalty = 25.0,
        [float]$RuleComplianceBonus      = 25.0,

        [Parameter(Mandatory)]
        [string]$ClusterName
    )

    $companionNames = @(Get-HvDRSAffinityCompanion -VMName $VM.VMName -Snapshot $Snapshot `
                                                   -NodeName $ExcludeNode -RuleSet $RuleSet)
    $groupVMs = @($VM) + @($Snapshot.VMs | Where-Object { $companionNames -contains $_.VMName })

    # Possible owners live on the VM resource, not the role/group — see the
    # matching helper in Find-MigrationCandidates. Empty list or failed lookup
    # means no restriction.
    $possibleOwners = @($Snapshot.Nodes | Select-Object -ExpandProperty NodeName)
    foreach ($member in $groupVMs) {
        try {
            $owners = @((Get-ClusterOwnerNode -Cluster $ClusterName -Resource "Virtual Machine $($member.VMName)" -ErrorAction Stop).OwnerNodes |
                        ForEach-Object { $_.Name })
            if ($owners.Count -gt 0) {
                $possibleOwners = @($possibleOwners | Where-Object { $owners -contains $_ })
            }
        } catch {
            Write-Verbose "Possible-owner lookup failed for '$($member.VMName)' ($_) — treating all nodes as eligible."
        }
    }

    $groupMemoryMB = ($groupVMs | Measure-Object -Property MemoryAssignedMB -Sum).Sum

    $candidates = $Snapshot.Nodes | Where-Object {
        $_.NodeName -ne $ExcludeNode -and
        ($possibleOwners -contains $_.NodeName) -and
        $_.NetworkUtilization -lt $MaxDestinationNetworkUtil -and
        ($_.AvailableMemoryMB - $groupMemoryMB) -ge $DestinationMemoryReserveMB
    }

    $placement = @{}
    foreach ($snapVm in $Snapshot.VMs) { $placement[$snapVm.VMName] = $snapVm.HostNode }

    # Nodes already holding a VM this one must share a host with
    $peerNodes = @(foreach ($rule in @($RuleSet | Where-Object { $_.Enforced -and $_.Type -eq 'VmVmAffinity' })) {
        if ($rule.VMs -notcontains $VM.VMName) { continue }
        foreach ($name in $rule.VMs) {
            if ($placement.ContainsKey($name) -and $placement[$name] -ne $ExcludeNode) { $placement[$name] }
        }
    })

    $best      = $null
    $bestScore = -1
    $bestIsPeer = $false

    foreach ($candidate in $candidates) {
        $impact      = [PSCustomObject]@{ HasHardViolation = $false; HasSoftViolation = $false; FixesViolation = $false }
        $hardBlocked = $false
        if ($RuleSet -and $RuleSet.Count -gt 0) {
            # Judge each member as if the rest of its group had already arrived
            foreach ($member in $groupVMs) {
                $groupPlacement = $placement.Clone()
                foreach ($other in $groupVMs) {
                    if ($other.VMName -ne $member.VMName) { $groupPlacement[$other.VMName] = $candidate.NodeName }
                }
                $memberImpact = Get-MigrationRuleImpact -VMName $member.VMName -DestinationNode $candidate.NodeName `
                                                        -Snapshot $Snapshot -RuleSet $RuleSet -Placement $groupPlacement
                if ($memberImpact.HasHardViolation) { $hardBlocked = $true; break }
                if ($member.VMName -eq $VM.VMName) { $impact = $memberImpact }
            }
        }
        if ($hardBlocked) { continue }

        $cpuImpact = ($VM.CpuUtilization / 100.0) * ($VM.ProcessorCount / $candidate.LogicalProcessorCount) * 100.0
        $simHost = [PSCustomObject]@{
            NodeName              = $candidate.NodeName
            CpuUtilization        = [Math]::Min(100.0, $candidate.CpuUtilization + $cpuImpact)
            TotalMemoryMB         = $candidate.TotalMemoryMB
            AvailableMemoryMB     = $candidate.AvailableMemoryMB - $VM.MemoryAssignedMB
            LogicalProcessorCount = $candidate.LogicalProcessorCount
            NetworkUtilization    = $candidate.NetworkUtilization
        }

        $simPressure = $VM.MemoryPressure
        if ($VM.DynamicMemoryEnabled -and $candidate.AvailableMemoryMB -gt ($VM.MemoryAssignedMB * 1.5)) {
            $simPressure = [Math]::Min($VM.MemoryPressure, 100.0)
        }

        $simVm = [PSCustomObject]@{
            VMName               = $VM.VMName
            HostNode             = $candidate.NodeName
            CpuUtilization       = $VM.CpuUtilization
            ProcessorCount       = $VM.ProcessorCount
            MemoryAssignedMB     = $VM.MemoryAssignedMB
            MemoryDemandMB       = $VM.MemoryDemandMB
            DynamicMemoryEnabled = $VM.DynamicMemoryEnabled
            MemoryPressure       = $simPressure
        }

        $projected = Measure-VmHappiness -VmMetrics $simVm -HostMetrics $simHost `
                                         -CpuWeight $CpuWeight -MemoryWeight $MemoryWeight

        $adjustedScore = $projected.HappinessScore
        if ($impact.HasSoftViolation) { $adjustedScore = [Math]::Max(0,   $adjustedScore - $SoftRuleViolationPenalty) }
        if ($impact.FixesViolation)   { $adjustedScore = [Math]::Min(100, $adjustedScore + $RuleComplianceBonus) }

        # Rejoining affinity peers beats any score difference
        $isPeer = $peerNodes -contains $candidate.NodeName
        if (($isPeer -and -not $bestIsPeer) -or
            ($isPeer -eq $bestIsPeer -and $adjustedScore -gt $bestScore)) {
            $bestScore  = $adjustedScore
            $bestIsPeer = $isPeer
            $best = [PSCustomObject]@{
                VMName            = $VM.VMName
                VMId              = $VM.VMId
                SourceNode        = $ExcludeNode
                DestinationNode   = $candidate.NodeName
                ProjectedScore    = [Math]::Round($projected.HappinessScore, 1)
                CpuHappinessAfter = [Math]::Round($projected.CpuHappiness, 1)
                MemHappinessAfter = [Math]::Round($projected.MemHappiness, 1)
            }
        }
    }

    if (-not $best) { return $null }

    # Greedy state update — see the Side effect note above.
    $destNode = $Snapshot.Nodes | Where-Object { $_.NodeName -eq $best.DestinationNode }
    if ($destNode) {
        $cpuImpact = ($VM.CpuUtilization / 100.0) * ($VM.ProcessorCount / $destNode.LogicalProcessorCount) * 100.0
        $destNode.CpuUtilization    = [Math]::Min(100.0, $destNode.CpuUtilization + $cpuImpact)
        $destNode.AvailableMemoryMB = $destNode.AvailableMemoryMB - $VM.MemoryAssignedMB
    }
    $VM.HostNode = $best.DestinationNode

    return $best
}
