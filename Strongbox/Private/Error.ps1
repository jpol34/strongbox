function New-StrongboxError {
    # Callers tell errors apart by the id, so an id stays the same when its message changes.
    param(
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [string] $Message,
        [System.Management.Automation.ErrorCategory] $Category = 'InvalidOperation',
        [string] $Name
    )
    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), $Id, $Category, $Name)
}
