function Invoke-Workflow {
    param(
        [string]$Command, [string]$RepositoryPath, [string]$Project, [string]$Server, [string]$ServerProfile,
        [string]$Action, [string]$Name, [int]$Lines = 100, [string]$OperationId,
        [string]$LogDate, [string]$LogMatch, [int]$LogAfter, [string]$UntilUtc,
        [string]$ExpectedFingerprint, [string]$BackupFiles, [int]$JournalMiB,
        [switch]$ReadApproved, [switch]$Confirmed, [switch]$SudoCleanup,
        [string]$Database, [string]$Query, [switch]$SqlReadApproved, [string]$Container
    )
    $standalone = $PSBoundParameters.ContainsKey('ServerProfile')
    if ($standalone) {
        if ($PSBoundParameters.ContainsKey('RepositoryPath') -or $PSBoundParameters.ContainsKey('Project') -or
            $PSBoundParameters.ContainsKey('Server')) { throw 'mixed-server-targets' }
        Assert-ServerProfile $ServerProfile
        # A profile cannot collide with an absolute Windows repository path in a pending operation.
        $root = "profile:$ServerProfile"
    } else {
        $root = Get-RepositoryRoot $RepositoryPath
    }
    if ($SudoCleanup -and ($Command -cnotin 'Prepare','Execute' -or
        $Action -cnotin 'PruneImages','PruneBuildCache','DeleteBackups')) { throw 'unsupported-sudo-cleanup' }
    if ($Command -cin 'SqlSetup','SqlList','SqlRead') {
        $allowed = @('Command','RepositoryPath','Project','Server','ServerProfile')
        if ($Command -cne 'SqlSetup') { $allowed += 'Container','ReadApproved','SqlReadApproved' }
        if ($Command -ceq 'SqlRead') { $allowed += 'Database','Query' }
        foreach ($parameter in $PSBoundParameters.Keys) {
            if ($parameter -notin $allowed) { throw 'unexpected-sql-parameters' }
        }
        if ($PSBoundParameters.ContainsKey('Container') -and $Container -cnotmatch '\A[a-zA-Z0-9][a-zA-Z0-9_.-]*\z') {
            throw 'invalid-sql-container'
        }
        if ($PSBoundParameters.ContainsKey('Database') -and [string]::IsNullOrWhiteSpace($Database)) {
            throw 'invalid-sql-database'
        }
    } elseif ($PSBoundParameters.ContainsKey('Container') -or $PSBoundParameters.ContainsKey('Database') -or $PSBoundParameters.ContainsKey('Query') -or
              $PSBoundParameters.ContainsKey('SqlReadApproved')) {
        throw 'unexpected-sql-parameters'
    }
    if (($PSBoundParameters.ContainsKey('LogDate') -or $PSBoundParameters.ContainsKey('LogMatch') -or
         $PSBoundParameters.ContainsKey('LogAfter')) -and
        ($Command -cne 'Read' -or $Action -cne 'ContainerFileLogs')) {
        throw 'unexpected-log-parameters'
    }
    if ($PSBoundParameters.ContainsKey('UntilUtc') -and
        ($Command -cne 'Read' -or $Action -cne 'ContainerLogs' -or !$UntilUtc)) {
        throw 'unexpected-log-cutoff'
    }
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
    if ($Command -ceq 'Register' -and !$Confirmed) { throw 'confirmation-required' }
    if ($standalone) {
        if ($Command -ceq 'Register') {
            foreach ($parameter in $PSBoundParameters.Keys) {
                if ($parameter -notin 'Command','ServerProfile','Confirmed') { throw 'unexpected-profile-parameters' }
            }
            return Add-ServerProfile $file $ServerProfile
        }
        $profiles = @(Get-ServerProfiles (Read-RegistryFile $file))
        if ($profiles -cnotcontains $ServerProfile) {
            if ($Command -ceq 'Resolve') { return @{status='unregistered-profile'; profile=$ServerProfile} }
            throw 'profile-not-registered'
        }
        # Three components keep SSH settings and host key pins separate from every project/server pair.
        $target = New-ServerTarget $null $ServerProfile "SERVER_PROFILE_${ServerProfile}_SSH_" @(Get-SettingNames)
        $target.source = 'profile'
        $target.profile = $ServerProfile
        if ($Command -ceq 'Resolve') { return $target }
    } else {
        $jira = Get-JiraRegistry
        if ($Command -ceq 'Register') { return Add-Registration $jira $file $root $Project }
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
    }
    if ($Command -ceq 'SqlSetup') { return Get-SqlSetup $target }
    if ($Command -cin 'SqlList','SqlRead') {
        if (!$ReadApproved) { throw 'read-approval-required' }
        if (!$SqlReadApproved) { throw 'sql-read-approval-required' }
        return Invoke-SqlRead $target $Container $Database $Query -ListOnly:($Command -ceq 'SqlList')
    }
    if ($Command -ceq 'Fingerprint') {
        if (!$ReadApproved) { throw 'read-approval-required' }
        $settings = Get-ConnectionSettings $target -Probe
        return Invoke-PinnedTransport $settings '' -Probe -ExpectedFingerprint $ExpectedFingerprint
    }
    if ($target.missing.Count) { return @{status='missing-settings'; missing=$target.missing} }
    switch -CaseSensitive ($Command) {
        'Read' {
            if (!$ReadApproved) { throw 'read-approval-required' }
            if ($Action -cnotin 'Uptime','Disk','Memory','Processes','Containers','ContainerStats','ContainerState','ContainerMounts','ContainerLogs','ContainerFileLogs',
                'ServiceState','ServiceLogs','DiskUsage','DockerDisk','DockerImages','BackupFiles','ContainerMemory','WpfReleaseStatus',
                'VolumeCreatedAt','VolumeEvents','SqlMemoryLimits','JournalStatus','DockerNetwork','ContainerNetworks') {
                throw 'unsupported-read'
            }
            $diagnostic = @{
                Action=$Action; Name=$Name; Lines=$Lines; LogDate=$LogDate
                LogMatch=$LogMatch; LogAfter=$LogAfter; UntilUtc=$UntilUtc
            }
            $line = Get-RemoteLine @diagnostic
            $settings = Get-ConnectionSettings $target
            $read = Invoke-PinnedTransport $settings $line
            $permissionFailure = Get-ReadPermissionFailure $Action
            if ($permissionFailure -and $read.status -ceq 'failed' -and $read['code'] -ceq $permissionFailure) {
                $read = Invoke-PinnedTransport $settings -SudoRead $diagnostic
                if ($read.status -ceq 'failed' -and $read['code'] -ceq 'sudo-password-required') {
                    $read = Invoke-PinnedTransport $settings -SudoRead $diagnostic -WithPassword
                }
                $read.usedSudo = $true
            }
            if ($UntilUtc -and $read.status -ceq 'ok') {
                $records = $read.output.TrimEnd([char[]]"`r`n") -split '\r?\n', ($Lines + 1)
                if ($records.Count -gt $Lines) {
                    $read.output = $records[0..($Lines - 1)] -join "`n"
                    $read.truncated = $true
                }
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
    return Invoke-ChangeStep (Join-Path $base 'data') $env:CODEX_THREAD_ID $root $target $settings $Action $Name $OperationId $Confirmed $BackupFiles $JournalMiB -SudoCleanup:$SudoCleanup
}
