function Get-ReadPermissionFailure([string]$Action) {
    if ($Action -cin 'Containers','ContainerStats','ContainerState','ContainerLogs','ContainerMounts',
        'ContainerFileLogs','DockerDisk','DockerImages','BackupFiles','ContainerMemory','SqlMemoryLimits',
        'WpfReleaseStatus','VolumeCreatedAt','VolumeEvents','DockerNetwork','ContainerNetworks') {
        return 'docker-socket-permission-denied'
    }
    if ($Action -cin 'Disk','DiskUsage','Memory','Processes','ServiceState','ServiceLogs','JournalStatus') {
        return 'permission-denied'
    }
    return ''
}

function Get-SudoReadLine([hashtable]$Read, [switch]$WithPassword) {
    if (!$Read -or !(Get-ReadPermissionFailure $Read.Action)) { throw 'unsupported-sudo-command' }
    # Regenerate from the same validated arguments. Never accept a command string for elevation.
    $line = Get-RemoteLine @Read
    if ($Read.Action -ceq 'JournalStatus') {
        # This fixed, parameterless diagnostic spans multiple shell statements.
        $escaped = $line.Replace("'", "'\''")
        $line = "/bin/sh -ec '$escaped'"
    }
    if ($WithPassword) { return "/usr/bin/sudo -k -S -p '' -- $line" }
    return "sudo -n -- $line"
}

function Get-RemoteLine([string]$Action, [string]$Name, [int]$Lines, [string]$BackupFiles, [int]$JournalMiB,
                        [string]$LogDate, [string]$LogMatch, [int]$LogAfter, [string]$UntilUtc) {
    $docker = 'docker --host unix:///var/run/docker.sock'
    if ($BackupFiles -and $Action -cne 'DeleteBackups') { throw 'unexpected-backup-files' }
    if ($Action -cin 'SetJournalLimit','VacuumJournal') {
        if ($JournalMiB -le 0) { throw 'invalid-journal-size' }
    } elseif ($JournalMiB) { throw 'unexpected-journal-size' }
    if ($Action -cin 'ContainerLogs','ContainerFileLogs','ContainerState','ContainerMounts','RestartContainer','ServiceState','ServiceLogs','RestartService',
        'DiskUsage','BackupFiles','DeleteBackups','ContainerMemory','WpfReleaseStatus','VolumeCreatedAt','VolumeEvents','SqlMemoryLimits','SqlMemory',
        'DockerNetwork','ContainerNetworks') {
        if ($Name -cnotmatch '\A[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}\z') { throw 'invalid-target-name' }
    } elseif ($Name) { throw 'unexpected-target-name' }
    if ($Lines -lt 1 -or $Lines -gt 500) { throw 'invalid-line-count' }
    switch -CaseSensitive ($Action) {
        'Uptime'         { return 'uptime' }
        'Memory'         { return 'free -m' }
        'Disk'           { return 'df -h --local --output=size,used,avail,pcent,target' }
        'DiskUsage'      { return Get-DiskUsageLine $Name }
        'JournalStatus'  { return Get-JournalStatusLine }
        'DockerDisk'     { return "$docker system df" }
        'DockerImages'   { return "$docker image ls --no-trunc --format '{{.ID}} {{.Repository}}:{{.Tag}} {{.Size}} {{.CreatedAt}}'" }
        'BackupFiles'    { return Get-BackupLine $docker $Name }
        'ContainerMemory' { return "$docker inspect --type container --format 'memoryBytes={{.HostConfig.Memory}} memorySwapBytes={{.HostConfig.MemorySwap}}' $Name" }
        'WpfReleaseStatus' { return Get-WpfReleaseStatusLine $docker $Name }
        'VolumeCreatedAt' { return "$docker volume inspect --format '{{.CreatedAt}}' $Name" }
        'VolumeEvents' {
            $format = '{{.Time}} {{.Action}} {{with .Actor.Attributes.container}}{{printf "%.12s" .}}{{end}} {{with .Actor.Attributes.destination}}{{json .}}{{end}}'
            return "$docker events --since 336h --until `"`$(date -u +%s)`" --filter type=volume --filter volume=$Name --format '$format'"
        }
        'SqlMemoryLimits' { return Get-SqlLimitsLine $docker $Name }
        'SqlMemory'       { return Get-SqlMemoryLine $docker $Name }
        'Processes'      { return 'ps -eo pid,comm,pcpu,pmem --sort=-pcpu' }
        'Containers'     { return "$docker ps -a --format '{{.Names}} {{.Status}}'" }
        'ContainerStats' { return "$docker stats --no-stream --format '{{.Name}} {{.CPUPerc}} {{.MemUsage}}'" }
        'ContainerState' { return "$docker inspect --type container --format '{{.State.Status}} {{.State.StartedAt}} {{.RestartCount}}' $Name" }
        'DockerNetwork' {
            $format = 'network={{json .Name}} driver={{json .Driver}}{{range .IPAM.Config}}{{if .Gateway}} gateway={{json .Gateway}}{{end}}{{end}}'
            return "$docker network inspect --format '$format' $Name"
        }
        'ContainerNetworks' {
            $format = 'image={{json .Config.Image}}{{range $name, $network := .NetworkSettings.Networks}} network={{json $name}}{{end}}'
            return "$docker inspect --type container --format '$format' $Name"
        }
        'ContainerMounts' {
            $format = '{{range .Mounts}}type={{.Type}} {{if .Name}}volume={{json .Name}} {{end}}destination={{json .Destination}} rw={{println .RW}}{{else}}no-mounts{{end}}'
            return "$docker inspect --type container --format '$format' $Name"
        }
        'ContainerLogs' {
            if ($UntilUtc) {
                $instant = [datetime]::MinValue
                if ($UntilUtc -cnotmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z' -or
                    ![datetime]::TryParseExact($UntilUtc, "yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture,
                        [Globalization.DateTimeStyles]::None, [ref]$instant)) { throw 'invalid-log-cutoff' }
                if ($instant.Year -lt 1971 -or $instant.Year -gt 9998) { throw 'invalid-log-cutoff' }
                # Docker applies --tail before --until. Read a bounded historical minute instead.
                $since = $instant.AddMinutes(-1).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture)
                return "$docker logs --timestamps --since $since --until $UntilUtc $Name 2>&1"
            }
            return "$docker logs --timestamps --tail $Lines $Name 2>&1"
        }
        'ContainerFileLogs' { return Get-ContainerFileLogLine $docker $Name $Lines $LogDate $LogMatch $LogAfter }
        'ServiceState'   { return "systemctl --no-pager show --property=ActiveState,SubState,ActiveEnterTimestamp $Name.service" }
        'ServiceLogs'    { return "journalctl --no-pager -o short-iso -n $Lines -u $Name.service" }
        'RestartContainer' { return "$docker restart $Name" }
        'RestartService' { return "systemctl --no-ask-password restart $Name.service" }
        'SetJournalLimit' { return Get-JournalLimitLine $JournalMiB }
        'VacuumJournal'  { return "journalctl --rotate --vacuum-size=$($JournalMiB)M" }
        'PruneImages'    { return "$docker image prune --all --force" }
        'PruneBuildCache' { return "$docker builder prune --all --force" }
        'DeleteBackups'  { return Get-BackupLine $docker $Name -Delete -BackupFiles $BackupFiles }
        default { throw 'unsupported-operation' }
    }
}

