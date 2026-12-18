function Get-RemoteLine([string]$Action, [string]$Name, [int]$Lines, [string]$BackupFiles, [int]$JournalMiB) {
    $docker = 'docker --host unix:///var/run/docker.sock'
    if ($BackupFiles -and $Action -cne 'DeleteBackups') { throw 'unexpected-backup-files' }
    if ($Action -cin 'SetJournalLimit','VacuumJournal') {
        if ($JournalMiB -le 0) { throw 'invalid-journal-size' }
    } elseif ($JournalMiB) { throw 'unexpected-journal-size' }
    if ($Action -cin 'ContainerLogs','ContainerState','RestartContainer','ServiceState','ServiceLogs','RestartService',
        'DiskUsage','BackupFiles','DeleteBackups','ContainerMemory','SqlMemoryLimits','SqlMemory') {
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
        'SqlMemoryLimits' { return Get-SqlLimitsLine $docker $Name }
        'SqlMemory'       { return Get-SqlMemoryLine $docker $Name }
        'Processes'      { return 'ps -eo pid,comm,pcpu,pmem --sort=-pcpu' }
        'Containers'     { return "$docker ps -a --format '{{.Names}} {{.Status}}'" }
        'ContainerStats' { return "$docker stats --no-stream --format '{{.Name}} {{.CPUPerc}} {{.MemUsage}}'" }
        'ContainerState' { return "$docker inspect --type container --format '{{.State.Status}} {{.State.StartedAt}} {{.RestartCount}}' $Name" }
        'ContainerLogs'  { return "$docker logs --timestamps --tail $Lines $Name 2>&1" }
        'ServiceState'   { return "systemctl --no-pager show --property=ActiveState,SubState,ActiveEnterTimestamp $Name.service" }
        'ServiceLogs'    { return "journalctl --no-pager -o short-iso -n $Lines -u $Name.service" }
        'RestartContainer' { return "$docker restart $Name" }
        'RestartService' { return "systemctl --no-ask-password restart $Name.service" }
        'SetJournalLimit' { return Get-JournalLimitLine $JournalMiB }
        'VacuumJournal'  { return "journalctl --rotate --vacuum-size=$($JournalMiB)M" }
        'PruneImages'    { return "$docker image prune --all --force" }
        'DeleteBackups'  { return Get-BackupLine $docker $Name -Delete -BackupFiles $BackupFiles }
        default { throw 'unsupported-operation' }
    }
}

function Get-OperationHash([string[]]$Parts) {
    $inputBytes = [Text.Encoding]::UTF8.GetBytes(($Parts | ConvertTo-Json -AsArray -Compress))
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($inputBytes))
}

function Invoke-ChangeStep($Directory, $Thread, $Root, $Target, $Settings, $Action, $Name, $OperationId, $Confirmed, $BackupFiles, [int]$JournalMiB) {
    if (!$Thread) { throw 'chat-id-required' }
    if ($Action -cnotin 'RestartService','RestartContainer','PruneImages','DeleteBackups','SetJournalLimit','VacuumJournal') { throw 'unsupported-change' }
    $line = Get-RemoteLine $Action $Name 1 $BackupFiles $JournalMiB
    $hash = Get-OperationHash @($Thread,$Root,$Target.project,$Target.server,$Settings.HOST,$Settings.PORT,$Settings.USER,$Settings.HOSTKEY,$line)
    if (!$OperationId) {
        if ($Confirmed) { throw 'prepare-first' }
        [void][IO.Directory]::CreateDirectory($Directory)
        $id = [guid]::NewGuid().ToString('N')
        $path = Join-Path $Directory "$id.pending"
        [IO.File]::WriteAllText($path, $hash)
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
        $result = Invoke-PinnedTransport $Settings $line -Change
        [IO.File]::WriteAllText($used, $result.status)
        return $result
    } catch { return @{status='unknown'} }
}
