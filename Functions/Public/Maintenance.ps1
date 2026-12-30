function Enable-HvDRSMaintenance {
    <#
    .SYNOPSIS
        Drops a maintenance lock file that causes HvDRS to skip all live migrations.

    .DESCRIPTION
        Creates the maintenance lock file checked by Invoke-HvDRS at the start of each pass.
        While the file exists, HvDRS will still collect metrics and score VMs but will not
        execute or propose any live migrations.

        Remove the lock with Disable-HvDRSMaintenance when the maintenance window ends.

    .PARAMETER Reason
        Optional free-text reason stored inside the lock file (shown in HvDRS output).

    .PARAMETER LockFile
        Path to the lock file. Must match the -MaintenanceLockFile path used by Invoke-HvDRS.
        Default: $env:ProgramData\HvDRS\maintenance.lock

    .EXAMPLE
        Enable-HvDRSMaintenance -Reason 'Patch Tuesday patching window'
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$Reason = 'Maintenance window',
        [string]$LockFile = (Join-Path (Get-HvDRSDataRoot) 'HvDRS\maintenance.lock')
    )

    if (-not $PSCmdlet.ShouldProcess($LockFile, 'Create maintenance lock file')) { return }

    $dir = Split-Path $LockFile
    if (-not (Test-Path $dir)) {
        New-Item -Path $dir -ItemType Directory -Force | Out-Null
    }

    $content = "{0} — enabled {1}" -f $Reason, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    Set-Content -LiteralPath $LockFile -Value $content -Encoding UTF8

    Write-Host "HvDRS maintenance mode ENABLED."
    Write-Host "  Lock file : $LockFile"
    Write-Host "  Reason    : $Reason"
    Write-Host "  Run Disable-HvDRSMaintenance to resume automatic migrations."
}

function Disable-HvDRSMaintenance {
    <#
    .SYNOPSIS
        Removes the HvDRS maintenance lock file, re-enabling automatic live migrations.

    .PARAMETER LockFile
        Path to the lock file. Must match the -MaintenanceLockFile path used by Invoke-HvDRS.
        Default: $env:ProgramData\HvDRS\maintenance.lock

    .EXAMPLE
        Disable-HvDRSMaintenance
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$LockFile = (Join-Path (Get-HvDRSDataRoot) 'HvDRS\maintenance.lock')
    )

    if (-not (Test-Path -LiteralPath $LockFile)) {
        Write-Warning "Maintenance lock file not found at '$LockFile'. HvDRS is already active."
        return
    }

    if (-not $PSCmdlet.ShouldProcess($LockFile, 'Remove maintenance lock file')) { return }

    Remove-Item -LiteralPath $LockFile -Force
    Write-Host "HvDRS maintenance mode DISABLED. Automatic migrations will resume on the next pass."
}

function Get-HvDRSMaintenanceStatus {
    <#
    .SYNOPSIS
        Reports whether HvDRS maintenance mode is currently active.

    .PARAMETER LockFile
        Path to the lock file.
        Default: $env:ProgramData\HvDRS\maintenance.lock
    #>
    [CmdletBinding()]
    param(
        [string]$LockFile = (Join-Path (Get-HvDRSDataRoot) 'HvDRS\maintenance.lock')
    )

    if (Test-Path -LiteralPath $LockFile) {
        $content = Get-Content -LiteralPath $LockFile -ErrorAction SilentlyContinue
        [PSCustomObject]@{
            MaintenanceActive = $true
            LockFile          = $LockFile
            Reason            = $content
        }
    } else {
        [PSCustomObject]@{
            MaintenanceActive = $false
            LockFile          = $LockFile
            Reason            = $null
        }
    }
}