function Get-OperationHash([string[]]$Parts) {
    $inputBytes = [Text.Encoding]::UTF8.GetBytes(($Parts | ConvertTo-Json -AsArray -Compress))
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($inputBytes))
}

function Get-SudoCleanupLine([string]$Action, [string]$Name, [string]$BackupFiles) {
    if ($Action -cnotin 'PruneImages','PruneBuildCache','DeleteBackups') { throw 'unsupported-sudo-cleanup' }
    $line = Get-RemoteLine $Action $Name 1 $BackupFiles
    return "/usr/bin/sudo -k -S -p '' -- $line"
}

function Invoke-ChangeStep($Directory, $Thread, $Root, $Target, $Settings, $Action, $Name, $OperationId, $Confirmed, $BackupFiles, [int]$JournalMiB,
                           [switch]$SudoCleanup) {
    if (!$Thread) { throw 'chat-id-required' }
    if ($Action -cnotin 'RestartService','RestartContainer','PruneImages','PruneBuildCache','DeleteBackups','SetJournalLimit','VacuumJournal') { throw 'unsupported-change' }
    $transport = @{}
    if ($SudoCleanup) {
        if ($JournalMiB) { throw 'unexpected-journal-size' }
        $cleanup = @{Action=$Action; Name=$Name; BackupFiles=$BackupFiles}
        $line = Get-SudoCleanupLine @cleanup
        $transport.Cleanup = $cleanup
    } else {
        $line = Get-RemoteLine $Action $Name 1 $BackupFiles $JournalMiB
    }
    $hash = Get-OperationHash @($Thread,$Root,$Target.project,$Target.server,$Settings.HOST,$Settings.PORT,$Settings.USER,$Settings.HOSTKEY,$line)
    if (!$OperationId) {
        if ($Confirmed) { throw 'prepare-first' }
        [void][IO.Directory]::CreateDirectory($Directory)
        $id = [guid]::NewGuid().ToString('N')
        $path = Join-Path $Directory "$id.pending"
        [IO.File]::WriteAllText($path, $hash)
        if (!$Target.project) {
            return @{status='pending'; profile=$Target.server; command=$line; operationId=$id}
        }
        return @{status='pending'; project=$Target.project; server=$Target.server; command=$line; operationId=$id}
    }
    if (!$Confirmed) { throw 'confirmation-required' }
    if ($OperationId -cnotmatch '\A[a-f0-9]{32}\z') { throw 'invalid-operation-id' }
    $path = Join-Path $Directory "$OperationId.pending"
    if (![IO.File]::Exists($path)) { throw 'no-pending-operation' }
    if ([IO.File]::ReadAllText($path) -cne $hash) { throw 'operation-changed' }
    if ([IO.File]::GetLastWriteTimeUtc($path) -lt [datetime]::UtcNow.AddMinutes(-15)) { throw 'operation-expired' }
    # Atomic consumption before the first network call prevents duplicate sends.
    $used = Join-Path $Directory "$OperationId.used"
    [IO.File]::Move($path,$used)
    try {
        $result = Invoke-PinnedTransport $Settings $line -Change @transport
        [IO.File]::WriteAllText($used, $result.status)
        return $result
    } catch { return @{status='unknown'} }
}
