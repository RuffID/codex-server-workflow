#requires -Version 7.5
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Command,
    [string]$RepositoryPath, [string]$ServerProfile,
    [string]$Project, [string]$Server, [string]$Action,
    [string]$Name, [int]$Lines = 100, [string]$OperationId,
    [string]$LogDate, [string]$LogMatch, [int]$LogAfter, [string]$UntilUtc,
    [string]$ExpectedFingerprint, [string]$BackupFiles, [int]$JournalMiB,
    [switch]$ReadApproved, [switch]$Confirmed, [switch]$SudoCleanup,
    [string]$Database, [string]$Query, [switch]$SqlReadApproved, [string]$Container
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$VerbosePreference = $DebugPreference = 'SilentlyContinue'
try {
    . "$PSScriptRoot/Projects.ps1"
    . "$PSScriptRoot/Connection.ps1"
    . "$PSScriptRoot/Storage.ps1"
    . "$PSScriptRoot/SqlRead/SqlRead.ps1"
    . "$PSScriptRoot/Operations.ps1"
    . "$PSScriptRoot/Workflow.ps1"
    $result = Invoke-Workflow @PSBoundParameters
    $result | ConvertTo-Json -Depth 5 -Compress
    if ($result.ContainsKey('status') -and $result.status -in 'failed','unknown','ssh-failed','host-key-mismatch','missing-settings') { exit 1 }
} catch {
    # Never serialize provider exceptions, invocation details, paths or connection data.
    $code = $_.Exception.Message
    if ($code -cnotmatch '\A(?:[a-z]+-)+[a-z]+$|\Amissing-(?:HOST|USER|PASSWORD|PORT|HOSTKEY)\z') { $code = 'client-error' }
    @{status='error'; code=$code} | ConvertTo-Json -Compress
    exit 1
}