function Enter-HvDRSNodeMaintenance {
    <#
    .SYNOPSIS
        Evacuates every running VM off a cluster node using HVDRS's happiness-aware
        destination selection, then pauses the node so it stops receiving new
        cluster role placements — a Hyper-V-cluster analog of vSphere's "Enter
        Maintenance Mode".

    .DESCRIPTION
        Unlike Suspend-ClusterNode -Drain, which lets the Failover Cluster's own
        placement logic choose destinations, this function scores every candidate
        node with the same VM Happiness model Invoke-HvDRS uses (Network-Aware NIC
        gate, post-migration memory reserve, possible-owner constraints, and
        hard/soft affinity-rule impact — see Find-EvacuationDestination) and
        live-migrates each VM to the best-scoring valid destination via
        Move-ClusterVirtualMachineRole.

        VMs tied together by an enforced VmVmAffinity rule are moved to the same
        destination, one after the other.

        If no metrics could be collected from the node, the function throws rather
        than treating the node as empty.

        If any VM cannot be evacuated (e.g. a hard host-affinity rule leaves no
        valid destination, or the migration itself fails), the node is NOT paused
        and the failure is reported — pausing a node that still has unmovable VMs
        on it would strand them there indefinitely.

        For the duration of the evacuation, the HVDRS maintenance lock (the same
        one Enable-HvDRSMaintenance/-MaintenanceLockFile controls) is held so a
        concurrently-scheduled Invoke-HvDRS/Invoke-HvStorageDRS pass cannot
        migrate a VM back onto the node while it is still being drained. If the
        lock was already active before this call (an operator-initiated
        maintenance window), it is left active afterward; otherwise it is
        released once the evacuation finishes, whether or not the node ends up
        paused.

        Only running VMs known to HVDRS's snapshot are evacuated. Stopped/saved
        VMs and any other (non-VM) cluster role still owned by the node are not
        moved — the same happiness-based destination selection doesn't apply to
        them — but they are surfaced via -Verbose and the returned object's
        OtherRolesOnNode property rather than silently left behind, since pausing
        the node does not evacuate them either.

        Use -WhatIf to preview the full evacuation + pause plan without moving
        anything, pausing the node, or touching the maintenance lock.

    .PARAMETER ClusterName
        Target Failover Cluster. Defaults to the local cluster if omitted.

    .PARAMETER NodeName
        The cluster node to drain and pause.

    .PARAMETER MaintenanceLockFile
        Path to the HVDRS maintenance lock file held for the duration of the
        evacuation. Must match the -MaintenanceLockFile path used by Invoke-HvDRS/
        Invoke-HvStorageDRS for the lock to actually block them.
        Default: $env:ProgramData\HvDRS\maintenance.lock

    .PARAMETER RulesPath
        Path to the JSON affinity rule store. Same default/semantics as Invoke-HvDRS.

    .PARAMETER CpuWeight
        Relative weight of CPU happiness when scoring candidate destinations (default: 0.5).

    .PARAMETER MemoryWeight
        Relative weight of memory happiness when scoring candidate destinations (default: 0.5).

    .PARAMETER MaxDestinationNetworkUtil
        Network-Aware DRS gate: destination hosts at or above this NIC utilization
        percentage are excluded (default: 70%). Same semantics as Invoke-HvDRS.

    .PARAMETER DestinationMemoryReserveMB
        Minimum free memory (MB) that must remain on the destination after the VM
        lands (default: 512 MB).

    .PARAMETER SoftRuleViolationPenalty
        Score penalty applied when a candidate destination would break a soft
        affinity rule (default: 25).

    .PARAMETER RuleComplianceBonus
        Score bonus applied when a candidate destination would fix an existing
        soft rule violation (default: 25).

    .PARAMETER SampleCount
        CPU counter samples to average per node when snapshotting (default: 5).

    .PARAMETER SampleIntervalSeconds
        Seconds between CPU counter samples (default: 2).

    .EXAMPLE
        # Preview the evacuation plan without moving anything
        Enter-HvDRSNodeMaintenance -ClusterName 'PROD-CLUSTER' -NodeName 'HV-NODE3' -WhatIf

    .EXAMPLE
        # Drain and pause the node
        Enter-HvDRSNodeMaintenance -ClusterName 'PROD-CLUSTER' -NodeName 'HV-NODE3'
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [string]$ClusterName,

        [Parameter(Mandatory)]
        [string]$NodeName,

        [string]$MaintenanceLockFile = (Join-Path (Get-HvDRSDataRoot) 'HvDRS\maintenance.lock'),

        [string]$RulesPath = (Join-Path (Get-HvDRSDataRoot) 'HvDRS\rules.json'),

        [ValidateRange(0.0, 1.0)]
        [float]$CpuWeight = 0.5,

        [ValidateRange(0.0, 1.0)]
        [float]$MemoryWeight = 0.5,

        [ValidateRange(0.0, 100.0)]
        [float]$MaxDestinationNetworkUtil = 70.0,

        [int]$DestinationMemoryReserveMB = 512,

        [ValidateRange(0.0, 100.0)]
        [float]$SoftRuleViolationPenalty = 25.0,

        [ValidateRange(0.0, 100.0)]
        [float]$RuleComplianceBonus = 25.0,

        [int]$SampleCount = 5,

        [int]$SampleIntervalSeconds = 2
    )

    if (-not $ClusterName) {
        try { $ClusterName = (Get-Cluster -ErrorAction Stop).Name }
        catch { throw "No -ClusterName specified and no local cluster detected. $_" }
    }

    # ── Hold the HVDRS maintenance lock for the duration of the evacuation ──────
    # Closes the race where a concurrently-scheduled Invoke-HvDRS/
    # Invoke-HvStorageDRS pass migrates a VM back onto this node while it is
    # still being drained. If an operator already put the cluster into
    # maintenance beforehand, that state is left exactly as it was — we only
    # ever release a lock we ourselves created. Never taken under -WhatIf
    # (Enable-HvDRSMaintenance's own ShouldProcess no-ops there).
    $wasMaintenanceActive = (Get-HvDRSMaintenanceStatus -LockFile $MaintenanceLockFile).MaintenanceActive
    $weEnabledLock        = $false
    if (-not $wasMaintenanceActive) {
        Enable-HvDRSMaintenance -Reason "Node maintenance: draining '$NodeName'" `
                                -LockFile $MaintenanceLockFile -WhatIf:$WhatIfPreference | Out-Null
        if (-not $WhatIfPreference) { $weEnabledLock = $true }
    }

    try {
        Write-Host "Collecting cluster snapshot..."
        $snapshot = Get-ClusterSnapshot -ClusterName $ClusterName -SampleCount $SampleCount -SampleIntervalSeconds $SampleIntervalSeconds
        $ruleSet  = Get-AffinityRuleSet -Path $RulesPath -ClusterName $ClusterName

        $ruleSet  = @($ruleSet)   # a single rule is a bare object with no .Count in 5.1

        # A node missing from the snapshot looks exactly like an empty one, so
        # going on would pause it with its VMs still running there.
        if (-not ($snapshot.Nodes | Where-Object { $_.NodeName -eq $NodeName })) {
            throw "No metrics were collected from '$NodeName', so its VMs can't be determined. It was not evacuated or paused. Check that the name is right, the node is Up (not already paused), and WinRM is reachable."
        }

        $vmsToEvacuate = @(Get-HvDRSEvacuationOrder -Snapshot $snapshot -NodeName $NodeName -RuleSet $ruleSet)
        $notMoved      = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

        if ($vmsToEvacuate.Count -eq 0) {
            Write-Host "No running VMs found on '$NodeName'."
        } else {
            Write-Host "Evacuating $($vmsToEvacuate.Count) VM(s) from '$NodeName'..."
        }

        $results   = [System.Collections.Generic.List[PSCustomObject]]::new()
        $allPlaced = $true

        foreach ($vm in $vmsToEvacuate) {
            # Don't move a VM away from an affinity companion that has to stay
            $stuck = @(Get-HvDRSAffinityCompanion -VMName $vm.VMName -Snapshot $snapshot -NodeName $NodeName -RuleSet $ruleSet |
                       Where-Object { $notMoved.Contains($_) })
            if ($stuck.Count -gt 0) {
                $allPlaced = $false
                [void]$notMoved.Add($vm.VMName)
                Write-Warning "'$($vm.VMName)' stays on '$NodeName' — an enforced affinity rule ties it to '$($stuck -join "', '")', which could not be moved."
                $results.Add([PSCustomObject]@{
                    VMName          = $vm.VMName
                    DestinationNode = $null
                    Succeeded       = $false
                    Message         = "Skipped: affinity companion '$($stuck -join "', '")' was not moved"
                })
                continue
            }

            $dest = Find-EvacuationDestination -VM $vm -Snapshot $snapshot -ExcludeNode $NodeName `
                                               -RuleSet $ruleSet -CpuWeight $CpuWeight -MemoryWeight $MemoryWeight `
                                               -MaxDestinationNetworkUtil $MaxDestinationNetworkUtil `
                                               -DestinationMemoryReserveMB $DestinationMemoryReserveMB `
                                               -SoftRuleViolationPenalty $SoftRuleViolationPenalty `
                                               -RuleComplianceBonus $RuleComplianceBonus `
                                               -ClusterName $ClusterName

            if (-not $dest) {
                $allPlaced = $false
                [void]$notMoved.Add($vm.VMName)
                Write-Warning "No valid destination found for '$($vm.VMName)' — it will remain on '$NodeName'."
                $results.Add([PSCustomObject]@{
                    VMName          = $vm.VMName
                    DestinationNode = $null
                    Succeeded       = $false
                    Message         = 'No valid destination found'
                })
                continue
            }

            $action = "Live-migrate '{0}' from '{1}' to '{2}' [projected score {3}]" -f
                      $vm.VMName, $NodeName, $dest.DestinationNode, $dest.ProjectedScore

            if (-not $PSCmdlet.ShouldProcess($vm.VMName, $action)) {
                # Under -WhatIf keep previewing as if it moved; a "No" at the
                # -Confirm prompt leaves the VM here, so the node can't be paused.
                if (-not $WhatIfPreference) {
                    $allPlaced   = $false
                    $vm.HostNode = $NodeName
                    [void]$notMoved.Add($vm.VMName)
                }
                $results.Add([PSCustomObject]@{
                    VMName          = $vm.VMName
                    DestinationNode = $dest.DestinationNode
                    Succeeded       = $false
                    Message         = if ($WhatIfPreference) { 'Skipped (-WhatIf)' } else { 'Declined' }
                })
                continue
            }

            try {
                Move-ClusterVirtualMachineRole -Cluster $ClusterName -Name $vm.VMName `
                                               -Node $dest.DestinationNode -MigrationType Live -ErrorAction Stop | Out-Null
                Write-Host "  Migrated '$($vm.VMName)' -> '$($dest.DestinationNode)' (score $($dest.ProjectedScore))"
                $results.Add([PSCustomObject]@{
                    VMName          = $vm.VMName
                    DestinationNode = $dest.DestinationNode
                    Succeeded       = $true
                    Message         = 'Migrated'
                })
            } catch {
                $allPlaced   = $false
                $vm.HostNode = $NodeName   # Find-EvacuationDestination assumed it moved
                [void]$notMoved.Add($vm.VMName)
                Write-Warning "Migration of '$($vm.VMName)' to '$($dest.DestinationNode)' failed: $_"
                $results.Add([PSCustomObject]@{
                    VMName          = $vm.VMName
                    DestinationNode = $dest.DestinationNode
                    Succeeded       = $false
                    Message         = "Migration failed: $_"
                })
            }
        }

        # ── Anything else still owned by the node? ──────────────────────────────
        # Stopped/saved VMs (excluded from the snapshot, which only covers
        # Running VMs) and any non-VM cluster role are not evacuated by this
        # function — the happiness-based destination selection has no meaning
        # for them. Surfaced rather than silently left behind: pausing the node
        # does not move them either, and the operator may need to handle them
        # separately (Move-ClusterGroup, Start-VM elsewhere, etc.).
        $otherRoles = @()
        try {
            # The role is normally named after the VM; "Virtual Machine <name>" is
            # its resource, but a role can carry that name too.
            $handledRoleNames = @($vmsToEvacuate | ForEach-Object { $_.VMName; "Virtual Machine $($_.VMName)" })
            $otherRoles = @(Get-ClusterGroup -Cluster $ClusterName -ErrorAction Stop | Where-Object {
                $_.OwnerNode.Name -eq $NodeName -and $handledRoleNames -notcontains $_.Name
            } | ForEach-Object {
                [PSCustomObject]@{ Name = $_.Name; GroupType = $_.GroupType.ToString() }
            })
            if ($otherRoles.Count -gt 0) {
                Write-Warning ("'{0}' still owns {1} other cluster role(s) this function did not evacuate: {2}" -f
                    $NodeName, $otherRoles.Count, (($otherRoles | ForEach-Object { $_.Name }) -join ', '))
            }
        } catch {
            Write-Verbose "Could not enumerate remaining cluster roles on '$NodeName': $_"
        }

        $nodePaused = $false
        if (-not $allPlaced) {
            Write-Warning "Not all VMs could be evacuated from '$NodeName' — node will NOT be paused."
        } elseif ($PSCmdlet.ShouldProcess($NodeName, 'Pause cluster node (Suspend-ClusterNode)')) {
            try {
                Suspend-ClusterNode -Cluster $ClusterName -Name $NodeName -ErrorAction Stop | Out-Null
                Write-Host "Node '$NodeName' paused."
                $nodePaused = $true
            } catch {
                Write-Warning "Failed to pause node '$NodeName': $_"
            }
        }

        [PSCustomObject]@{
            ClusterName      = $ClusterName
            NodeName         = $NodeName
            Evacuated        = $results.ToArray()
            AllPlaced        = $allPlaced
            NodePaused       = $nodePaused
            OtherRolesOnNode = $otherRoles
        }
    } finally {
        if ($weEnabledLock) {
            Disable-HvDRSMaintenance -LockFile $MaintenanceLockFile -Confirm:$false | Out-Null
        }
    }
}

