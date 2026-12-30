function Get-HvDRSDataRoot {
    <#
    .SYNOPSIS
        Resolves the root directory HvDRS uses for its rule store and lock files.

    .DESCRIPTION
        $env:HVDRS_DATA_ROOT, when set, wins. Point it at the same shared folder on
        every machine that runs HVDRS so they all use one set of rules, groups,
        pins, trend history and maintenance lock; the default is local to each machine.

        $env:ProgramData is unset on non-Windows hosts (e.g. Linux/macOS used for
        module development and Pester runs). Falling back to the OS temp directory
        keeps default parameter values evaluable there without affecting production
        behavior on Windows Server, where $env:ProgramData is always defined.
    #>
    [CmdletBinding()]
    param()

    if ($env:HVDRS_DATA_ROOT) { return $env:HVDRS_DATA_ROOT }
    if ($env:ProgramData) { $env:ProgramData } else { [System.IO.Path]::GetTempPath() }
}
