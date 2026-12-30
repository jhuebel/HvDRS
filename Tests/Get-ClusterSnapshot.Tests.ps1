BeforeAll {
    # Runs the remote collection block in-process against stubbed cmdlets.
    function Get-ClusterNode { param($Cluster) [PSCustomObject]@{ Name = 'NODE1'; State = 'Up' } }
    function Invoke-Command { param($ComputerName, $ArgumentList, $ScriptBlock) Set-StrictMode -Off; & $ScriptBlock @ArgumentList }  # a remote session is not strict
    function Get-CimInstance {
        param($ClassName)
        if ($ClassName -eq 'Win32_Processor') { [PSCustomObject]@{ NumberOfLogicalProcessors = 32 } }
        else { [PSCustomObject]@{ TotalVisibleMemorySize = 131072MB / 1KB; FreePhysicalMemory = 65536MB / 1KB } }
    }
    function Get-NetAdapter { param([switch]$Physical) }
    function Get-NetAdapterStatistics { }
    function Start-Sleep { param($Seconds) }
    function Get-VMMemory { param($VMName) [PSCustomObject]@{ DynamicMemoryEnabled = $false } }
    function New-FakeVm($Name) {
        [PSCustomObject]@{ Name = $Name; Id = [guid]::NewGuid(); State = 'Running'; CPUUsage = 12; ProcessorCount = 4; MemoryAssigned = 8GB; MemoryDemand = 8GB }
    }
    function Get-VM { @((New-FakeVm 'Counted'), (New-FakeVm 'Fallback')) }
    function New-Sample($Path, $Instance, $Value) { [PSCustomObject]@{ Path = $Path; InstanceName = $Instance; CookedValue = $Value } }
    function Get-Counter {
        param($Counter, $SampleInterval, $MaxSamples)
        if (@($Counter) -like '*Processor Time*') { throw 'root-partition counter must not be used' }
        [PSCustomObject]@{ CounterSamples = @(
            (New-Sample '\\n1\hyper-v hypervisor logical processor(_total)\% total run time' '_total' 80.0),
            (New-Sample '\\n1\hyper-v hypervisor virtual processor(counted:hv vp 0)\% total run time' 'counted:hv vp 0' 100.0),
            (New-Sample '\\n1\hyper-v hypervisor virtual processor(counted:hv vp 1)\% total run time' 'counted:hv vp 1' 50.0)) }
    }

    . "$PSScriptRoot\..\Functions\Private\Get-ClusterSnapshot.ps1"
    $script:snap = Get-ClusterSnapshot -ClusterName 'C'
}

Describe 'Get-ClusterSnapshot CPU metrics' {
    It 'takes host CPU from the hypervisor logical processor counter' {
        $snap.Nodes[0].CpuUtilization | Should -Be 80
    }
    It "averages a VM's virtual processors" {
        ($snap.VMs | Where-Object VMName -eq 'Counted').CpuUtilization | Should -Be 75
    }
    It 'rescales the host-relative CPUUsage when the VM has no counter' {
        # 12% of 32 logical processors is 3.84 of the VM's 4 vCPUs
        ($snap.VMs | Where-Object VMName -eq 'Fallback').CpuUtilization | Should -Be 96
    }
}
