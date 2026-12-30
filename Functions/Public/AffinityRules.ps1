$script:HvDRSValidRuleTypes  = @(
    'VmVmAffinity', 'VmVmAntiAffinity', 'VmHostAffinity', 'VmHostAntiAffinity',
    'VmVmCsvAffinity', 'VmVmCsvAntiAffinity', 'VmCsvAffinity', 'VmCsvAntiAffinity'
)
$script:HvDRSDefaultRulesPath = Join-Path (Get-HvDRSDataRoot) 'HvDRS\rules.json'

function Add-HvDRSAffinityRule {
    <#
    .SYNOPSIS
        Defines a new affinity or anti-affinity rule for HvDRS to enforce during migration planning.

    .PARAMETER ClusterName
        Name of the Failover Cluster this rule applies to. Rules are stored in a shared
        JSON file and filtered by cluster at load time, so the same file can hold rules
        for multiple clusters without interference.
        Defaults to the local cluster if omitted.

    .PARAMETER Name
        Human-readable name for the rule. Must be unique within a cluster (the same
        name may be reused across different clusters).

    .PARAMETER Type
        VmVmAffinity        — Keep the listed VMs on the same host.
        VmVmAntiAffinity    — Keep the listed VMs on different hosts.
        VmHostAffinity      — Run the listed VMs only on the specified hosts.
        VmHostAntiAffinity  — Never run the listed VMs on the specified hosts.
        VmVmCsvAffinity     — Keep the listed VMs' storage on the same CSV.
        VmVmCsvAntiAffinity — Keep the listed VMs' storage on different CSVs.
        VmCsvAffinity       — Keep the listed VMs' storage only on the specified CSVs.
        VmCsvAntiAffinity   — Never place the listed VMs' storage on the specified CSVs.

    .PARAMETER VMs
        VM names covered by this rule.
        VmVmAffinity / VmVmAntiAffinity / VmVmCsvAffinity / VmVmCsvAntiAffinity require at least two VM names
        (combined with -VMGroups membership — see below).
        VmHostAffinity / VmHostAntiAffinity / VmCsvAffinity / VmCsvAntiAffinity require at least one VM name
        (combined with -VMGroups membership).

    .PARAMETER Hosts
        Required for VmHostAffinity and VmHostAntiAffinity (combined with -HostGroups membership).
        Node names of the hosts involved in the rule.

    .PARAMETER CSVs
        Required for VmCsvAffinity and VmCsvAntiAffinity (combined with -CSVGroups membership).
        Cluster Shared Volume names involved in the rule (see Get-StorageSnapshot / Get-ClusterSharedVolume).

    .PARAMETER VMGroups
        Names of reusable VM groups (see Add-HvDRSGroup -Type Vm) whose current members are
        unioned with -VMs every time the rule is loaded. Membership is resolved dynamically —
        editing the group with Set-HvDRSGroup takes effect immediately, with no need to
        re-save this rule.

    .PARAMETER HostGroups
        Names of reusable host groups (Add-HvDRSGroup -Type Host) unioned with -Hosts at load time.

    .PARAMETER CSVGroups
        Names of reusable CSV groups (Add-HvDRSGroup -Type Csv) unioned with -CSVs at load time.

    .PARAMETER Enforced
        Hard rule: HvDRS will never execute a migration that would break this rule, and will
        proactively schedule compliance migrations to fix existing violations.
        Without this switch the rule is soft: violations are penalised in the happiness score
        but not blocked.

    .PARAMETER Description
        Optional free-text description stored with the rule.

    .PARAMETER RulesPath
        Path to the JSON rule store. Defaults to $env:ProgramData\HvDRS\rules.json.

    .EXAMPLE
        Add-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' -Name 'DC Anti-Affinity' `
                              -Type VmVmAntiAffinity -VMs 'DC-01','DC-02' -Enforced

    .EXAMPLE
        Add-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' -Name 'SQL Licensing' `
                              -Type VmHostAffinity -VMs 'SQL-PROD-01' `
                              -Hosts 'HV-NODE1','HV-NODE2' -Enforced

    .EXAMPLE
        Add-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' -Name 'SQL Data/Log Split' `
                              -Type VmVmCsvAntiAffinity -VMs 'SQL-PROD-01','SQL-PROD-02' -Enforced

    .EXAMPLE
        Add-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' -Name 'Tier1 Storage Only' `
                              -Type VmCsvAffinity -VMs 'SQL-PROD-01' `
                              -CSVs 'Volume1','Volume2' -Enforced
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]   $ClusterName = '',
        [Parameter(Mandatory)] [string]   $Name,
        [Parameter(Mandatory)]
        [ValidateSet(
            'VmVmAffinity','VmVmAntiAffinity','VmHostAffinity','VmHostAntiAffinity',
            'VmVmCsvAffinity','VmVmCsvAntiAffinity','VmCsvAffinity','VmCsvAntiAffinity'
        )]
        [string]   $Type,
        [Parameter(Mandatory)] [string[]] $VMs,
        [string[]] $Hosts       = @(),
        [string[]] $CSVs        = @(),
        [string[]] $VMGroups    = @(),
        [string[]] $HostGroups  = @(),
        [string[]] $CSVGroups   = @(),
        [switch]   $Enforced,
        [string]   $Description = '',
        [string]   $RulesPath   = $script:HvDRSDefaultRulesPath
    )

    if (-not $ClusterName) {
        try { $ClusterName = (Get-Cluster -ErrorAction Stop).Name }
        catch { throw "No -ClusterName specified and no local cluster detected. $_" }
    }

    # Validate minimum membership. Group-sourced members aren't resolved until
    # load time (Get-AffinityRuleSet), so this only guards against an obviously
    # under-specified rule (e.g. neither -VMs nor -VMGroups given) rather than the
    # true post-expansion count.
    if ($Type -in @('VmVmAffinity','VmVmAntiAffinity','VmVmCsvAffinity','VmVmCsvAntiAffinity') -and ($VMs.Count + $VMGroups.Count) -lt 2) {
        throw "$Type rules require at least two VM names (via -VMs and/or -VMGroups)."
    }
    if ($Type -in @('VmHostAffinity','VmHostAntiAffinity') -and ($Hosts.Count + $HostGroups.Count) -eq 0) {
        throw "$Type rules require at least one host name via -Hosts and/or -HostGroups."
    }
    if ($Type -in @('VmCsvAffinity','VmCsvAntiAffinity') -and ($CSVs.Count + $CSVGroups.Count) -eq 0) {
        throw "$Type rules require at least one CSV name via -CSVs and/or -CSVGroups."
    }

    if (-not $PSCmdlet.ShouldProcess($Name, "Add HvDRS $Type rule for cluster '$ClusterName'")) { return }

    # Load ALL rules (unfiltered) so we can save the full set back
    $rules = [System.Collections.Generic.List[PSCustomObject]](Get-AffinityRuleSet -Path $RulesPath -SkipGroupExpansion)

    # Duplicate check is scoped to the same cluster
    if ($rules | Where-Object { $_.ClusterName -eq $ClusterName -and $_.Name -eq $Name }) {
        Write-Warning "A rule named '$Name' already exists for cluster '$ClusterName'. Use Set-HvDRSAffinityRule to modify it."
        return
    }

    $rule = [PSCustomObject]@{
        RuleId      = [System.Guid]::NewGuid().ToString()
        Name        = $Name
        ClusterName = $ClusterName
        Type        = $Type
        Enforced    = [bool]$Enforced
        VMs         = @($VMs)
        Hosts       = @($Hosts)
        CSVs        = @($CSVs)
        VMGroups    = @($VMGroups)
        HostGroups  = @($HostGroups)
        CSVGroups   = @($CSVGroups)
        Description = $Description
        CreatedAt   = (Get-Date -Format 'o')
    }

    $rules.Add($rule)
    Save-AffinityRuleSet -Rules $rules.ToArray() -Path $RulesPath

    Write-Host "Rule '$Name' added for cluster '$ClusterName' (ID: $($rule.RuleId))."
    return $rule
}

function Get-HvDRSAffinityRule {
    <#
    .SYNOPSIS
        Lists HvDRS affinity and anti-affinity rules, with optional filtering.

    .PARAMETER ClusterName
        When specified, returns only rules belonging to this cluster.
        Omit to return rules for all clusters (useful for auditing the shared file).

    .PARAMETER RuleId
        Return the rule with this specific ID.

    .PARAMETER Name
        Filter by name. Supports wildcards (e.g. 'DC*').

    .PARAMETER Type
        Filter by rule type.

    .PARAMETER VmName
        Return only rules that reference this VM name.

    .PARAMETER RulesPath
        Path to the JSON rule store.
    #>
    [CmdletBinding(DefaultParameterSetName = 'All')]
    param(
        [string] $ClusterName = '',
        [Parameter(ParameterSetName = 'ById',   Mandatory)] [string] $RuleId,
        [Parameter(ParameterSetName = 'ByName')]             [string] $Name,
        [Parameter(ParameterSetName = 'ByType')]
        [ValidateSet(
            'VmVmAffinity','VmVmAntiAffinity','VmHostAffinity','VmHostAntiAffinity',
            'VmVmCsvAffinity','VmVmCsvAntiAffinity','VmCsvAffinity','VmCsvAntiAffinity'
        )]
        [string] $Type,
        [Parameter(ParameterSetName = 'ByVm')]  [string] $VmName,
        [string] $RulesPath = $script:HvDRSDefaultRulesPath
    )

    $rules = Get-AffinityRuleSet -Path $RulesPath -ClusterName $ClusterName

    # Each branch assigns $matched directly (rather than using `switch` as an
    # expression) — assigning the output of a switch/function call to a variable
    # collapses an empty array to $null the same way a function return does; a
    # plain `@(...)` assignment inside an if/elseif branch does not.
    if     ($PSCmdlet.ParameterSetName -eq 'ById')   { $matched = @($rules | Where-Object { $_.RuleId -eq $RuleId }) }
    elseif ($PSCmdlet.ParameterSetName -eq 'ByName') { $matched = @($rules | Where-Object { $_.Name -like $Name }) }
    elseif ($PSCmdlet.ParameterSetName -eq 'ByType') { $matched = @($rules | Where-Object { $_.Type -eq $Type }) }
    elseif ($PSCmdlet.ParameterSetName -eq 'ByVm')   { $matched = @($rules | Where-Object { $_.VMs -contains $VmName }) }
    else                                              { $matched = @($rules) }

    # Leading comma only on the empty case — see Get-AffinityRuleSet.ps1 for why
    # it must NOT be applied unconditionally (it would break single-match
    # callers that expect the bare rule object, not a 1-element array).
    if ($matched.Count -eq 0) { return ,@() }
    return $matched
}

function Remove-HvDRSAffinityRule {
    <#
    .SYNOPSIS
        Removes an HvDRS affinity rule by ID or name.
    #>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'ById')]
    param(
        [Parameter(ParameterSetName = 'ById',   Mandatory)] [string] $RuleId,
        [Parameter(ParameterSetName = 'ByName', Mandatory)] [string] $Name,
        [string] $ClusterName = '',
        [string] $RulesPath   = $script:HvDRSDefaultRulesPath
    )

    # Load ALL rules unfiltered — we need the full set to save back correctly
    $rules = [System.Collections.Generic.List[PSCustomObject]](Get-AffinityRuleSet -Path $RulesPath -SkipGroupExpansion)

    $target = if ($PSCmdlet.ParameterSetName -eq 'ById') {
        $rules | Where-Object { $_.RuleId -eq $RuleId }
    } else {
        # Scope name lookup to the cluster when provided; avoids cross-cluster collisions
        $rules | Where-Object {
            $_.Name -eq $Name -and (-not $ClusterName -or $_.ClusterName -eq $ClusterName)
        }
    }

    if (-not $target) {
        Write-Warning "No rule found matching the specified criteria."
        return
    }
    if (@($target).Count -gt 1) {
        Write-Warning "Multiple rules match name '$Name'. Use -RuleId to remove a specific rule."
        return
    }

    if (-not $PSCmdlet.ShouldProcess($target.Name, 'Remove HvDRS affinity rule')) { return }

    [void]$rules.Remove($target)
    Save-AffinityRuleSet -Rules $rules.ToArray() -Path $RulesPath
    Write-Host "Rule '$($target.Name)' removed."
}

function Set-HvDRSAffinityRule {
    <#
    .SYNOPSIS
        Updates properties of an existing HvDRS affinity rule.

    .PARAMETER RuleId
        ID of the rule to update (use Get-HvDRSAffinityRule to find it).

    .PARAMETER NewName
        Rename the rule.

    .PARAMETER Enforced
        Change the enforcement mode. Use -Enforced:$false to make the rule soft.

    .PARAMETER AddVMs
        Add VM names to the rule's VM list.

    .PARAMETER RemoveVMs
        Remove VM names from the rule's VM list.

    .PARAMETER AddHosts
        Add host names to the rule's host list (VmHostAffinity / VmHostAntiAffinity only).

    .PARAMETER RemoveHosts
        Remove host names from the rule's host list.

    .PARAMETER AddCSVs
        Add CSV names to the rule's CSV list (VmCsvAffinity / VmCsvAntiAffinity only).

    .PARAMETER RemoveCSVs
        Remove CSV names from the rule's CSV list.

    .PARAMETER AddVMGroups / RemoveVMGroups
        Add/remove VM group names (see Add-HvDRSGroup -Type Vm) from the rule.

    .PARAMETER AddHostGroups / RemoveHostGroups
        Add/remove host group names (Add-HvDRSGroup -Type Host) from the rule.

    .PARAMETER AddCSVGroups / RemoveCSVGroups
        Add/remove CSV group names (Add-HvDRSGroup -Type Csv) from the rule.

    .PARAMETER Description
        Replace the rule's description text.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string]   $RuleId,
        [string]   $NewName,
        [nullable[bool]] $Enforced,
        [string[]] $AddVMs         = @(),
        [string[]] $RemoveVMs      = @(),
        [string[]] $AddHosts       = @(),
        [string[]] $RemoveHosts    = @(),
        [string[]] $AddCSVs        = @(),
        [string[]] $RemoveCSVs     = @(),
        [string[]] $AddVMGroups    = @(),
        [string[]] $RemoveVMGroups = @(),
        [string[]] $AddHostGroups    = @(),
        [string[]] $RemoveHostGroups = @(),
        [string[]] $AddCSVGroups     = @(),
        [string[]] $RemoveCSVGroups  = @(),
        [string]   $Description,
        [string]   $RulesPath   = $script:HvDRSDefaultRulesPath
    )

    $rules = [System.Collections.Generic.List[PSCustomObject]](Get-AffinityRuleSet -Path $RulesPath -SkipGroupExpansion)
    $rule  = $rules | Where-Object { $_.RuleId -eq $RuleId }

    if (-not $rule) {
        Write-Warning "No rule found with ID '$RuleId'."
        return
    }

    # Rules persisted before groups existed won't have these properties — add
    # them (defaulted to empty) before any read/write below, since even
    # *assigning* to a genuinely nonexistent property throws under Set-StrictMode
    # (only Add-Member can introduce a new property safely).
    foreach ($groupProp in 'VMGroups', 'HostGroups', 'CSVGroups') {
        if (-not $rule.PSObject.Properties[$groupProp]) {
            $rule | Add-Member -NotePropertyName $groupProp -NotePropertyValue @() -Force
        }
    }

    if (-not $PSCmdlet.ShouldProcess($rule.Name, 'Update HvDRS affinity rule')) { return }

    if ($PSBoundParameters.ContainsKey('NewName'))     { $rule.Name        = $NewName }
    if ($PSBoundParameters.ContainsKey('Enforced'))    { $rule.Enforced    = [bool]$Enforced }
    if ($PSBoundParameters.ContainsKey('Description')) { $rule.Description = $Description }

    if ($AddVMs.Count -gt 0) {
        $rule.VMs = @($rule.VMs + $AddVMs | Select-Object -Unique)
    }
    if ($RemoveVMs.Count -gt 0) {
        $rule.VMs = @($rule.VMs | Where-Object { $RemoveVMs -notcontains $_ })
    }
    if ($AddHosts.Count -gt 0) {
        $rule.Hosts = @($rule.Hosts + $AddHosts | Select-Object -Unique)
    }
    if ($RemoveHosts.Count -gt 0) {
        $rule.Hosts = @($rule.Hosts | Where-Object { $RemoveHosts -notcontains $_ })
    }
    if ($AddCSVs.Count -gt 0) {
        $rule.CSVs = @(@($rule.CSVs) + $AddCSVs | Select-Object -Unique)
    }
    if ($RemoveCSVs.Count -gt 0) {
        $rule.CSVs = @(@($rule.CSVs) | Where-Object { $RemoveCSVs -notcontains $_ })
    }
    if ($AddVMGroups.Count -gt 0) {
        $rule.VMGroups = @(@($rule.VMGroups) + $AddVMGroups | Select-Object -Unique)
    }
    if ($RemoveVMGroups.Count -gt 0) {
        $rule.VMGroups = @(@($rule.VMGroups) | Where-Object { $RemoveVMGroups -notcontains $_ })
    }
    if ($AddHostGroups.Count -gt 0) {
        $rule.HostGroups = @(@($rule.HostGroups) + $AddHostGroups | Select-Object -Unique)
    }
    if ($RemoveHostGroups.Count -gt 0) {
        $rule.HostGroups = @(@($rule.HostGroups) | Where-Object { $RemoveHostGroups -notcontains $_ })
    }
    if ($AddCSVGroups.Count -gt 0) {
        $rule.CSVGroups = @(@($rule.CSVGroups) + $AddCSVGroups | Select-Object -Unique)
    }
    if ($RemoveCSVGroups.Count -gt 0) {
        $rule.CSVGroups = @(@($rule.CSVGroups) | Where-Object { $RemoveCSVGroups -notcontains $_ })
    }

    # Re-validate minimum membership after edits (loosely — see Add-HvDRSAffinityRule)
    if ($rule.Type -in @('VmVmAffinity','VmVmAntiAffinity','VmVmCsvAffinity','VmVmCsvAntiAffinity') -and
        (@($rule.VMs).Count + @($rule.VMGroups).Count) -lt 2) {
        throw "Rule '$($rule.Name)' would have fewer than 2 VMs — $($rule.Type) requires at least 2 (via VMs and/or VMGroups)."
    }
    if ($rule.Type -in @('VmCsvAffinity','VmCsvAntiAffinity') -and
        (@($rule.CSVs).Count + @($rule.CSVGroups).Count) -eq 0) {
        throw "Rule '$($rule.Name)' would have no CSVs — $($rule.Type) requires at least 1 (via CSVs and/or CSVGroups)."
    }

    Save-AffinityRuleSet -Rules $rules.ToArray() -Path $RulesPath
    Write-Host "Rule '$($rule.Name)' updated."
    return $rule
}

function Test-HvDRSAffinityCompliance {
    <#
    .SYNOPSIS
        Collects a live cluster snapshot and checks it against all configured rules,
        reporting any current violations.

    .PARAMETER ClusterName
        Target Failover Cluster. Defaults to the local cluster.

    .PARAMETER RulesPath
        Path to the JSON rule store.

    .EXAMPLE
        Test-HvDRSAffinityCompliance -ClusterName 'PROD-CLUSTER'
    #>
    [CmdletBinding()]
    param(
        [string] $ClusterName,
        [string] $RulesPath = $script:HvDRSDefaultRulesPath
    )

    if (-not $ClusterName) {
        try { $ClusterName = (Get-Cluster -ErrorAction Stop).Name }
        catch { throw "No -ClusterName specified and no local cluster detected. $_" }
    }

    $ruleSet = Get-AffinityRuleSet -Path $RulesPath -ClusterName $ClusterName
    $ruleSet = @($ruleSet)   # see Get-AffinityRuleSet: a bare object has no .Count in 5.1
    if (-not $ruleSet -or $ruleSet.Count -eq 0) {
        Write-Host "No affinity rules are defined for cluster '$ClusterName'. Add rules with Add-HvDRSAffinityRule -ClusterName '$ClusterName'."
        return ,@()
    }

    Write-Host "Collecting cluster placement snapshot..."
    $snapshot = Get-ClusterSnapshot -ClusterName $ClusterName -SampleCount 1 -SampleIntervalSeconds 1

    $violations = @(Test-AffinityCompliance -Snapshot $snapshot -RuleSet $ruleSet)

    if (-not $violations -or $violations.Count -eq 0) {
        Write-Host "All $($ruleSet.Count) affinity rule(s) for cluster '$ClusterName' are satisfied."
        return ,@()
    }

    $hardCount = @($violations | Where-Object { $_.Enforced }).Count
    $softCount = $violations.Count - $hardCount

    Write-Host ''
    Write-Host ("── {0} Rule Violation(s) — {1} hard, {2} soft ─────────────────────────────────────" -f
        $violations.Count, $hardCount, $softCount)

    $violations | Format-Table -AutoSize -Wrap -Property `
        @{ N='Rule';     E={ $_.RuleName } },
        @{ N='Type';     E={ $_.Type } },
        @{ N='Enforced'; E={ $_.Enforced } },
        @{ N='VMs';      E={ $_.VMs -join ', ' } },
        @{ N='Detail';   E={ $_.Description } } | Out-Host

    return $violations
}

