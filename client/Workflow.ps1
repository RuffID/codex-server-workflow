function Invoke-Workflow {
    param(
        [string]$Command, [string]$RepositoryPath, [string]$Project, [string]$Server,
        [string]$Action, [string]$Name, [int]$Lines = 100, [string]$OperationId,
        [string]$ExpectedFingerprint, [string]$BackupFiles, [int]$JournalMiB,
        [switch]$ReadApproved, [switch]$Confirmed
    )
    $root = Get-RepositoryRoot $RepositoryPath
    if ($ExpectedFingerprint -and $Command -cne 'Fingerprint') { throw 'unexpected-fingerprint' }
    if ($BackupFiles -and ($Action -cne 'DeleteBackups' -or $Command -cnotin 'Prepare','Execute')) {
        throw 'unexpected-backup-files'
    }
    if ($PSBoundParameters.ContainsKey('JournalMiB') -and
        ($Command -cnotin 'Prepare','Execute' -or $Action -cnotin 'SetJournalLimit','VacuumJournal')) {
        throw 'unexpected-journal-size'
    }
    $base = Split-Path $PSScriptRoot -Parent
    $file = Join-Path $base 'config.json'
    $jira = Get-JiraRegistry
    if ($Command -ceq 'Register') {
        if (!$Confirmed) { throw 'confirmation-required' }
        return Add-Registration $jira $file $root $Project
    }
    $custom = Read-RegistryFile $file
    $binding = Resolve-Registration $jira $custom $root
    if (!$binding.keys.Count) { return @{status='unregistered'} }
    if (!$Project -and $binding.keys.Count -eq 1) { $Project = $binding.keys[0] }
    if (!$Project) { return @{status='select-project'; projects=$binding.keys} }
    if ($binding.keys -cnotcontains $Project) { throw 'project-not-registered' }
    $names = @(Get-SettingNames)
    $servers = @(Get-ServerOptions $Project $names)
    if (!$Server -and $servers.Count -eq 1) { $Server = $servers[0] }
    if (!$Server) { return @{status='select-server'; project=$Project; servers=$servers} }
    $target = Get-Target $Project $Server $names
    if ($Command -ceq 'Resolve') {
        $target.source = $binding.source
        $target.servers = $servers
        return $target
    }
    if (!$PSBoundParameters.ContainsKey('Project') -or !$PSBoundParameters.ContainsKey('Server') -or
        !$PSBoundParameters.Project -or !$PSBoundParameters.Server) { throw 'explicit-target-required' }
    if ($Command -ceq 'Fingerprint') {
        if (!$ReadApproved) { throw 'read-approval-required' }
        $settings = Get-ConnectionSettings $target -Probe
        return Invoke-PinnedTransport $settings '' -Probe -ExpectedFingerprint $ExpectedFingerprint
    }
    if ($target.missing.Count) { return @{status='missing-settings'; missing=$target.missing} }
    switch -CaseSensitive ($Command) {
        'Read' {
            if (!$ReadApproved) { throw 'read-approval-required' }
            if ($Action -cnotin 'Uptime','Disk','Memory','Processes','Containers','ContainerStats','ContainerState','ContainerLogs',
                'ServiceState','ServiceLogs','DiskUsage','DockerDisk','DockerImages','BackupFiles','ContainerMemory','SqlMemoryLimits','JournalStatus') {
                throw 'unsupported-read'
            }
            $line = Get-RemoteLine $Action $Name $Lines
            $settings = Get-ConnectionSettings $target
            $read = Invoke-PinnedTransport $settings $line
            if ($Action -cin 'Containers','ContainerStats','ContainerState','ContainerLogs' -and
                $read.status -ceq 'failed' -and $read['code'] -ceq 'docker-socket-permission-denied') {
                $read = Invoke-PinnedTransport $settings "sudo -n -- $line"
                if ($read.status -ceq 'failed' -and $read['code'] -ceq 'sudo-password-required') {
                    $read = Invoke-PinnedTransport $settings "/usr/bin/sudo -k -S -p '' -- $line"
                }
                $read.usedSudo = $true
            }
            return $read
        }
        'SqlMemory' {
            if (!$ReadApproved) { throw 'read-approval-required' }
            if ($Action -or $OperationId -or $Confirmed) { throw 'unexpected-sql-parameters' }
            $line = Get-RemoteLine 'SqlMemory' $Name 1
            if ($env:CODEX_THREAD_ID -or [Console]::IsInputRedirected) { throw 'interactive-only' }
            $settings = Get-ConnectionSettings $target
            return Invoke-PinnedTransport $settings $line -ManualSql
        }
        'Prepare' {
            if ($Confirmed -or $OperationId) { throw 'invalid-prepare' }
        }
        'Execute' {
            if (!$Confirmed -or !$OperationId) { throw 'confirmation-required' }
        }
        default { throw 'unsupported-command' }
    }
    $settings = Get-ConnectionSettings $target
    return Invoke-ChangeStep (Join-Path $base 'data') $env:CODEX_THREAD_ID $root $target $settings $Action $Name $OperationId $Confirmed $BackupFiles $JournalMiB
}