function Exit-HvDRSNodeMaintenance {
    <#
    .SYNOPSIS
        Resumes a cluster node previously paused by Enter-HvDRSNodeMaintenance (or
        any other Suspend-ClusterNode caller), allowing it to receive new cluster
        role placements again.

    .PARAMETER ClusterName
        Target Failover Cluster. Defaults to the local cluster if omitted.

    .PARAMETER NodeName
        The cluster node to resume.

    .EXAMPLE
        Exit-HvDRSNodeMaintenance -ClusterName 'PROD-CLUSTER' -NodeName 'HV-NODE3'
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param(
        [string]$ClusterName,

        [Parameter(Mandatory)]
        [string]$NodeName
    )

    if (-not $ClusterName) {
        try { $ClusterName = (Get-Cluster -ErrorAction Stop).Name }
        catch { throw "No -ClusterName specified and no local cluster detected. $_" }
    }

    if (-not $PSCmdlet.ShouldProcess($NodeName, 'Resume cluster node (Resume-ClusterNode)')) { return }

    Resume-ClusterNode -Cluster $ClusterName -Name $NodeName -ErrorAction Stop | Out-Null
    Write-Host "Node '$NodeName' resumed."
}

function Get-HvDRSNodeMaintenanceStatus {
    <#
    .SYNOPSIS
        Reports the paused/up state of one or all nodes in a Failover Cluster —
        read-only, no snapshot collection or migrations.

    .PARAMETER ClusterName
        Target Failover Cluster. Defaults to the local cluster if omitted.

    .PARAMETER NodeName
        Report only this node. Omit to report all nodes.

    .EXAMPLE
        Get-HvDRSNodeMaintenanceStatus -ClusterName 'PROD-CLUSTER'
    #>
    [CmdletBinding()]
    param(
        [string]$ClusterName,
        [string]$NodeName
    )

    if (-not $ClusterName) {
        try { $ClusterName = (Get-Cluster -ErrorAction Stop).Name }
        catch { throw "No -ClusterName specified and no local cluster detected. $_" }
    }

    $nodes = Get-ClusterNode -Cluster $ClusterName -ErrorAction Stop
    if ($NodeName) { $nodes = @($nodes | Where-Object { $_.Name -eq $NodeName }) }

    foreach ($node in $nodes) {
        [PSCustomObject]@{
            ClusterName = $ClusterName
            NodeName    = $node.Name
            State       = $node.State.ToString()
            Paused      = ($node.State.ToString() -eq 'Paused')
        }
    }
}