function Test-HvDRSStorageAffinityCompliance {
    <#
    .SYNOPSIS
        Collects a live storage snapshot and checks current VM-to-CSV placement against
        all configured storage affinity rules (VmVmCsvAffinity, VmVmCsvAntiAffinity,
        VmCsvAffinity, VmCsvAntiAffinity), reporting any current violations.

    .PARAMETER ClusterName
        Target Failover Cluster. Defaults to the local cluster.

    .PARAMETER RulesPath
        Path to the JSON rule store.

    .EXAMPLE
        Test-HvDRSStorageAffinityCompliance -ClusterName 'PROD-CLUSTER'
    #>
    [CmdletBinding()]
    param(
        [string] $ClusterName,
        [string] $RulesPath = $script:HvDRSDefaultRulesPath
    )

    if (-not $ClusterName) {
        try { $ClusterName = (Get-Cluster -ErrorAction Stop).Name }
        catch { throw "No -ClusterName specified and no local cluster detected. $_" }
    }

    # See the matching comment in Invoke-HvStorageDRS.ps1 for why this captures
    # into a variable before filtering rather than piping Get-AffinityRuleSet's
    # output directly into Where-Object.
    $allRules = Get-AffinityRuleSet -Path $RulesPath -ClusterName $ClusterName
    $ruleSet  = @($allRules | Where-Object { $_.Type -in @('VmVmCsvAffinity','VmVmCsvAntiAffinity','VmCsvAffinity','VmCsvAntiAffinity') })

    if ($ruleSet.Count -eq 0) {
        Write-Host "No storage affinity rules are defined for cluster '$ClusterName'. Add rules with Add-HvDRSAffinityRule -Type VmCsvAffinity|VmCsvAntiAffinity|VmVmCsvAffinity|VmVmCsvAntiAffinity."
        return ,@()
    }

    Write-Host "Collecting storage placement snapshot..."
    $snapshot = Get-StorageSnapshot -ClusterName $ClusterName -SampleCount 0

    $violations = @(Test-StorageAffinityCompliance -Snapshot $snapshot -RuleSet $ruleSet)

    if (-not $violations -or $violations.Count -eq 0) {
        Write-Host "All $($ruleSet.Count) storage affinity rule(s) for cluster '$ClusterName' are satisfied."
        return ,@()
    }

    $hardCount = @($violations | Where-Object { $_.Enforced }).Count
    $softCount = $violations.Count - $hardCount

    Write-Host ''
    Write-Host ("── {0} Storage Rule Violation(s) — {1} hard, {2} soft ─────────────────────────" -f
        $violations.Count, $hardCount, $softCount)

    $violations | Format-Table -AutoSize -Wrap -Property `
        @{ N='Rule';     E={ $_.RuleName } },
        @{ N='Type';     E={ $_.Type } },
        @{ N='Enforced'; E={ $_.Enforced } },
        @{ N='VMs';      E={ $_.VMs -join ', ' } },
        @{ N='Detail';   E={ $_.Description } } | Out-Host

    return $violations
}
