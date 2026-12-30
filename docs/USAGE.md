# HVDRS — Usage Guide

## Loading the Module

```powershell
Import-Module HVDRS
```

---

## Invoke-HvDRS

The primary compute balancing function. Collects cluster metrics, scores VM happiness, checks affinity rule compliance, and optionally executes live migrations.

### Syntax

```
Invoke-HvDRS
    [-ClusterName <String>]
    [-AggressionLevel <Int32>]
    [-SampleCount <Int32>]
    [-SampleIntervalSeconds <Int32>]
    [-TrendWindow <Int32>]
    [-HistoryPath <String>]
    [-CpuWeight <Single>]
    [-MemoryWeight <Single>]
    [-MaxDestinationNetworkUtil <Single>]
    [-DestinationMemoryReserveMB <Int32>]
    [-RulesPath <String>]
    [-SoftRuleViolationPenalty <Single>]
    [-RuleComplianceBonus <Single>]
    [-RecommendOnly]
    [-MaintenanceLockFile <String>]
    [-AutomationOverridesPath <String>]
    [-WebhookUrl <String>]
    [-WriteEventLog]
    [-PassThru]
    [-WhatIf]
    [-Verbose]
```

### Parameters

| Parameter | Type | Default | Description |
|---|---|---|---|
| `-ClusterName` | String | Local cluster | Target Failover Cluster name |
| `-AggressionLevel` | Int (1–5) | 3 | Migration sensitivity (see table below) |
| `-SampleCount` | Int | 5 | CPU counter samples to average per node |
| `-SampleIntervalSeconds` | Int | 2 | Seconds between CPU samples |
| `-TrendWindow` | Int (1–10) | 1 | Passes to average node CPU/network and VM CPU/memory-pressure over before scoring; 1 = disabled (see [Trend Smoothing](#trend-smoothing) below) |
| `-HistoryPath` | String | `$env:ProgramData\HvDRS\history\<ClusterName>.json` | Rolling history file used when `-TrendWindow` > 1 |
| `-CpuWeight` | Float (0–1) | 0.5 | CPU happiness weight in combined score |
| `-MemoryWeight` | Float (0–1) | 0.5 | Memory happiness weight in combined score |
| `-MaxDestinationNetworkUtil` | Float (0–100) | 70.0 | NIC utilization % above which a node is excluded as a migration target |
| `-DestinationMemoryReserveMB` | Int | 512 | Free memory (MB) that must remain on destination after migration |
| `-RulesPath` | String | `$env:ProgramData\HvDRS\rules.json` | Path to the affinity/anti-affinity rule store; rule checking is skipped if the file does not exist |
| `-SoftRuleViolationPenalty` | Float (0–100) | 25.0 | Score penalty applied when a proposed move would break a soft rule |
| `-RuleComplianceBonus` | Float (0–100) | 25.0 | Score bonus applied when a proposed move would fix an existing soft rule violation |
| `-RecommendOnly` | Switch | — | Print recommendations but never execute migrations |
| `-MaintenanceLockFile` | String | `$env:ProgramData\HvDRS\maintenance.lock` | Path to the maintenance lock file checked each pass |
| `-AutomationOverridesPath` | String | `$env:ProgramData\HvDRS\automation-overrides.json` | Path to the per-VM automation-level override store (see [Per-VM Automation-Level Overrides](#per-vm-automation-level-overrides)) |
| `-WebhookUrl` | String | — | POST a JSON pass summary to this URL on completion (see [Notifications](#webhook--event-log-notifications)) |
| `-WriteEventLog` | Switch | — | Write the same JSON pass summary to the Application event log (source `HVDRS`) |
| `-PassThru` | Switch | — | Emit structured recommendation objects to the pipeline in addition to console output |
| `-WhatIf` | Switch | — | Standard PowerShell dry-run; shows what would be done |
| `-Verbose` | Switch | — | Prints per-node collection progress |

### Aggression Levels

| Level | Trigger threshold | Min improvement | Typical use |
|-------|------------------|-----------------|-------------|
| 1 | Score < 30 | +40 pts | Conservative — only severe imbalance |
| 2 | Score < 40 | +30 pts | Cautious |
| **3** | **Score < 50** | **+20 pts** | **Default — balanced** |
| 4 | Score < 60 | +15 pts | Proactive |
| 5 | Score < 70 | +10 pts | Aggressive — favor balance over stability |

A VM triggers when its combined score, its CPU happiness or its memory happiness is below the threshold (a resource with weight 0 is ignored). The minimum improvement is always measured on the combined score.

If a move fails, or you decline it at a `-Confirm` prompt, later moves in the same pass that relied on it are skipped and replanned next time: moves onto the node it should have left, and moves that would now break an enforced rule.

---

## Common Scenarios

### Preview recommendations without migrating

```powershell
Invoke-HvDRS -ClusterName 'PROD-CLUSTER' -WhatIf
```

`-WhatIf` is the standard PowerShell dry-run. HVDRS will collect metrics, print the node summary, VM happiness scores, and the migration recommendation table — then stop without calling `Move-ClusterVirtualMachineRole`.

### Auto-migrate at default settings

```powershell
Invoke-HvDRS -ClusterName 'PROD-CLUSTER'
```

### Auto-migrate with verbose collection progress

```powershell
Invoke-HvDRS -ClusterName 'PROD-CLUSTER' -Verbose
```

### Increase aggression to rebalance more proactively

```powershell
Invoke-HvDRS -ClusterName 'PROD-CLUSTER' -AggressionLevel 4
```

### Weight memory more heavily than CPU

Useful for clusters where memory contention is the primary pain point (e.g., dense VDI or database workloads):

```powershell
Invoke-HvDRS -ClusterName 'PROD-CLUSTER' -CpuWeight 0.3 -MemoryWeight 0.7
```

### Tighten the network gate

Prevent migrations to hosts already carrying significant network load:

```powershell
Invoke-HvDRS -ClusterName 'PROD-CLUSTER' -MaxDestinationNetworkUtil 50
```

### Run as a monitoring-only pass (never migrates)

```powershell
Invoke-HvDRS -ClusterName 'PROD-CLUSTER' -RecommendOnly
```

Unlike `-WhatIf` (which is typed interactively each time), `-RecommendOnly` is designed to be baked into a scheduled task action string to create a **permanent monitoring job** that logs happiness scores and recommendations without ever touching workloads.

### Consume recommendations programmatically

```powershell
Invoke-HvDRS -ClusterName 'PROD-CLUSTER' -RecommendOnly -PassThru | Format-List *
```

`-PassThru` emits each migration recommendation as a structured object (in addition to the normal console output) for scripts or external integrations that need the data rather than formatted text — e.g. the optional VMM PRO Tips integration in [`ProPack/PROPACK.md`](ProPack/PROPACK.md).

### Increase sampling accuracy

Collect more CPU samples over a longer window before deciding:

```powershell
Invoke-HvDRS -ClusterName 'PROD-CLUSTER' -SampleCount 10 -SampleIntervalSeconds 5
```

---

## Trend Smoothing

`-SampleCount`/`-SampleIntervalSeconds` average CPU counter samples *within* one pass. `-TrendWindow` goes further: it averages a node's CPU/network utilization and a VM's CPU/memory-pressure *across consecutive passes*, so a single unlucky sample (a brief spike caught right at collection time) doesn't trigger a migration a moment later would have shown was unnecessary.

```powershell
# Average this pass with the previous 2 (3-pass rolling window)
Invoke-HvDRS -ClusterName 'PROD-CLUSTER' -TrendWindow 3
```

- Default is `-TrendWindow 1` — disabled, identical to prior behavior. No history file is written unless you opt in.
- History persists at `-HistoryPath` (default `$env:ProgramData\HvDRS\history\<ClusterName>.json`) between calls — this only makes sense for a **recurring** job (a scheduled task running `Invoke-HvDRS` every few minutes), since a single one-off run has nothing to average against yet.
- Capacity fields (free memory, logical processor count) are never smoothed — they reflect current headroom, not a multi-pass trend.
- A VM or node that appears in only some of the recent passes (added/removed between them) is simply averaged over however many entries it does appear in.
- A `-WhatIf` preview still smooths against existing history so the preview is representative, but never writes to the history file — a dry run never advances the window a real pass relies on.
- History is automatically reset after any pass that actually executes at least one migration. Without this, the rolling average for a node/VM that just moved would keep including its pre-migration samples for up to `-TrendWindow` more passes, working against the very rebalancing that just happened. The next pass simply bootstraps a fresh single-entry window, the same as a missing history file.

---

## Maintenance Mode

Maintenance mode suspends all migration execution — for both `Invoke-HvDRS` and `Invoke-HvStorageDRS` — without modifying Task Scheduler or the scheduled task action. Drop the lock file to pause; delete it to resume.

### Enable maintenance mode

```powershell
Enable-HvDRSMaintenance -Reason 'Patch Tuesday patching window'
```

Output:
```
HvDRS maintenance mode ENABLED.
  Lock file : C:\ProgramData\HvDRS\maintenance.lock
  Reason    : Patch Tuesday patching window
  Run Disable-HvDRSMaintenance to resume automatic migrations.
```

While the lock file is present, `Invoke-HvDRS` and `Invoke-HvStorageDRS` still run their full collection and scoring passes but print:

```
[14:32:01] Maintenance lock active (C:\ProgramData\HvDRS\maintenance.lock). Metrics will be collected and scored but no migrations will run.
```

### Check maintenance status

```powershell
Get-HvDRSMaintenanceStatus
```

```
MaintenanceActive : True
LockFile          : C:\ProgramData\HvDRS\maintenance.lock
Reason            : Patch Tuesday patching window — enabled 2026-06-18 14:30:00
```

### Disable maintenance mode

```powershell
Disable-HvDRSMaintenance
```

```
HvDRS maintenance mode DISABLED. Automatic migrations will resume on the next pass.
```

### Use -WhatIf with maintenance helpers

```powershell
# Preview lock file creation without actually creating it
Enable-HvDRSMaintenance -Reason 'Test' -WhatIf
```

---

## Node Maintenance Mode (Evacuation)

`Enable-HvDRSMaintenance` (above) freezes migrations cluster-wide but doesn't move anything off a specific node. `Enter-HvDRSNodeMaintenance` is the complementary, active operation — a Hyper-V-cluster analog of vSphere's "Enter Maintenance Mode": it live-migrates every VM off a named node using the same happiness-aware destination selection `Invoke-HvDRS` uses (Network-Aware gate, memory reserve, possible-owner constraints, affinity-rule impact), then pauses the node so it stops receiving new placements.

```powershell
# Preview the evacuation plan without moving anything or pausing the node
Enter-HvDRSNodeMaintenance -ClusterName 'PROD-CLUSTER' -NodeName 'HV-NODE3' -WhatIf

# Drain and pause the node for real
Enter-HvDRSNodeMaintenance -ClusterName 'PROD-CLUSTER' -NodeName 'HV-NODE3'

# ... perform hardware/OS maintenance on HV-NODE3 ...

# Resume the node so it can receive placements again
Exit-HvDRSNodeMaintenance -ClusterName 'PROD-CLUSTER' -NodeName 'HV-NODE3'

# Check paused/up state for all nodes (or a specific one)
Get-HvDRSNodeMaintenanceStatus -ClusterName 'PROD-CLUSTER'
Get-HvDRSNodeMaintenanceStatus -ClusterName 'PROD-CLUSTER' -NodeName 'HV-NODE3'
```

If any VM on the node has no valid destination (e.g. a hard `VmHostAffinity` rule leaves nowhere else it's allowed to run), **the node is not paused** — pausing it would strand that VM there indefinitely. The returned object's `AllPlaced` / `NodePaused` fields report this; check them (or the console warning) before assuming the node is safe to take down.

For the duration of the evacuation, `Enter-HvDRSNodeMaintenance` holds the same HVDRS maintenance lock `Enable-HvDRSMaintenance` uses (`-MaintenanceLockFile`, same default path), so a concurrently-scheduled `Invoke-HvDRS`/`Invoke-HvStorageDRS` pass can't migrate a VM back onto the node while it's still being drained. If the cluster was already in a maintenance window before the call, that state is left as-is; otherwise the lock is released once the evacuation finishes (whether or not the node ends up paused). `-WhatIf` never actually takes the lock.

VMs tied together by an enforced `VmVmAffinity` rule are evacuated as a group, one after the other, to a node with room for all of them. If one member can't be moved, the members still waiting stay with it. If no metrics could be collected from the node (WinRM down, wrong name, already paused), the function throws instead of treating the node as empty.

Only VMs the snapshot reports as **Running** are evacuated. Stopped/saved VMs and any other (non-VM) cluster role still owned by the node — a file share witness, a generic service, a SQL AG listener — are not moved by this function; pausing the node doesn't move them either. They're surfaced via a console warning and the returned object's `OtherRolesOnNode` property (`Name`, `GroupType`) rather than silently left behind, so you know to handle them separately before taking the node down.

---

## Understanding Invoke-HvDRS Output

A typical `Invoke-HvDRS` run produces four sections:

### 1. Node Summary

```
── Node Summary ──────────────────────────────────────────────────────────────

Node     CPU %  Mem Used  Mem Free   Net %  VMs
----     -----  --------  --------   -----  ---
HV-NODE1  78.4  81920 MB   6144 MB    12.3    8
HV-NODE2  31.2  49152 MB  38912 MB     4.1    4
HV-NODE3  42.8  61440 MB  26624 MB     6.7    6
```

### 2. Rule Violation Summary (if rules are configured)

When affinity rules are loaded, a violation table is printed before the VM scores:

```
── 1 Rule Violation(s) Detected — 1 hard, 0 soft ────────────────────────────

Rule        Type               Hard  VMs         Detail
----        ----               ----  ---         ------
DC-Anti     VmVmAntiAffinity   True  DC1, DC2    Anti-affinity rule 'DC-Anti': 'DC1', 'DC2' co-located on 'HV-NODE1'
```

### 3. VM Happiness Scores

```
── VM Happiness Scores ───────────────────────────────────────────────────────

VM            Host      CPU Happy  Mem Happy  Score  Status
--            ----      ---------  ---------  -----  ------
WEB-01        HV-NODE1        0.0       72.0   36.0  UNHAPPY
WEB-02        HV-NODE1        4.3       88.0   46.2  Uncomfortable
SQL-PROD-01   HV-NODE1       21.4       85.0   53.2  Uncomfortable
DB-DEV-01     HV-NODE3       95.0       95.0   95.0  Happy
APP-01        HV-NODE2      100.0      100.0  100.0  Happy
```

Scores are always sorted ascending (most unhappy first) so problems are immediately visible.

| Score range | Status label |
|---|---|
| 80–100 | Happy |
| 50–79 | Uncomfortable |
| 0–49 | UNHAPPY |

### 4. Migration Recommendations

The `Trigger` column shows whether each migration was driven by rule compliance or by happiness scoring:

```
── 2 Migration Recommendation(s) ─────────────────────────────────────────────

VM     From      To        Score Before  Score After  Delta   CPU Δ          Mem Δ          Trigger
--     ----      --        ------------  -----------  -----   -----          -----          -------
DC1    HV-NODE1  HV-NODE2            88         90.0  +2.0   100.0 → 100.0  88.0 → 88.0   Compliance: Anti-affinity rule 'DC-Anti': ...
WEB-01 HV-NODE1  HV-NODE3            36         82.1  +46.1  0.0 → 100.0   72.0 → 72.0   Happiness
```

Compliance migrations appear first in the plan and are executed regardless of happiness threshold — they fix hard-rule violations. Happiness migrations follow and obey the normal aggression-level thresholds.

When running without `-WhatIf` or `-RecommendOnly`, migrations execute immediately after the table is printed.

---

## Invoke-HvStorageDRS

Balances Cluster Shared Volume utilization by live-migrating VM storage (VHDs + config) between CSVs while the VMs remain running.

### Syntax

```
Invoke-HvStorageDRS
    [-ClusterName <String>]
    [-AggressionLevel <Int32>]
    [-SampleCount <Int32>]
    [-SampleIntervalSeconds <Int32>]
    [-SpaceWeight <Single>]
    [-IoWeight <Single>]
    [-MinFreeGBReserve <Int32>]
    [-RecommendOnly]
    [-MaintenanceLockFile <String>]
    [-AutomationOverridesPath <String>]
    [-WebhookUrl <String>]
    [-WriteEventLog]
    [-PassThru]
    [-WhatIf]
    [-Verbose]
```

### Parameters

| Parameter | Type | Default | Description |
|---|---|---|---|
| `-ClusterName` | String | Local cluster | Target Failover Cluster name |
| `-AggressionLevel` | Int (1–5) | 3 | Migration sensitivity — same thresholds as Invoke-HvDRS |
| `-SampleCount` | Int | 3 | I/O counter samples to average per CSV. Set to 0 to skip I/O collection entirely |
| `-SampleIntervalSeconds` | Int | 5 | Seconds between I/O samples |
| `-SpaceWeight` | Float (0–1) | 0.7 | Weight of space happiness in combined CSV score |
| `-IoWeight` | Float (0–1) | 0.3 | Weight of I/O (latency) happiness. Silently dropped for CSVs where counters are unavailable |
| `-MinFreeGBReserve` | Int | 50 | Free space (GB) that must remain on the destination CSV after VHDs land |
| `-RecommendOnly` | Switch | — | Print the migration plan but never call Move-VMStorage |
| `-MaintenanceLockFile` | String | `$env:ProgramData\HvDRS\maintenance.lock` | Shared with Invoke-HvDRS; one lock file pauses both |
| `-AutomationOverridesPath` | String | `$env:ProgramData\HvDRS\automation-overrides.json` | Shared with Invoke-HvDRS — a VM pinned to Manual (see [Per-VM Automation-Level Overrides](#per-vm-automation-level-overrides)) gets a storage recommendation but is never moved |
| `-WebhookUrl` | String | — | POST a JSON pass summary to this URL on completion |
| `-WriteEventLog` | Switch | — | Write the same JSON pass summary to the Application event log (source `HVDRS`) |
| `-PassThru` | Switch | — | Emit structured storage recommendation objects to the pipeline in addition to console output — consumed by the optional ProPack storage PRO Tips probe (see [ProPack/PROPACK.md](../ProPack/PROPACK.md)) |
| `-WhatIf` | Switch | — | Standard PowerShell dry-run |
| `-Verbose` | Switch | — | Shows per-CSV counter collection progress |

### CSV Happiness Scoring

**Space happiness** — based on free space percentage:

| Free % | Score |
|---|---|
| ≥ 40% | 100 |
| 20–40% | 50 + (pct – 20) × 2.5 |
| 10–20% | (pct – 10) × 5 |
| < 10% | 0 |

**IO happiness** — based on average disk transfer latency (`LatencyMs`). When latency counters are unavailable the IO weight is dropped and scoring falls back to space-only automatically.

| Latency | Score |
|---|---|
| ≤ 5 ms | 100 |
| 5–20 ms | 100 − (lat − 5) × 6.67 |
| > 20 ms | 0 |

### How a happiness-based storage move is chosen

Unlike compute rebalancing (which moves at most one VM per pass), a badly-unhappy CSV can have more than one VM moved off it in the same pass: after each planned move, the source CSV is re-scored against the simulated (post-move) state, and another move is planned if it's still below the aggression threshold and a beneficial one is available — one 200 GB VM rarely brings a multi-terabyte CSV's space score up on its own.

A candidate destination is never chosen if accepting the VM would leave *it* below the aggression threshold — whether it was already unhappy (piling more load onto a struggling CSV) or the move alone would make it so. HvStorageDRS won't fix one CSV by breaking another. (This guard applies only to happiness-driven moves; a hard storage-affinity-rule compliance fix is applied regardless of the happiness cost, same as compute.)

**What triggers a move:** a combined score or a space happiness below the threshold. High latency alone never does, because the planner can't predict how much latency a move would remove; it prints a warning instead. A CSV with bad latency is never chosen as a destination.

**VMs with disks on several CSVs:** only the disks on the CSV being relieved are moved. The other disks and the VM's configuration files stay where they are. Such a VM is skipped while it has a checkpoint.

### Common Scenarios

```powershell
# Dry run — see what would be moved
Invoke-HvStorageDRS -ClusterName 'PROD-CLUSTER' -WhatIf

# Space-only scoring (skip I/O counter collection)
Invoke-HvStorageDRS -ClusterName 'PROD-CLUSTER' -SampleCount 0

# Aggressive rebalancing; require 100 GB headroom after each move
Invoke-HvStorageDRS -ClusterName 'PROD-CLUSTER' -AggressionLevel 5 -MinFreeGBReserve 100

# Pure space scoring — ignore latency weighting entirely
Invoke-HvStorageDRS -ClusterName 'PROD-CLUSTER' -SpaceWeight 1.0 -IoWeight 0.0
```

### Relationship to Invoke-HvDRS

`Invoke-HvDRS` and `Invoke-HvStorageDRS` are independent passes that can be run in sequence:

```powershell
# Rebalance compute placement, then storage placement
Invoke-HvDRS        -ClusterName 'PROD-CLUSTER'
Invoke-HvStorageDRS -ClusterName 'PROD-CLUSTER'
```

Both honour the same maintenance lock file, so `Enable-HvDRSMaintenance` suspends both.

### Understanding the Output

A typical run produces three sections:

```
── CSV Summary ───────────────────────────────────────────────────────────────

CSV       Owner    Total GB  Used GB  Free GB  Used %  Read IOPS  Write IOPS  Latency ms
---       -----    --------  -------  -------  ------  ---------  ----------  ----------
Volume1   HV-NODE1   2048.0   1945.0    103.0    94.9       2450        1100        12.4
Volume2   HV-NODE2   2048.0    512.0   1536.0    25.0        340         120         2.1

── CSV Happiness Scores ──────────────────────────────────────────────────────

CSV      Space Happy  IO Happy  Score  Status
---      -----------  --------  -----  ------
Volume1          0.0      15.3    4.6  CRITICAL
Volume2        100.0     100.0  100.0  Healthy

── 2 Storage Migration Recommendation(s) ────────────────────────────────────

VM      Host      From CSV  To CSV   Data GB  Src Score    Dst Score    Src Free GB    Delta
--      ----      --------  ------   -------  ---------    ---------    -----------    -----
SQL-01  HV-NODE1  Volume1   Volume2   500.0   4.6 → 28.3  100.0 → 75.5  103 → 603   +23.7
APP-01  HV-NODE1  Volume1   Volume2   200.0   4.6 → 38.7   75.5 → 65.2  103 → 303   +34.1
```

---

## Affinity and Anti-Affinity Rules

HvDRS supports four rule types that constrain where VMs may run. Rules are stored in a shared JSON file (default: `$env:ProgramData\HvDRS\rules.json`) and automatically loaded by `Invoke-HvDRS` each pass. Rules are **scoped per cluster** — the shared file can hold rules for multiple clusters without interference.

| Rule Type | Effect |
|---|---|
| `VmVmAffinity` | Keep the listed VMs on the same host |
| `VmVmAntiAffinity` | Keep the listed VMs on different hosts |
| `VmHostAffinity` | Run the listed VMs only on the specified hosts |
| `VmHostAntiAffinity` | Never run the listed VMs on the specified hosts |

### Hard vs Soft Rules

Add `-Enforced` when creating a rule to make it **hard**:

- **Hard rule**: HvDRS will *never* execute a migration that would break it, and will proactively schedule compliance migrations to fix existing violations. For a `VmVmAffinity`/`VmVmAntiAffinity` rule (or the storage `VmVmCsvAffinity`/`VmVmCsvAntiAffinity` equivalents) covering three or more VMs, this can take more than one migration in the same pass — e.g. separating three VMs that all share one host needs two moves, since no single move can fully satisfy all three at once.
- **Soft rule** (default): violations lower the candidate score by `-SoftRuleViolationPenalty` (default: 25 pts), but the migration is not blocked.

### Managing Rules

#### Add a rule

The `-ClusterName` parameter scopes each rule to a specific cluster. If omitted, HVDRS detects the local cluster automatically.

```powershell
# Hard anti-affinity — domain controllers must never share a host
Add-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' `
                      -Name 'DC Anti-Affinity' -Type VmVmAntiAffinity `
                      -VMs 'DC-01','DC-02' -Enforced

# Soft affinity — web tier VMs prefer to be together
Add-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' `
                      -Name 'Web Tier Affinity' -Type VmVmAffinity `
                      -VMs 'WEB-01','WEB-02','WEB-03'

# Hard host affinity — SQL licensed only on nodes with SQL SA coverage
Add-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' `
                      -Name 'SQL Licensing' -Type VmHostAffinity `
                      -VMs 'SQL-PROD-01' -Hosts 'HV-NODE1','HV-NODE2' -Enforced

# Hard host anti-affinity — dev VMs must never run on production nodes
Add-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' `
                      -Name 'Dev Isolation' -Type VmHostAntiAffinity `
                      -VMs 'DEV-01','DEV-02' -Hosts 'HV-NODE1','HV-NODE2' -Enforced
```

#### List rules

```powershell
# All rules for a specific cluster
Get-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER'

# All rules across all clusters (omit -ClusterName)
Get-HvDRSAffinityRule

# Filter by type (within a cluster)
Get-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' -Type VmVmAntiAffinity

# Rules referencing a specific VM
Get-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' -VmName 'SQL-PROD-01'

# Wildcard name search
Get-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' -Name 'DC*'
```

#### Modify a rule

Rules are modified by `RuleId` (a GUID). The `RuleId` is globally unique so no cluster scoping is needed for updates.

```powershell
$id = (Get-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' -Name 'Web Tier Affinity').RuleId

# Add a VM to the group
Set-HvDRSAffinityRule -RuleId $id -AddVMs 'WEB-04'

# Promote from soft to hard
Set-HvDRSAffinityRule -RuleId $id -Enforced $true

# Rename
Set-HvDRSAffinityRule -RuleId $id -NewName 'Web Tier Co-location'
```

#### Remove a rule

```powershell
# Remove by name, scoped to a cluster (safe when the same name exists in multiple clusters)
Remove-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' -Name 'DC Anti-Affinity'

# Remove by globally-unique RuleId (no cluster scoping required)
Remove-HvDRSAffinityRule -RuleId 'xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx'
```

#### Check current compliance

```powershell
Test-HvDRSAffinityCompliance -ClusterName 'PROD-CLUSTER'
```

This collects a live snapshot and prints any violated rules without executing any migrations. It returns the violation objects so you can pipe them for further processing.

### Per-Cluster Scoping

Rules for different clusters coexist in the same JSON file without interference. This allows a single management host to maintain rules for multiple clusters:

```powershell
# Rules for PROD-CLUSTER
Add-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' -Name 'DC Anti-Affinity' `
                      -Type VmVmAntiAffinity -VMs 'DC-01','DC-02' -Enforced

# Rules for DR-CLUSTER — same rule name is allowed in a different cluster
Add-HvDRSAffinityRule -ClusterName 'DR-CLUSTER' -Name 'DC Anti-Affinity' `
                      -Type VmVmAntiAffinity -VMs 'DC-DR-01','DC-DR-02' -Enforced

# Returns only PROD-CLUSTER rules
Get-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER'

# Returns only DR-CLUSTER rules
Get-HvDRSAffinityRule -ClusterName 'DR-CLUSTER'

# Returns all rules from all clusters
Get-HvDRSAffinityRule

# Remove only the PROD-CLUSTER copy — the DR-CLUSTER copy is untouched
Remove-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' -Name 'DC Anti-Affinity'
```

`Invoke-HvDRS` automatically filters to the target cluster's rules each pass — no additional configuration is needed.

### How Rules Integrate with Invoke-HvDRS

Each `Invoke-HvDRS` pass runs two migration planning passes:

1. **Compliance pass** — scans for hard-rule violations and generates proactive migrations to fix them. These appear first in the plan with `Trigger: Compliance: <reason>`.
2. **Happiness pass** — scores each unhappy VM's candidate destinations, applying a penalty for soft-rule breaks and a bonus for soft-rule fixes, then selects the net-best option.

Hard-rule checks block any happiness-based migration that would create a new violation, regardless of how much happiness improvement it would deliver.

### Using a Custom Rule File

```powershell
# Manage rules in a project-specific file
Add-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' -Name 'App Affinity' -Type VmVmAffinity `
                      -VMs 'APP-01','APP-02' -RulesPath D:\Config\my-rules.json

# Run HvDRS against the same file
Invoke-HvDRS -ClusterName 'PROD-CLUSTER' -RulesPath D:\Config\my-rules.json
```

---

## VM/Host/CSV Groups

Instead of listing the same VMs, hosts, or CSVs directly on multiple rules, define a reusable named group once and reference it — the same "VM/Host DRS Group" concept vSphere exposes. Group membership is resolved **dynamically** every time a rule is loaded: editing a group with `Set-HvDRSGroup` takes effect on the very next `Invoke-HvDRS`/`Invoke-HvStorageDRS` pass, with no need to touch the rules that reference it.

```powershell
# Define a group of VMs
Add-HvDRSGroup -ClusterName 'PROD-CLUSTER' -Name 'SQL VMs' -Type Vm -Members 'SQL-PROD-01','SQL-PROD-02','SQL-PROD-03'

# Define a group of hosts
Add-HvDRSGroup -ClusterName 'PROD-CLUSTER' -Name 'Rack A' -Type Host -Members 'HV-NODE1','HV-NODE2'

# Define a group of CSVs
Add-HvDRSGroup -ClusterName 'PROD-CLUSTER' -Name 'Tier1 Storage' -Type Csv -Members 'Volume1','Volume2'

# Reference groups from a rule instead of (or alongside) literal names
Add-HvDRSAffinityRule -ClusterName 'PROD-CLUSTER' -Name 'SQL Rack Affinity' `
                      -Type VmHostAffinity -VMGroups 'SQL VMs' -HostGroups 'Rack A' -Enforced

# Add a new VM to the group later — SQL Rack Affinity picks it up automatically
Set-HvDRSGroup -GroupId (Get-HvDRSGroup -ClusterName 'PROD-CLUSTER' -Name 'SQL VMs').GroupId -AddMembers 'SQL-PROD-04'

# List / remove groups
Get-HvDRSGroup -ClusterName 'PROD-CLUSTER'
Remove-HvDRSGroup -ClusterName 'PROD-CLUSTER' -Name 'Rack A'
```

`Add-HvDRSAffinityRule`/`Set-HvDRSAffinityRule` accept `-VMGroups`/`-HostGroups`/`-CSVGroups` alongside the existing `-VMs`/`-Hosts`/`-CSVs` — a rule's final membership at evaluation time is the union of both. Groups are stored separately (`$env:ProgramData\HvDRS\groups.json` by default) and, like rules, are scoped per cluster.

---

## Per-VM Automation-Level Overrides

Pin a specific VM to **Manual** automation so HVDRS keeps scoring and recommending migrations for it — the recommendation still shows up in console output and `-PassThru` results — but never actually executes one, mirroring vSphere DRS's per-VM automation-level override. Useful for a change-managed workload that needs a human to approve every move.

```powershell
# Pin a VM to Manual
Set-HvDRSVMAutomationLevel -ClusterName 'PROD-CLUSTER' -VMName 'SQL-PROD-01' -AutomationLevel Manual -Reason 'Change-managed workload'

# Invoke-HvDRS / Invoke-HvStorageDRS now skip execution for this VM only —
# console output shows "Skipping 'SQL-PROD-01' — pinned to Manual automation"
Invoke-HvDRS -ClusterName 'PROD-CLUSTER'

# List current overrides
Get-HvDRSVMAutomationLevel -ClusterName 'PROD-CLUSTER'

# Revert to the default (FullyAutomated)
Remove-HvDRSVMAutomationLevel -ClusterName 'PROD-CLUSTER' -VMName 'SQL-PROD-01'
```

The override store is shared between `Invoke-HvDRS` and `Invoke-HvStorageDRS` — automation level is a per-VM setting, not a compute-vs-storage one, matching vSphere.

---

## What-If Capacity Forecasting

`Get-HvDRSCapacityForecast` is read-only — it never migrates or moves anything — and answers two "what if" questions:

```powershell
# Can HV-NODE3 be safely drained for hardware maintenance right now?
Get-HvDRSCapacityForecast -ClusterName 'PROD-CLUSTER' -RemoveNode 'HV-NODE3'

# Would a new 64-core / 256 GB node meaningfully help the cluster?
Get-HvDRSCapacityForecast -ClusterName 'PROD-CLUSTER' -AddNode 'HV-NODE9' -AddNodeCpuCores 64 -AddNodeMemoryMB 262144
```

`-RemoveNode` runs every VM currently on that node through the same destination-selection logic `Enter-HvDRSNodeMaintenance` uses and reports each VM's projected happiness plus whether it could be placed at all (`Feasible` on the returned object). `-AddNode` checks which of the cluster's currently-unhappy VMs a hypothetical new node (with the CPU/memory/network specs you specify) could absorb, and by how much — deliberately ignoring the real cluster's possible-owner configuration, since the whole point is evaluating a node before you've set that up.

---

## Webhook / Event Log Notifications

Both `Invoke-HvDRS` and `Invoke-HvStorageDRS` can notify an external system when a pass completes:

```powershell
# POST a JSON summary to a webhook (e.g. a Teams/Slack incoming webhook, or your own endpoint)
Invoke-HvDRS -ClusterName 'PROD-CLUSTER' -WebhookUrl 'https://example.org/hvdrs-hook'

# Write the same summary to the Windows Application event log (source: HVDRS)
Invoke-HvDRS -ClusterName 'PROD-CLUSTER' -WriteEventLog

# Both at once
Invoke-HvStorageDRS -ClusterName 'PROD-CLUSTER' -WebhookUrl 'https://example.org/hvdrs-hook' -WriteEventLog
```

The payload carries `ClusterName`, `GeneratedAt`, `Mode`, `RecommendationCount`, `ExecutedCount`, `FailedCount`, and `ViolationCount`. A failed webhook POST or event log write is logged with `Write-Warning` and never fails the pass itself — notifications are best-effort.

---

## Tuning Guide

### The cluster looks balanced but VMs are still slow

If most VMs are scoring 50–60, level 3 won't trigger unless their CPU or memory happiness on its own is below 50. Try level 4 or 5 and monitor for excessive migration churn.

### Too many migrations are triggering on minor load spikes

Increase `SampleCount` and `SampleIntervalSeconds` to smooth out transient spikes before acting:

```powershell
Invoke-HvDRS -SampleCount 15 -SampleIntervalSeconds 4
```

Or raise the minimum improvement threshold by using a lower aggression level.

### Migrations are not considering a node that has capacity

Check two things:

1. **Network gate** — the node's NIC utilization may be above `-MaxDestinationNetworkUtil`. Check with:
   ```powershell
   Invoke-HvDRS -ClusterName 'PROD-CLUSTER' -Verbose -WhatIf
   ```
   The Verbose output shows which nodes were excluded and why.

2. **Possible owners** — the VM's cluster resource may restrict which nodes it can run on. Check with:
   ```powershell
   Get-ClusterOwnerNode -Cluster 'PROD-CLUSTER' -Resource 'Virtual Machine MyVM'
   ```
   HVDRS reads possible owners from the `Virtual Machine <VMName>` resource (the default name Failover Cluster Manager gives it). An empty list means every node is allowed. If the resource has a non-default name, the lookup fails and HVDRS treats all nodes as eligible (visible with `-Verbose`).

### CSV IO happiness scores are all null

Some Windows configurations don't expose CSV volumes as `\LogicalDisk\*` performance counter instances. If latency counters are unavailable, HVDRS automatically falls back to space-only scoring with a verbose warning. Run with `-Verbose` to see which CSVs failed counter collection. Alternatively, use `-SampleCount 0` to skip IO collection entirely and score on space only.

### Dynamic Memory pressure counter is unavailable

If a VM's `\Hyper-V Dynamic Memory VM\Current Pressure` counter cannot be read, HVDRS assumes pressure = 100 (fully balanced). The VM will not be penalized — memory happiness falls back to the host memory utilization proxy.

### Memory happiness seems low for VMs with static RAM

Static-RAM VMs use host memory utilization as a proxy for memory happiness. If the host is heavily provisioned but VMs are not actually paging, consider enabling Dynamic Memory on those VMs so HVDRS can use the more accurate pressure counter.

---

## Example: Full Automation with Logging

```powershell
# Wrapper script for Task Scheduler
$logDir = 'C:\Logs\HvDRS'
if (-not (Test-Path $logDir)) { New-Item -Path $logDir -ItemType Directory | Out-Null }

$logFile = Join-Path $logDir ("hvdrs_{0}.log" -f (Get-Date -Format 'yyyyMMdd'))

Import-Module HVDRS

# Compute DRS pass
Invoke-HvDRS `
    -ClusterName    'PROD-CLUSTER' `
    -AggressionLevel 3 `
    -Verbose `
    *>> $logFile

# Storage DRS pass
Invoke-HvStorageDRS `
    -ClusterName    'PROD-CLUSTER' `
    -AggressionLevel 3 `
    -Verbose `
    *>> $logFile
```

Rotate or archive `$logDir` on a schedule to prevent unbounded growth.
