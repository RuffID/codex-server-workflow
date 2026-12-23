#requires -Version 7.5
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
foreach ($file in 'Projects','Connection','Storage','SqlRead/SqlRead','Operations','Workflow') { . "$PSScriptRoot/../client/$file.ps1" }

$count = 0
function Assert-True([bool]$Value, [string]$Label) {
    if (!$Value) { throw "Failed $Label" }
    $script:count++
}
function Assert-Blocked([scriptblock]$Block, [string]$Expected) {
    try { & $Block | Out-Null } catch {
        if ($_.Exception.Message -cne $Expected) { throw }
        $script:count++
        return
    }
    throw "Not blocked $Expected"
}

$fixture = [IO.Directory]::CreateTempSubdirectory('server-workflow-')
try {
    $root = $fixture.FullName
    $cfg = Join-Path $root 'config.json'
    [IO.File]::WriteAllText($cfg, '{"schemaVersion":1,"repositories":[]}')
    $jira = @{jiraProjects=@(@{key='HELD'}); repositories=@(
        @{path='D:/Work/Repo'; jiraProjectKeys=@('ABC')},
        @{path='D:/Work/Repo/Child'; jiraProjectKeys=@('SUB','OTHER')}
    )}
    $empty = Read-RegistryFile $cfg
    Assert-True ((Resolve-Registration $jira $empty 'd:\work\repo\src').keys[0] -eq 'ABC') 'normalized path'
    Assert-True ((Resolve-Registration $jira $empty 'D:\Work\Repo2').source -eq 'none') 'boundary'
    Assert-True ((Resolve-Registration $jira $empty 'D:\Work\Repo\Child').keys.Count -eq 2) 'nested'
    Assert-Blocked { Add-Registration $jira $cfg $root 'ABC' } 'jira-key-reserved'
    Assert-Blocked { Add-Registration $jira $cfg $root 'HELD' } 'jira-key-reserved'
    Assert-Blocked { Add-Registration $jira $cfg $root 'BAD_NAME' } 'invalid-project-key'
    [void](Add-Registration $jira $cfg $root 'LOCAL')
    $local = Read-RegistryFile $cfg
    Assert-True ((Resolve-Registration $jira $local $root).keys[0] -eq 'LOCAL') 'register'
    $conflict = @{repositories=@(@{path=$root;key='ABC'})}
    Assert-Blocked { Resolve-Registration $jira $conflict 'D:\Work\Repo' } 'custom-jira-key-conflict'
    Assert-Blocked { Resolve-Registration $jira $conflict $root } 'jira-key-reserved'
    Assert-Blocked { Add-Registration $jira $cfg $root 'SECOND' } 'already-registered'
    Assert-True (@(Get-ServerProfiles $local).Count -eq 0) 'legacy registry has no profiles'
    Assert-Blocked { Add-ServerProfile $cfg 'pi-5' } 'invalid-server-profile'
    Assert-True ((Add-ServerProfile $cfg 'LAB5').registeredProfile -ceq 'LAB5') 'register independent host'
    $snapshot = [IO.File]::ReadAllText($cfg)
    Assert-Blocked { Add-ServerProfile $cfg 'LAB5' } 'profile-already-registered'
    Assert-True ([IO.File]::ReadAllText($cfg) -ceq $snapshot) 'duplicate leaves registry intact'
    Assert-Blocked { Get-ServerProfiles ([pscustomobject]@{serverProfiles='LAB5'}) } 'invalid-profile-registry'
    Assert-Blocked { Get-ServerProfiles ([pscustomobject]@{serverProfiles=@('LAB5','LAB5')}) } 'duplicate-server-profile'
    [void](Add-ServerProfile $cfg 'ABC')
    $local = Read-RegistryFile $cfg
    Assert-True ($local.repositories.Count -eq 1 -and $local.repositories[0].key -ceq 'LOCAL' -and
        ($local.serverProfiles -join ',') -ceq 'LAB5,ABC') 'profile preserves projects and other profiles'
    $names = @('ABC_SSH_HOST','ABC_SSH_PORT','ABC_SSH_PASSWORD','ABC_SSH_USER','ABC_SSH_HOSTKEY','ABC_PROD_SSH_PORT','ABCD_TEST_SSH_USER')
    Assert-True (((Get-ServerOptions 'ABC' $names) -join ',') -eq 'DEFAULT,PROD') 'alias discovery'
    Assert-True ((Get-Target 'ABC' 'PROD' $names).missing.Count -eq 3) 'partial'
    Assert-True ((Get-Target 'ABC' 'DEFAULT' ($names -notmatch 'HOSTKEY')).missing.Count -eq 0) 'no manual pin needed'
    Assert-True ((Get-Target 'ABC' 'DEFAULT' $names).missing.Count -eq 0) 'legacy'
    Assert-Blocked { Get-Target 'ABC' 'PROD_X' $names } 'invalid-server'
    Assert-Blocked { Get-RemoteLine 'ContainerLogs' "abc; touch x" 1 } 'invalid-target-name'
    Assert-Blocked { Get-RemoteLine 'ServiceLogs' "name`n" 1 } 'invalid-target-name'
    Assert-Blocked { Get-RemoteLine 'RestartContainer' '--all' 1 } 'invalid-target-name'
    Assert-Blocked { Get-RemoteLine 'ContainerLogs' 'web' 501 } 'invalid-line-count'
    foreach ($badName in '', '--all', 'web;id', "web`n") {
        Assert-Blocked { Get-RemoteLine ContainerMounts $badName 100 } 'invalid-target-name'
        Assert-Blocked { Get-RemoteLine DockerNetwork $badName 100 } 'invalid-target-name'
        Assert-Blocked { Get-RemoteLine ContainerNetworks $badName 100 } 'invalid-target-name'
        Assert-Blocked { Get-RemoteLine WpfReleaseStatus $badName 100 } 'invalid-target-name'
        Assert-Blocked { Get-RemoteLine VolumeCreatedAt $badName 100 } 'invalid-target-name'
        Assert-Blocked { Get-RemoteLine VolumeEvents $badName 100 } 'invalid-target-name'
    }
    $created = Get-RemoteLine VolumeCreatedAt app-data 100
    Assert-True ($created -ceq "docker --host unix:///var/run/docker.sock volume inspect --format '{{.CreatedAt}}' app-data") 'only volume creation time'
    $events = Get-RemoteLine VolumeEvents app-data 100
    Assert-True ($events.Contains('events --since 336h --until "$(date -u +%s)" --filter type=volume --filter volume=app-data --format ') -and
        $events.Contains('{{.Time}} {{.Action}}') -and $events.Contains('.Actor.Attributes.destination') -and
        $events.Contains('.Actor.Attributes.container') -and $events -notmatch 'sudo|\.Labels|\.Options|\.Mountpoint') 'bounded volume events without configuration'
    $networkLine = Get-RemoteLine DockerNetwork app-net 100
    Assert-True ($networkLine -ceq "docker --host unix:///var/run/docker.sock network inspect --format 'network={{json .Name}} driver={{json .Driver}}{{range .IPAM.Config}}{{if .Gateway}} gateway={{json .Gateway}}{{end}}{{end}}' app-net") 'only network name driver and gateways'
    $containerLine = Get-RemoteLine ContainerNetworks db-1 100
    Assert-True ($containerLine -ceq 'docker --host unix:///var/run/docker.sock inspect --type container --format ''image={{json .Config.Image}}{{range $name, $network := .NetworkSettings.Networks}} network={{json $name}}{{end}}'' db-1') 'only container image and network names'
    $mounts = Get-RemoteLine ContainerMounts web 100
    Assert-True ($mounts.StartsWith("docker --host unix:///var/run/docker.sock inspect --type container --format '{{range .Mounts}}") -and
        $mounts.EndsWith("{{else}}no-mounts{{end}}' web")) 'mounts of one container only'
    Assert-True ($mounts.Contains('{{.Type}}') -and $mounts.Contains('{{json .Name}}') -and
        $mounts.Contains('{{json .Destination}}') -and $mounts.Contains('{{println .RW}}') -and
        $mounts -notmatch '\.(Config|Source|HostConfig|Env)\b') 'mount metadata without host paths or environment'
    $release = Get-RemoteLine WpfReleaseStatus web 100
    Assert-True ($release.Contains("exec web sh -ec '") -and $release.Contains('root=/app/WpfReleases') -and
        $release.Contains('test "$(pwd -P)" = "$root"') -and $release.Contains('test -L "$1"') -and
        $release.Contains('test -L "$v"') -and $release.Contains('is_version "$v"') -and
        $release.Contains('head -c 64 current')) 'fixed release root and bounded version pointer'
    Assert-True ($release.Contains('$v/releases.stable.json') -and $release.Contains('$v-stable-full.nupkg') -and
        $release.Contains('$v-full.nupkg') -and $release.Contains('$v/AutoOrder-Setup.exe') -and
        $release -notmatch 'sudo|/app/Config|\b(rm|mv|touch|chmod|chown|eval)\b') 'release file status only'
    $files = Get-RemoteLine ContainerFileLogs web 40 -LogDate 20261218 -LogMatch 'scheduled run' -LogAfter 5
    Assert-True ($files.Contains('exec web sh -ec') -and $files.Contains('cd -P /app/Logs') -and
        $files.Contains('test -L "$f"') -and $files.Contains('log_$day"_[0-9][0-9][0-9].txt') -and
        $files.Contains("sh 20261218 40 'scheduled run' 5") -and $files.Contains('index(tolower($0), needle)')) 'fixed log paths and literal filtering'
    Assert-Blocked { Get-RemoteLine ContainerFileLogs 'web;id' 10 -LogDate 20261218 } 'invalid-target-name'
    Assert-Blocked { Get-RemoteLine ContainerFileLogs web 0 -LogDate 20261218 } 'invalid-line-count'
    foreach ($badDate in '','20260229','../file','20261218;id') {
        Assert-Blocked { Get-RemoteLine ContainerFileLogs web 10 -LogDate $badDate } 'invalid-log-date'
    }
    Assert-Blocked { Get-RemoteLine ContainerFileLogs web 10 -LogDate 20261218 -LogMatch "a'b" } 'invalid-log-match'
    Assert-Blocked { Get-RemoteLine ContainerFileLogs web 10 -LogDate 20261218 -LogAfter 1 } 'invalid-log-context'
    Assert-Blocked { Get-RemoteLine ContainerFileLogs web 10 -LogDate 20261218 -LogMatch abc -LogAfter 101 } 'invalid-log-context'
    Assert-True ((Get-DockerFailure 'log-file-not-found') -ceq 'log-file-not-found') 'file absent is distinct from empty matches'
    $window = Get-RemoteLine ContainerLogs web 10 -UntilUtc '2026-01-01T00:00:15Z'
    Assert-True ($window.EndsWith('--since 2025-12-31T23:59:15Z --until 2026-01-01T00:00:15Z web 2>&1')) 'historical minute crosses date boundary'
    foreach ($badTime in '2026-12-18T25:00:00Z','2026-12-18T01:06:00Z;id') {
        Assert-Blocked { Get-RemoteLine ContainerLogs web 10 -UntilUtc $badTime } 'invalid-log-cutoff'
    }
    Assert-Blocked { Get-RemoteLine 'Shell' 'x' 1 } 'unexpected-target-name'
    $backup = 'backup_Example_2026.12.17_100630.bak'
    $another = 'backup_Example_2026.12.17_100631.bak'
    $both = "$backup,$another"
    Assert-True ((Get-RemoteLine DiskUsage Var 1) -ceq 'du -x -h --max-depth=1 -- /var') 'one filesystem'
    Assert-Blocked { Get-RemoteLine DiskUsage etc 1 } 'unsupported-disk-location'
    Assert-Blocked { Get-RemoteLine DiskUsage '../' 1 } 'invalid-target-name'
    $journalStatus = Get-RemoteLine JournalStatus '' 1
    Assert-True ($journalStatus.Contains('/var/log/journal/*/*.journal*') -and $journalStatus.Contains('! test -r "$f"') -and
        $journalStatus.IndexOf('journal: permission denied') -lt $journalStatus.IndexOf('journalctl --disk-usage')) 'check file access before reporting journal size'
    Assert-True ($journalStatus.Contains('journalctl --disk-usage') -and $journalStatus.Contains('cat-config systemd/journald.conf') -and
        $journalStatus -notmatch 'vacuum|rotate|restart|mkdir|sudo') 'journal read has no changes'
    Assert-Blocked { Get-RemoteLine JournalStatus 'other' 1 } 'unexpected-target-name'
    Assert-Blocked { Get-RemoteLine JournalStatus '' 1 -JournalMiB 512 } 'unexpected-journal-size'
    foreach ($action in 'SetJournalLimit','VacuumJournal') {
        Assert-Blocked { Get-RemoteLine $action '' 1 } 'invalid-journal-size'
        Assert-Blocked { Get-RemoteLine $action '' 1 -JournalMiB -1 } 'invalid-journal-size'
        Assert-Blocked { Get-RemoteLine $action 'other' 1 -JournalMiB 512 } 'unexpected-target-name'
        Assert-Blocked { Get-RemoteLine $action '' 1 -JournalMiB 512 -BackupFiles 'other' } 'unexpected-backup-files'
    }
    $limitLine = Get-RemoteLine SetJournalLimit '' 1 -JournalMiB 512
    Assert-True ($limitLine.Contains('set -eC;') -and $limitLine.Contains('test ! -L "$d"') -and
        $limitLine.Contains('test ! -e "$f"; test ! -L "$f"') -and $limitLine.Contains('90-server-workflow.conf') -and
        $limitLine.Contains('[Journal]\nSystemMaxUse=512M\n') -and $limitLine -notmatch 'restart|vacuum|sudo') 'exclusive journal drop-in only'
    Assert-True ((Get-RemoteLine VacuumJournal '' 1 -JournalMiB 512) -ceq 'journalctl --rotate --vacuum-size=512M') 'journal rotation and archive cleanup only'
    Assert-True ((Get-RemoteLine DockerDisk '' 1).EndsWith(' system df')) 'docker reclaimable space'
    Assert-True ((Get-RemoteLine DockerImages '' 1).Contains(' image ls --no-trunc')) 'image inventory'
    Assert-True ((Get-RemoteLine ContainerMemory db 1).Contains('.HostConfig.MemorySwap')) 'container limits only'
    $limits = Get-RemoteLine SqlMemoryLimits db 1
    Assert-True ($limits.Contains('ENVIRON["MSSQL_MEMORY_LIMIT_MB"]') -and $limits.Contains('memorylimitmb') -and
        $limits -notmatch 'sqlcmd|printenv|password|cat |\.Config\.Env') 'numeric Linux settings only'
    $query = Get-RemoteLine SqlMemory db 1
    Assert-True ($query.Contains('FROM sys.configurations') -and $query.Contains('value_in_use') -and
        $query -notmatch ' -P |testpass|sp_configure|RECONFIGURE') 'fixed memory query without credentials'
    $rows = "max server memory (MB)|2048|2048`r`nmin server memory (MB)|0|16`r`n"
    $memoryResult = ConvertFrom-SqlMemoryOutput $rows
    Assert-True ($memoryResult.memory.max.inUseMB -eq 2048 -and $memoryResult.memory.min.configuredMB -eq 0 -and
        $memoryResult.memory.min.inUseMB -eq 16) 'configured versus effective memory'
    foreach ($bad in '',"max server memory (MB)|0|1","$rows$rows",($rows + 'private data')) {
        $answer = ConvertFrom-SqlMemoryOutput $bad
        Assert-True ($answer.status -eq 'failed' -and !$answer.ContainsKey('memory')) 'no arbitrary SQL output'
    }
    $inventory = Get-RemoteLine BackupFiles db 1
    Assert-True ($inventory.Contains('-maxdepth 1') -and $inventory.Contains('-type f') -and
        $inventory.Contains('%s %f %T+ %i') -and $inventory.Contains('TZ=UTC') -and $inventory -notmatch 'rm |delete') 'bounded backup inventory'
    $newBackup = 'backup_Example_16.12.2026_050253692.bak'
    Assert-True ((Get-RemoteLine DeleteBackups db 1 $newBackup).EndsWith("sh $newBackup")) 'millisecond backup format'
    Assert-Blocked { Get-RemoteLine DeleteBackups db 1 'backup_Example_16.12.2026_05025369.bak' } 'invalid-backup-list'
    foreach ($action in 'BackupFiles','DeleteBackups','SqlMemoryLimits','SqlMemory','ContainerMemory') {
        Assert-Blocked { Get-RemoteLine $action 'db;whoami' 1 } 'invalid-target-name'
    }
    foreach ($bad in '',"../$backup","$backup/","$backup;id","$backup`n",$backup.Replace('.bak','.mdf'),
        'backup_*.bak',"$backup,$backup","$backup,",'--help','/var/opt/mssql/backups') {
        Assert-Blocked { Get-RemoteLine DeleteBackups db 1 $bad } 'invalid-backup-list'
    }
    Assert-Blocked { Get-RemoteLine DeleteBackups db 1 (('a,' * 100) + 'b') } 'too-many-backups'
    Assert-Blocked { Get-RemoteLine DeleteBackups db 1 } 'invalid-backup-list'
    Assert-Blocked { Get-RemoteLine PruneImages '' 1 $backup } 'unexpected-backup-files'
    Assert-Blocked { Get-RemoteLine PruneImages db 1 } 'unexpected-target-name'
    $selection = 'keep=33:99,22:88,11:77'
    $deleteById = Get-RemoteLine DeleteBackups db 1 $selection
    Assert-True ($deleteById.EndsWith('sh 33:99 22:88 11:77') -and $deleteById.Contains('-links 1') -and
        $deleteById.Contains('test "$keep" -nt "$file"') -and $deleteById.Contains('test -s "$keep"') -and
        $deleteById.Contains('test ! -L "$keep"; rm -- "$@"') -and $deleteById.Contains('-inum') -and
        $deleteById.Contains('-size') -and $deleteById.Contains('-regex')) 'pin retained and older copies before deletion'
    foreach ($bad in 'keep=1:1','keep=1:1,1:2','keep=1:1,2:2,2:2','keep=0:1,2:2','keep=1:0,2:1',
        'keep=123:123,2:2;id','keep=1:1,2:*','keep=3:2,01:5',("keep=3:2,1:5`n"),"keep=1:1,$backup") {
        Assert-Blocked { Get-RemoteLine DeleteBackups db 1 $bad } 'invalid-backup-list'
    }
    Assert-True ((Get-RemoteLine 'ServiceLogs' 'nginx' 42) -match '-n 42 -u nginx.service') 'service log range'

    Import-SshTransport
    Assert-True ((Get-DockerFailure 'permission denied while trying to connect to the Docker daemon socket') -eq 'docker-socket-permission-denied') 'daemon socket denied'
    Assert-True ((Get-DockerFailure 'dial unix /var/run/docker.sock: connect: permission denied') -eq 'docker-socket-permission-denied') 'unix socket denied'
    Assert-True ((Get-DockerFailure 'No such container: sample') -eq 'container-not-found') 'absent container'
    Assert-True ((Get-DockerFailure 'client version 1.0 is too old') -eq 'docker-api-version') 'incompatible API'
    Assert-True ((Get-DockerFailure 'unclassified sensitive detail') -eq 'docker-error') 'unknown error sanitized'
    $fake = New-TransportClient @{HOST='example.invalid'; PORT='2222'; USER='testuser'} -Probe
    try {
        $pin = [ServerWorkflow.Pin]::new('')
        $pin.Attach($fake)
        Assert-True (!$fake.IsConnected) 'offline SSH adapter'
        Assert-True (!$pin.Verify('example') -and $pin.Seen -ceq 'SHA256:example') 'probe denies authentication'
        $verified = [ServerWorkflow.Pin]::new('SHA256:example')
        Assert-True ($verified.Verify('example')) 'matching host'
        Assert-True (!$verified.Verify('Example')) 'case sensitive mismatch'
        Assert-True (!$verified.Verify('example')) 'rejected session stays rejected'
    } finally { $fake.Dispose() }

    $firstKey = 'SHA256:' + ('A' * 43)
    $nextKey = 'SHA256:' + ('B' * 43)
    $pinPath = Join-Path $root 'hostkeys/ABC_SSH_HOSTKEY'
    $sample = @{HOST='example.invalid'; PORT='2222'; USER='testuser'; PASSWORD='testpass'; HOSTKEY=$firstKey; PinPath=$pinPath}
    Assert-True ((Protect-Output 'TestUser example.invalid:2222 testpass' $sample) -ceq '[hidden] [hidden]:[hidden] [hidden]') 'access masking'
    $calls = 0
    $probes = 0
    $presented = $firstKey
    function Get-JiraRegistry { return $script:jira }
    function Read-RegistryFile($File) { return $script:local }
    function Get-SettingNames { return $script:names }
    function Get-ConnectionSettings($Target,[switch]$Probe) { return $script:sample }
    function Invoke-ServerTransport($Settings,$Line,[switch]$Probe,[switch]$Change,[switch]$ManualSql,$SqlRead,$Cleanup) {
        if ($Probe) {
            $script:probes++
            if (!$script:presented) { return @{status='ssh-failed'} }
            return @{status='unverified'; fingerprint=$script:presented}
        }
        if ($Settings.HOSTKEY -cne $script:presented) { return @{status='host-key-mismatch'} }
        $script:calls++
        if ($SqlRead) {
            $script:sqlSteps.Add($SqlRead.mode)
            if ($SqlRead.mode -ceq 'containers') {
                Assert-True ($Line.Contains('ps --no-trunc --filter status=running') -and !$SqlRead.ContainsKey('password')) 'running only without credentials'
                return ConvertFrom-SqlInventory containers $script:containerRows
            }
            if ($SqlRead.mode -ceq 'databases') {
                Assert-True ($SqlRead.database -ceq 'master' -and $SqlRead.batch.Contains('HAS_DBACCESS(name) = 1') -and
                    $SqlRead.batch.Contains('database_id > 4 AND state = 0') -and !$SqlRead.batch.Contains('sp_executesql')) 'fixed catalog lookup'
                $script:catalogLine = $Line
                if ($script:catalogFailure) { return @{status='failed';code='sql-read-failed'} }
                return ConvertFrom-SqlInventory databases $script:catalogRows
            }
            $script:sqlInput = $SqlRead
        }
        if ($Cleanup) {
            Assert-True ($Change -and $Line -ceq (Get-SudoCleanupLine @Cleanup) -and $Line -cnotmatch 'testpass') 'exact approved cleanup'
            return @{status='completed'}
        }
        if ($Change) { throw 'simulated-timeout' }
        return @{status='ok'; line=$Line}
    }
    $params = @{RepositoryPath='D:/Work/Repo';Project='ABC';Server='DEFAULT'}
    Assert-True ((Invoke-Workflow Resolve -RepositoryPath 'D:/Work/Repo').status -eq 'select-server') 'no automatic selection'
    Assert-True ((Invoke-Workflow Resolve -RepositoryPath 'D:/Work/Repo/Child').status -eq 'select-project') 'multiple projects'
    Assert-Blocked { Invoke-Workflow Read @params -Action Containers } 'read-approval-required'
    Assert-Blocked { Invoke-Workflow Read @params -Action ContainerFileLogs -Name web -LogDate 20261218 } 'read-approval-required'
    Assert-Blocked { Invoke-Workflow Read @params -Action ContainerLogs -Name web -LogDate 20261218 -ReadApproved } 'unexpected-log-parameters'
    Assert-Blocked { Invoke-Workflow Prepare @params -Action RestartContainer -Name web -UntilUtc '2026-12-18T00:00:00Z' } 'unexpected-log-cutoff'
    Assert-Blocked { Invoke-Workflow Fingerprint @params } 'read-approval-required'
    Assert-Blocked { Invoke-Workflow Read @params -ReadApproved -Action RestartService -Name nginx } 'unsupported-read'
    Assert-Blocked { Invoke-Workflow Execute @params -Action RestartService -Name nginx } 'confirmation-required'
    Assert-Blocked { Invoke-Workflow Read -RepositoryPath 'D:/Work/Repo' -Project XYZ -Server PROD -ReadApproved } 'project-not-registered'
    Assert-Blocked { Invoke-Workflow Register @params } 'confirmation-required'
    foreach ($action in 'DeleteBackups','PruneImages','PruneBuildCache','SqlMemory','SetJournalLimit','VacuumJournal') {
        Assert-Blocked { Invoke-Workflow Read @params -ReadApproved -Action $action } 'unsupported-read'
    }
    Assert-Blocked { Invoke-Workflow Read @params -Action JournalStatus } 'read-approval-required'
    Assert-Blocked { Invoke-Workflow Read @params -Action JournalStatus -ReadApproved -JournalMiB 512 } 'unexpected-journal-size'
    Assert-Blocked { Invoke-Workflow Prepare @params -Action RestartService -Name systemd-journald -JournalMiB 512 } 'unexpected-journal-size'
    Assert-Blocked { Invoke-Workflow Execute @params -Action VacuumJournal -JournalMiB 512 } 'confirmation-required'
    foreach ($action in 'DiskUsage','DockerDisk','DockerImages','BackupFiles','SqlMemoryLimits','ContainerMemory','ContainerMounts','WpfReleaseStatus','VolumeCreatedAt','VolumeEvents','DockerNetwork','ContainerNetworks') {
        Assert-Blocked { Invoke-Workflow Read @params -Action $action } 'read-approval-required'
    }
    Assert-Blocked { Invoke-Workflow Read @params -Action BackupFiles -Name db -BackupFiles $backup -ReadApproved } 'unexpected-backup-files'
    Assert-Blocked { Invoke-Workflow SqlMemory @params -Name db } 'read-approval-required'
    Assert-Blocked { Invoke-Workflow SqlMemory @params -Name db -ReadApproved -Action Other } 'unexpected-sql-parameters'
    if ($env:CODEX_THREAD_ID -or [Console]::IsInputRedirected) {
        Assert-Blocked { Invoke-Workflow SqlMemory @params -Name db -ReadApproved } 'interactive-only'
    }
    Assert-True ($calls -eq 0 -and $probes -eq 0 -and ![IO.File]::Exists($pinPath)) 'rejected before transport'
    $sample.HOSTKEY = Get-PinnedFingerprint $pinPath ''
    Assert-True (!$sample.HOSTKEY) 'no previous fingerprint'
    $presented = ''
    Assert-True ((Invoke-Workflow Read @params -ReadApproved -Action Uptime).status -eq 'ssh-failed') 'failed probe'
    Assert-True (![IO.File]::Exists($pinPath) -and !$calls) 'failed probe cannot authenticate'
    $presented = $firstKey
    Assert-True ((Invoke-Workflow Fingerprint @params -ReadApproved -ExpectedFingerprint $nextKey).status -eq 'host-key-mismatch') 'earlier observation disagrees'
    Assert-True (![IO.File]::Exists($pinPath) -and !$calls) 'mismatch never saved'
    Assert-True ((Invoke-Workflow Read @params -ReadApproved -Action ContainerLogs -Name web).line -match '--tail 100 web') 'approved read'
    Assert-True ($probes -eq 3 -and (Get-PinnedFingerprint $pinPath '') -ceq $firstKey) 'first read pins key'
    Assert-Blocked { Save-FirstFingerprint $pinPath $nextKey } 'host-key-mismatch'
    Assert-Blocked { Get-PinnedFingerprint $pinPath $nextKey } 'host-key-mismatch'
    $presented = $nextKey
    Assert-True ((Invoke-Workflow Read @params -ReadApproved -Action Uptime).status -eq 'host-key-mismatch') 'changed host rejected'
    Assert-True ($probes -eq 3 -and $calls -eq 1) 'existing pin checked without extra request'
    Assert-True ((Invoke-Workflow Fingerprint @params -ReadApproved).status -eq 'host-key-mismatch') 'cannot replace through probe'
    $presented = $firstKey
    Assert-True ((Invoke-Workflow Fingerprint @params -ReadApproved -ExpectedFingerprint $firstKey).status -eq 'pinned') 'repeat observed key'
    $otherPath = Join-Path $root 'hostkeys/ABC_PROD_SSH_HOSTKEY'
    Save-FirstFingerprint $otherPath $nextKey
    Assert-True ((Get-PinnedFingerprint $otherPath '') -ceq $nextKey -and (Get-PinnedFingerprint $pinPath '') -ceq $firstKey) 'separate aliases'
    [IO.File]::WriteAllText($otherPath, '')
    Assert-Blocked { Get-PinnedFingerprint $otherPath '' } 'invalid-stored-hostkey'
    $selected = Get-Target ABC DEFAULT $names
    $change = @($root,'thread-one',$root,$selected,$sample,'RestartContainer','web')
    $prepared = Invoke-ChangeStep @change
    $id = $prepared.operationId
    Assert-True ($prepared.command -match 'restart web$' -and $calls -eq 1) 'prepare local'
    Assert-Blocked { Invoke-ChangeStep @change -OperationId $id } 'confirmation-required'
    $change[1] = 'other-chat'
    Assert-Blocked { Invoke-ChangeStep @change -OperationId $id -Confirmed $true } 'operation-changed'
    $change[1] = 'thread-one'
    $change[6] = 'other'
    Assert-Blocked { Invoke-ChangeStep @change -OperationId $id -Confirmed $true } 'operation-changed'
    $change[6] = 'web'
    $sample.HOST = 'different.invalid'
    Assert-Blocked { Invoke-ChangeStep @change -OperationId $id -Confirmed $true } 'operation-changed'
    $sample.HOST = 'example.invalid'
    Assert-True ((Invoke-ChangeStep @change -OperationId $id -Confirmed $true).status -eq 'unknown') 'lost result'
    Assert-Blocked { Invoke-ChangeStep @change -OperationId $id -Confirmed $true } 'no-pending-operation'
    Assert-True ($calls -eq 2) 'single execution'
    $expired = (Invoke-ChangeStep @change).operationId
    [IO.File]::SetLastWriteTimeUtc((Join-Path $root "$expired.pending"), [datetime]::UtcNow.AddMinutes(-16))
    Assert-Blocked { Invoke-ChangeStep @change -OperationId $expired -Confirmed $true } 'operation-expired'
    Assert-True ($calls -eq 2) 'expired operation not sent'
    $delete = @($root,'thread-one',$root,$selected,$sample,'DeleteBackups','db')
    $pending = Invoke-ChangeStep @delete -BackupFiles $both
    $deleteId = $pending.operationId
    Assert-True ($pending.command.EndsWith("sh $backup $another") -and $pending.command.Contains('test ! -L "$file"') -and
        $pending.command.Contains('pwd -P') -and $pending.command.Contains('rm -- "$@"') -and
        $pending.command -notmatch 'sudo|rm -[rf]|\*') 'exact files, physical path and no recursion'
    Assert-Blocked { Invoke-ChangeStep @delete -OperationId $deleteId -BackupFiles $both } 'confirmation-required'
    Assert-Blocked { Invoke-ChangeStep @delete -OperationId $deleteId -Confirmed $true -BackupFiles $backup } 'operation-changed'
    $delete[6] = 'other'
    Assert-Blocked { Invoke-ChangeStep @delete -OperationId $deleteId -Confirmed $true -BackupFiles $both } 'operation-changed'
    $delete[6] = 'db'
    $prune = @($root,'thread-one',$root,$selected,$sample,'PruneImages','')
    $imagePlan = Invoke-ChangeStep @prune
    Assert-True ($imagePlan.command -ceq 'docker --host unix:///var/run/docker.sock image prune --all --force') 'no volume or container prune'
    Assert-Blocked { Invoke-ChangeStep @prune -OperationId $deleteId -Confirmed $true } 'operation-changed'
    Assert-True ($calls -eq 2) 'no transport during storage preparation or mismatch'
    Assert-True ((Invoke-ChangeStep @delete -OperationId $deleteId -Confirmed $true -BackupFiles $both).status -eq 'unknown') 'lost deletion response'
    Assert-Blocked { Invoke-ChangeStep @delete -OperationId $deleteId -Confirmed $true -BackupFiles $both } 'no-pending-operation'
    Assert-True ((Invoke-ChangeStep @prune -OperationId $imagePlan.operationId -Confirmed $true).status -eq 'unknown') 'lost prune response'
    Assert-Blocked { Invoke-ChangeStep @prune -OperationId $imagePlan.operationId -Confirmed $true } 'no-pending-operation'
    Assert-True ($calls -eq 4) 'one send per confirmation'
    $journal = @($root,'thread-one',$root,$selected,$sample,'SetJournalLimit','')
    $limitId = (Invoke-ChangeStep @journal -JournalMiB 512).operationId
    Assert-Blocked { Invoke-ChangeStep @journal -JournalMiB 512 -OperationId $limitId } 'confirmation-required'
    Assert-Blocked { Invoke-ChangeStep @journal -JournalMiB 256 -OperationId $limitId -Confirmed $true } 'operation-changed'
    $journal[5] = 'VacuumJournal'
    Assert-Blocked { Invoke-ChangeStep @journal -JournalMiB 512 -OperationId $limitId -Confirmed $true } 'operation-changed'
    $vacuumId = (Invoke-ChangeStep @journal -JournalMiB 512).operationId
    Assert-Blocked { Invoke-ChangeStep @journal -JournalMiB 64 -OperationId $vacuumId -Confirmed $true } 'operation-changed'
    Assert-True ($calls -eq 4) 'no journal changes during prepare or mismatch'
    Assert-True ((Invoke-ChangeStep @journal -JournalMiB 512 -OperationId $vacuumId -Confirmed $true).status -eq 'unknown') 'lost vacuum response'
    Assert-Blocked { Invoke-ChangeStep @journal -JournalMiB 512 -OperationId $vacuumId -Confirmed $true } 'no-pending-operation'
    $journal[5] = 'SetJournalLimit'
    Assert-True ((Invoke-ChangeStep @journal -JournalMiB 512 -OperationId $limitId -Confirmed $true).status -eq 'unknown') 'lost configuration response'
    Assert-Blocked { Invoke-ChangeStep @journal -JournalMiB 512 -OperationId $limitId -Confirmed $true } 'no-pending-operation'
    Assert-True ($calls -eq 6) 'journal changes sent once each'
    foreach ($action in 'RestartContainer','RestartService','SetJournalLimit','VacuumJournal','SqlMemory','Containers') {
        Assert-Blocked { Invoke-Workflow Prepare @params -Action $action -SudoCleanup } 'unsupported-sudo-cleanup'
        Assert-Blocked { Get-SudoCleanupLine $action '' '' } 'unsupported-sudo-cleanup'
    }
    Assert-Blocked { Invoke-Workflow Read @params -Action PruneImages -ReadApproved -SudoCleanup } 'unsupported-sudo-cleanup'
    foreach ($action in 'PruneImages','PruneBuildCache','DeleteBackups') {
        $targetName = if ($action -ceq 'DeleteBackups') { 'db' } else { '' }
        $fileList = if ($targetName) { $selection } else { '' }
        $request = @($root,'thread-one',$root,$selected,$sample,$action,$targetName)
        $plan = Invoke-ChangeStep @request -BackupFiles $fileList -SudoCleanup
        $expected = "/usr/bin/sudo -k -S -p '' -- " + (Get-RemoteLine $action $targetName 1 $fileList)
        Assert-True ($plan.command -ceq $expected) "bind sudo to $action"
        if ($action -ceq 'PruneBuildCache') {
            Assert-True ($plan.command.EndsWith('docker --host unix:///var/run/docker.sock builder prune --all --force')) 'builder only'
        }
        Assert-Blocked { Invoke-ChangeStep @request -BackupFiles $fileList -OperationId $plan.operationId -Confirmed $true } 'operation-changed'
        Assert-Blocked { Invoke-ChangeStep @request -BackupFiles $fileList -OperationId $plan.operationId -SudoCleanup } 'confirmation-required'
        if ($targetName) {
            Assert-Blocked { Invoke-ChangeStep @request -BackupFiles 'keep=44:99,22:88,11:77' -OperationId $plan.operationId -SudoCleanup -Confirmed $true } 'operation-changed'
        }
        $result = Invoke-ChangeStep @request -BackupFiles $fileList -OperationId $plan.operationId -SudoCleanup -Confirmed $true
        Assert-True ($result.status -ceq 'completed') 'confirmed sudo cleanup'
        Assert-Blocked { Invoke-ChangeStep @request -BackupFiles $fileList -OperationId $plan.operationId -SudoCleanup -Confirmed $true } 'no-pending-operation'
    }
    Assert-True ($calls -eq 9) 'one transport per elevated cleanup'
    $beforeSqlCalls = $calls
    $beforeSqlProbes = $probes
    $sqlSteps = [Collections.Generic.List[string]]::new()
    $sqlValues = @{}
    function Get-SqlSetting($Name) { return $script:sqlValues[$Name] }
    $setup = Invoke-Workflow SqlSetup @params
    Assert-True ($setup.login -ceq 'codex_ro_ABC_DEFAULT' -and $setup.setupSql.Contains('CONNECT ANY DATABASE') -and
        $setup.setupSql.Contains('SELECT ALL USER SECURABLES') -and !$setup.setupSql.Contains('CREATE USER') -and
        $setup.setupSql.Contains('<QUOTED_PASSWORD>')) 'one reader per server without a database registry'
    $prod = Invoke-Workflow SqlSetup -RepositoryPath 'D:/Work/Repo' -Project ABC -Server PROD
    Assert-True ($prod.userVariable -ceq 'ABC_PROD_SQL_USER' -and $prod.login -cne $setup.login) 'server credential isolation'
    Assert-Blocked { Invoke-Workflow SqlRead @params -Database MAIN -SqlReadApproved } 'read-approval-required'
    Assert-Blocked { Invoke-Workflow SqlRead @params -Database MAIN -ReadApproved } 'sql-read-approval-required'
    Assert-Blocked { Invoke-Workflow Read @params -Action Uptime -SqlReadApproved } 'unexpected-sql-parameters'
    Assert-Blocked { Invoke-Workflow SqlSetup @params -Query 'SELECT 1' } 'unexpected-sql-parameters'
    $approved = @{ReadApproved=$true;SqlReadApproved=$true}
    Assert-Blocked { Invoke-Workflow SqlSetup @params -Database MAIN } 'unexpected-sql-parameters'
    Assert-Blocked { Invoke-Workflow SqlList @params -ReadApproved } 'sql-read-approval-required'
    Assert-Blocked { Invoke-Workflow SqlList @params -SqlReadApproved } 'read-approval-required'
    Assert-Blocked { Invoke-Workflow SqlList @params @approved -Query 'SELECT 1' } 'unexpected-sql-parameters'
    Assert-Blocked { Invoke-Workflow Read @params -Container sql -ReadApproved } 'unexpected-sql-parameters'
    Assert-Blocked { Invoke-Workflow SqlRead @params @approved -Container 'sql;id' } 'invalid-sql-container'
    Assert-Blocked { Invoke-Workflow SqlRead @params @approved -Database ' ' } 'invalid-sql-database'
    Assert-Blocked { Invoke-Workflow SqlRead @params @approved -Name other } 'unexpected-sql-parameters'
    $missing = Invoke-Workflow SqlRead @params @approved -Query 'SELECT 1'
    Assert-True ($missing.status -ceq 'missing-settings' -and ($missing.missing -join ',') -ceq
        'ABC_DEFAULT_SQL_USER,ABC_DEFAULT_SQL_PASSWORD') 'only missing SQL names'
    $sqlValues[$setup.userVariable] = $setup.login
    $sqlValues[$setup.passwordVariable] = "test`nsecret"
    Assert-Blocked { Invoke-Workflow SqlRead @params @approved -Database MAIN -Query 'SELECT 1' } 'invalid-sql-password'
    $sqlValues[$setup.passwordVariable] = '  '
    $missing = Invoke-Workflow SqlRead @params @approved -Database MAIN -Query 'SELECT 1'
    Assert-True ($missing.missing.Count -eq 1 -and $missing.missing[0] -ceq $setup.passwordVariable) 'blank password'
    $sqlValues[$setup.passwordVariable] = 'test-secret'
    $sqlValues[$setup.userVariable] = 'sa'
    Assert-Blocked { Invoke-Workflow SqlRead @params @approved -Database MAIN -Query 'SELECT 1' } 'sql-reader-login-required'
    $sqlValues[$setup.userVariable] = $setup.login
    $other = Invoke-Workflow SqlList -RepositoryPath 'D:/Work/Repo' -Project ABC -Server PROD @approved
    Assert-True ($other.status -ceq 'missing-settings' -and $other.missing[0] -ceq 'ABC_PROD_SQL_USER') 'no credential fallback'
    foreach ($sql in @(
        '', 'DELETE FROM dbo.T', 'EXEC p', 'UPDATE t SET x = 1', 'SELECT 1; SELECT 2', 'SELECT FROM',
        'SELECT * INTO dbo.Copy FROM dbo.T', 'WITH c AS (SELECT 1 AS x) DELETE FROM c',
        'SELECT NEXT VALUE FOR dbo.s', 'SELECT * FROM Other.dbo.T', 'SELECT * FROM [Other]..[T]',
        'SELECT OBJECT_ID(''other.dbo.Orders'')', 'SELECT OBJECT_NAME(42,1)', 'SELECT DB_NAME(1)',
        'SELECT * FROM dbo.T WITH (TABLOCKX)', 'SELECT * FROM dbo.T FOR UPDATE',
        'SELECT * FROM (DELETE FROM dbo.T OUTPUT deleted.Id) d', 'SELECT * FROM srv.db.dbo.t',
        'SELECT * FROM (SELECT * FROM Other.dbo.T) q', 'SELECT dbo.MyFunction(1)',
        'SELECT * FROM t WITH (UPDLOCK)', 'SELECT * FROM OPENQUERY(remote, ''select 1'')',
        'SELECT * FROM OPENROWSET(BULK ''file'', SINGLE_BLOB) t', 'SELECT * FROM sys.fn_my_permissions(NULL, ''DATABASE'')',
        'SELECT @a = 1', 'SELECT 1 OPTION (RECOMPILE)', 'SELECT 1 -- comment', 'SELECT 1 /* more */',
        "SELECT 1`nGO`nSELECT 2", "SELECT 1`nGO", "SELECT 1`n!! whoami", "SELECT 1`n:r test.sql"
    )) {
        Assert-Blocked { Invoke-Workflow SqlRead @params @approved -Database MAIN -Query $sql } 'unsupported-sql-query'
    }
    Assert-True ($calls -eq $beforeSqlCalls -and $probes -eq $beforeSqlProbes) 'no SSH for setup, missing credentials or rejected SQL'
    foreach ($sql in @(
        'SELECT 1', 'SELECT TOP (10) * FROM [dbo].[Orders] ORDER BY Id DESC;',
        'WITH c AS (SELECT Id FROM dbo.T) SELECT a.Id, COUNT(*) AS n FROM c a JOIN dbo.B b ON a.Id=b.Id GROUP BY a.Id HAVING COUNT(*) > 1',
        'SELECT name FROM sys.tables WHERE object_id IN (SELECT object_id FROM sys.columns)',
        'SELECT * FROM INFORMATION_SCHEMA.COLUMNS', 'SELECT N''Привет'' AS [Текст]', 'SELECT GETUTCDATE()',
        'SELECT name FROM sys.columns WHERE object_id=OBJECT_ID(N''dbo.T'')',
        'SELECT CASE WHEN x IS NULL THEN 0 ELSE 1 END AS n FROM dbo.T',
        'SELECT DATEADD(day, -1, GETDATE())'
    )) {
        Assert-True ([ServerWorkflow.ReadQuery]::IsAllowed($sql)) "read syntax $sql"
    }
    $sql = "SELECT N'данные`n!! whoami`nGO`n:r test.sql'"
    $id = 'a' * 64
    $secondId = 'b' * 64
    $catalogFailure = $false
    $shopHex = [Convert]::ToHexString([Text.Encoding]::Unicode.GetBytes('Shop'))
    $logHex = [Convert]::ToHexString([Text.Encoding]::Unicode.GetBytes('Журнал 2'))
    $catalogRows = "DB:$shopHex`nEND`n"
    $containerRows = "$secondId|fake|mcr.microsoft.com/mssql/server-copy:latest"
    Assert-Blocked { Invoke-Workflow SqlRead @params @approved -Query 'SELECT 1' } 'no-sql-containers'
    $containerRows += "`n$id|mssql|mcr.microsoft.com/mssql/server:2022-latest"
    $read = Invoke-Workflow SqlRead @params @approved -Query $sql
    Assert-True ($read.container -ceq 'mssql' -and $read.database -ceq 'Shop' -and
        ($sqlSteps -join ',') -ceq 'containers,containers,databases,query') 'single instance and database automatic'
    Assert-True ($catalogLine.Contains("exec -i $id sh") -and $read.line.Contains("exec -i $id sh") -and $read.line.Contains('-t 15') -and
        $read.line -notmatch 'sudo|test-secret|codex_ro_|whoami|Shop') 'fixed SQL shell command'
    Assert-True ($sqlInput.database -ceq 'Shop' -and $sqlInput.batch.Contains('SET ROWCOUNT 500') -and
        $sqlInput.batch.Contains('db_denydatawriter') -and !$sqlInput.batch.Contains('whoami') -and
        $sqlInput.batch.Contains([Convert]::ToHexString([Text.Encoding]::Unicode.GetBytes($sql)))) 'Unicode input isolated from sqlcmd'
    Assert-True ((Protect-Output 'test-secret' $sqlInput) -ceq '[hidden]') 'SQL output masking'
    Assert-True ($sqlInput.batch.Contains([Convert]::ToHexString([Text.Encoding]::Unicode.GetBytes($setup.login))) -and
        $sqlInput.batch.Contains([Convert]::ToHexString([Text.Encoding]::Unicode.GetBytes('Shop')))) 'check actual login and database'
    Assert-True ($sqlInput.batch.IndexOf('sys.database_permissions') -ge 0 -and $sqlInput.batch.IndexOf('THROW 51000') -ge 0 -and
        $sqlInput.batch.IndexOf('THROW 51000') -lt $sqlInput.batch.IndexOf('EXEC sys.sp_executesql')) 'privilege guard precedes read'
    $guardSql = $sqlInput.batch -replace '\s+', ' '
    Assert-True ($guardSql.Contains("FROM sys.database_principals WHERE sid = SUSER_SID() AND type = 'S'")) 'resolve direct database user by login SID'
    Assert-True ($guardSql.Contains("WHERE member_principal_id = @readerId") -and
        $guardSql.Contains("IF @readerId IS NOT NULL AND @readerId <> USER_ID()")) 'role check uses the verified principal'
    Assert-True (!$guardSql.Contains('grantee_principal_id = USER_ID()')) 'implicit public principal is not a direct grantee'
    Assert-True ($guardSql.Contains("IF @readerId IS NULL AND NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE principal_id = USER_ID() AND type = 'R' AND name = N'public')")) 'only implicit public context may lack a mapped SQL user'
    Assert-True ($guardSql.Contains('IF USER_ID() IS NULL OR SUSER_SID() IS NULL')) 'unresolved identities are rejected'
    $grantFilter = "FROM sys.database_permissions WHERE grantee_principal_id = @readerId AND state IN ('G','W') " +
        "AND permission_name NOT IN ('CONNECT','SELECT') " +
        "AND NOT (state = 'G' AND class_desc = 'DATABASE' AND permission_name IN " +
        "('VIEW ANY COLUMN ENCRYPTION KEY DEFINITION','VIEW ANY COLUMN MASTER KEY DEFINITION')) ORDER BY permission_name;"
    Assert-True ($guardSql.Contains($grantFilter)) 'only ordinary database grants for the two key metadata permissions are exempt'
    Assert-True ($guardSql.Contains("WHERE permission_name IN ('CONTROL','ALTER','EXECUTE','INSERT','UPDATE','DELETE','CREATE TABLE','ALTER ANY ROLE') ORDER BY permission_name;")) 'effective write and control permissions still blocked'
    Assert-True ($guardSql.Contains("WHERE permission_name NOT IN ('CONNECT SQL','VIEW ANY DATABASE','CONNECT ANY DATABASE','SELECT ALL USER SECURABLES') ORDER BY permission_name;")) 'server permissions remain restricted'
    $checks = @(
        'login-mismatch','database-mismatch','sysadmin','server-role','missing-select-all',
        'missing-connect-any','server-permission','system-database','database-owner',
        'database-principal','database-role','database-grant','database-permission'
    )
    $catalogBatch = New-SqlBatch $setup.login 'master' '' -ListOnly
    foreach ($check in $checks) {
        $marker = "Invalid reader permissions [$check]"
        $position = $sqlInput.batch.IndexOf($marker)
        Assert-True ($position -ge 0 -and $position -lt $sqlInput.batch.IndexOf('EXEC sys.sp_executesql')) "guard before query $check"
        Assert-True ($catalogBatch.Contains($marker) -eq ($checks.IndexOf($check) -lt 7)) "catalog guard scope $check"
        $failure = Get-SqlReadFailure 1 "Msg 51000, State 1`r`n$marker`r`ntest-secret"
        Assert-True ($failure.code -ceq 'sql-reader-permissions' -and $failure.reason -ceq $check -and
            ($failure | ConvertTo-Json) -notmatch 'test-secret') "safe permission reason $check"
    }
    $failure = Get-SqlReadFailure 1 'Invalid reader permissions [database-permission] [EXECUTE] test-secret'
    Assert-True ($failure.reason -ceq 'database-permission' -and $failure.permission -ceq 'EXECUTE' -and
        ($failure | ConvertTo-Json) -notmatch 'test-secret') 'effective permission identified'
    $failure = Get-SqlReadFailure 1 'Invalid reader permissions [database-grant] [SENSITIVE]'
    Assert-True (!$failure.ContainsKey('permission') -and $failure.reason -ceq 'database-grant') 'unknown permission redacted'
    $failure = Get-SqlReadFailure 1 'Invalid reader permissions [database-grant] [VIEW ANY COLUMN ENCRYPTION KEY DEFINITION]'
    Assert-True ($failure.reason -ceq 'database-grant' -and
        $failure.permission -ceq 'VIEW ANY COLUMN ENCRYPTION KEY DEFINITION') 'column key metadata grant identified'
    $failure = Get-SqlReadFailure 1 'Invalid reader permissions [test-secret]'
    Assert-True (!$failure.ContainsKey('reason') -and ($failure | ConvertTo-Json) -notmatch 'test-secret') 'unknown reason redacted'
    $failure = Get-SqlReadFailure 1 'Invalid reader permissions test-secret'
    Assert-True ($failure.code -ceq 'sql-reader-permissions' -and ($failure | ConvertTo-Json) -notmatch 'test-secret') 'SQL failure redaction'
    Assert-True ((Get-SqlReadFailure 127 '').code -ceq 'sqlcmd-missing') 'missing sqlcmd'
    Assert-True ((Get-SqlReadFailure 1 'sensitive').code -ceq 'sql-read-failed') 'generic failure'
    $scheduleQuery = @'
WITH numbers AS (
    SELECT TOP (120) ROW_NUMBER() OVER (ORDER BY object_id, column_id) - 1 AS i FROM sys.all_columns
), dates AS (
    SELECT a.GroupId, a.SupplierId, JSON_VALUE(a.OrderDates, CONCAT('$[', i, ']')) AS ordered,
           JSON_VALUE(a.DeliveryDates, CONCAT('$[', i, ']')) AS delivered
    FROM Assignments a CROSS JOIN numbers
), events AS (
    SELECT GroupId, SupplierId, ordered AS dt, 1 AS orders, 0 AS deliveries FROM dates WHERE ordered <= '2026-12-23'
    UNION ALL
    SELECT GroupId, SupplierId, delivered, 0, 1 FROM dates WHERE delivered IS NOT NULL
), timeline AS (
    SELECT GroupId, SupplierId, dt, MAX(orders) AS orders, MAX(deliveries) AS deliveries
    FROM events GROUP BY GroupId, SupplierId, dt
), ranked AS (
    SELECT GroupId, SupplierId, dt, orders, deliveries,
           SUM(deliveries) OVER (PARTITION BY GroupId, SupplierId ORDER BY dt) AS position,
           SUM(orders) OVER (PARTITION BY GroupId, SupplierId ORDER BY dt DESC) AS remaining
    FROM timeline
)
SELECT r.dt, COUNT(*) AS planned, COUNT(o.Id) AS found
FROM ranked r LEFT JOIN Orders o ON o.GroupId = r.GroupId AND o.SupplierId = r.SupplierId AND o.DeliveryDate = r.dt
WHERE r.deliveries = 1 AND r.position >= r.remaining GROUP BY r.dt
'@
    $prefix = "SELECT N'" + ('я' * 502) + "📅`nGO`n!! whoami`n"
    $limitQuery = $prefix + ('д' * (7999 - $prefix.Length)) + "'"
    foreach ($longQuery in @($scheduleQuery, $limitQuery)) {
        $sqlSteps.Clear()
        $read = Invoke-Workflow SqlRead @params @approved -Query $longQuery
        Assert-True ($read.status -ceq 'ok' -and ($sqlSteps -join ',') -ceq 'containers,databases,query') 'one long SELECT'
        $batch = $sqlInput.batch
        Assert-True ($batch -notmatch '(?m)^.{4096}' -and !$batch.Contains('whoami')) 'bounded sqlcmd input lines'
        $parts = [regex]::Matches($batch, '(?m)^SET @queryBytes = @queryBytes \+ 0x([A-F0-9]+);\r?$')
        $payload = ($parts | ForEach-Object { $_.Groups[1].Value }) -join ''
        Assert-True ($parts.Count -gt 1 -and $payload -ceq [Convert]::ToHexString([Text.Encoding]::Unicode.GetBytes($longQuery))) 'exact UTF-16 payload in order'
        $check = $batch.IndexOf("IF DATALENGTH(@queryBytes) <> $($longQuery.Length * 2)")
        $decode = $batch.IndexOf('CONVERT(nvarchar(max), @queryBytes)')
        Assert-True ($batch.Contains('DECLARE @queryBytes varbinary(max) = 0x;') -and
            $check -gt $parts[-1].Index -and $decode -gt $check -and $batch.IndexOf('EXEC sys.sp_executesql') -gt $decode -and
            [regex]::Matches($batch, 'EXEC sys\.sp_executesql @query;').Count -eq 1) 'validate and decode once before execution'
    }
    $sqlSteps.Clear()
    Assert-Blocked { Invoke-Workflow SqlRead @params @approved -Query ($limitQuery + ' ') } 'unsupported-sql-query'
    Assert-Blocked { Invoke-Workflow SqlRead @params @approved -Query ($scheduleQuery + '; DELETE FROM Orders') } 'unsupported-sql-query'
    Assert-True ($sqlSteps.Count -eq 0) 'reject oversized or multi-statement input before transport'
    $sqlSteps.Clear()
    $containerRows += "`n$secondId|mssql-new|mcr.microsoft.com/mssql/server:2019-latest"
    $selection = Invoke-Workflow SqlRead @params @approved -Query 'SELECT 1'
    Assert-True ($selection.status -ceq 'select-container' -and ($selection.containers -join ',') -ceq 'mssql,mssql-new') 'choose running instance'
    Assert-Blocked { Invoke-Workflow SqlList @params @approved -Container fake } 'sql-container-unavailable'
    Assert-True (($sqlSteps -join ',') -ceq 'containers,containers') 'no credentials before container is selected'
    $sqlSteps.Clear()
    $catalogRows = "1> 2> DB:$shopHex`r`nDB:$logHex`r`nEND`r`n"
    $selection = Invoke-Workflow SqlRead @params @approved -Container mssql-new -Query 'SELECT 1'
    Assert-True ($selection.status -ceq 'select-database' -and $selection.databases.Count -eq 2 -and
        $selection.databases -ccontains 'Журнал 2' -and ($sqlSteps -join ',') -ceq 'containers,databases') 'choose database before query'
    $list = Invoke-Workflow SqlList @params @approved -Container mssql-new
    Assert-True ($list.status -ceq 'ok' -and $list.databases.Count -eq 2 -and $sqlSteps -notcontains 'query') 'discovery only'
    foreach ($badDb in 'master','missing','Shop; DROP TABLE t','shop') {
        Assert-Blocked { Invoke-Workflow SqlRead @params @approved -Container mssql -Database $badDb -Query 'SELECT 1' } 'sql-database-unavailable'
    }
    Assert-True ($sqlSteps -notcontains 'query') 'no query on invalid selection'
    $read = Invoke-Workflow SqlRead @params @approved -Container mssql-new -Database 'Журнал 2' -Query 'SELECT 1'
    Assert-True ($read.line.Contains("exec -i $secondId sh") -and $sqlInput.database -ceq 'Журнал 2' -and
        $sqlInput.user -ceq $setup.login -and $sqlInput.batch.Contains($logHex)) 'explicit instance and database'
    $catalogRows = "DB:4B00650079007300`nDB:43006F0075006E007400`nEND"
    $selection = Invoke-Workflow SqlRead @params @approved -Container mssql -Query 'SELECT 1'
    Assert-True ($selection.status -ceq 'select-database' -and ($selection.databases -join ',') -ceq 'Count,Keys') 'database names cannot shadow dictionary properties'
    $catalogRows = 'END'
    Assert-Blocked { Invoke-Workflow SqlRead @params @approved -Container mssql -Query 'SELECT 1' } 'no-sql-databases'
    Assert-Blocked { ConvertFrom-SqlInventory databases "DB:$shopHex" } 'incomplete-database-list'
    Assert-Blocked { ConvertFrom-SqlInventory databases "DB:0A00`nEND" } 'invalid-database-list'
    Assert-Blocked { ConvertFrom-SqlInventory databases "END`nDB:$shopHex" } 'invalid-database-list'
    Assert-Blocked { ConvertFrom-SqlInventory containers 'malformed' } 'invalid-container-list'
    Assert-Blocked { Get-SqlReadLine 'mssql;whoami' } 'invalid-sql-container'
    $sqlSteps.Clear()
    $catalogFailure = $true
    $failedRead = Invoke-Workflow SqlRead @params @approved -Container mssql -Query 'SELECT 1'
    Assert-True ($failedRead.status -ceq 'failed' -and ($sqlSteps -join ',') -ceq 'containers,databases') 'no retry on other container'
    Assert-True ((Get-DockerFailure 'sudo: a password is required') -eq 'sudo-password-required') 'noninteractive sudo'
    Assert-True ((Get-DockerFailure 'sample is not allowed to execute command') -eq 'sudo-denied') 'sudo policy'
    $attempts = [Collections.Generic.List[string]]::new()
    Assert-True ((Get-HostReadFailure "du: cannot read directory '/var': Permission denied") -ceq 'permission-denied') 'disk access denied'
    Assert-True ((Get-HostReadFailure 'No journal files were opened due to insufficient permissions.') -ceq 'permission-denied') 'service log denial'
    Assert-True ((Get-HostReadFailure 'du: No such file or directory') -ceq 'command-failed') 'missing host path is not a permission problem'
    Assert-True ((Get-HostReadFailure 'sudo: a password is required') -ceq 'sudo-password-required') 'noninteractive host sudo'
    $hint = 'Hint: You are currently not seeing messages from other users and the system.'
    $serviceLogs = Get-RemoteLine ServiceLogs nginx 25
    Assert-True (Test-PartialJournalRead $serviceLogs $hint) 'partial system journal despite zero exit status'
    Assert-True (Test-PartialJournalRead "sudo -n -- $serviceLogs" $hint) 'partial reads still fail after sudo'
    Assert-True (!(Test-PartialJournalRead $serviceLogs '')) 'complete service journal'
    Assert-True (!(Test-PartialJournalRead (Get-RemoteLine ContainerLogs web 25) $hint)) 'container output cannot trigger journal retry'
    Assert-True ((Get-DockerFailure 'find: /var/opt/mssql/backups: Permission denied') -ceq 'permission-denied') 'in-container permissions are distinct'
    Assert-True ((Get-DockerFailure 'permission denied while trying to connect to the docker API at unix:///var/run/docker.sock') -ceq 'docker-socket-permission-denied') 'docker API denial'
    foreach ($action in 'DeleteBackups','PruneImages','PruneBuildCache','RestartContainer','RestartService','SetJournalLimit','VacuumJournal','SqlRead','SqlList','SqlMemory','Other') {
        Assert-Blocked { Get-SudoReadLine @{Action=$action; Name='sample'; Lines=1} -WithPassword } 'unsupported-sudo-command'
    }
    Assert-Blocked { Get-SudoReadLine @{Action='DiskUsage'; Name='../'; Lines=1} } 'invalid-target-name'
    Assert-Blocked { Get-SudoReadLine @{Action='BackupFiles'; Name='db'; Lines=1; BackupFiles=$backup} } 'unexpected-backup-files'
    Assert-Blocked { Invoke-PinnedTransport $sample 'other' -SudoRead @{Action='Memory'; Lines=1} } 'unsupported-sudo-command'
    Assert-Blocked { Invoke-PinnedTransport $sample -Change -SudoRead @{Action='Memory'; Lines=1} } 'unsupported-sudo-command'
    Assert-Blocked { Invoke-PinnedTransport $sample -WithPassword } 'unsupported-sudo-command'
    Assert-True ((Get-RemoteLine DiskUsage Containerd 1).EndsWith(' -- /var/lib/containerd')) 'containerd disk path'
    Assert-True ((Get-RemoteLine DiskUsage VarOpt 1).EndsWith(' -- /var/opt')) 'var opt disk path'
    $reason = 'docker-socket-permission-denied'
    $sudoResult = 'sudo-denied'
    function Invoke-ServerTransport($Settings,$Line,[switch]$Probe,[switch]$Change,[switch]$ManualSql,$SqlRead,$SudoRead,[switch]$WithPassword) {
        if ($SudoRead) {
            Assert-True (!$Line -and !$Change -and !$SqlRead -and !$ManualSql -and !$Probe) 'only a structured read'
            $Line = Get-SudoReadLine $SudoRead -WithPassword:$WithPassword
        }
        $script:attempts.Add($Line)
        if (!$SudoRead) { return @{status='failed';code=$script:reason} }
        if ($WithPassword) { return @{status='ok';output='sample'} }
        return @{status='failed';code=$script:sudoResult}
    }
    $denied = Invoke-Workflow Read @params -ReadApproved -Action ContainerLogs -Name web -Lines 25
    Assert-True ($denied.usedSudo -and $denied.code -ceq 'sudo-denied' -and $attempts.Count -eq 2 -and $attempts[1] -ceq ('sudo -n -- ' + $attempts[0])) 'one identical privileged read'
    $attempts.Clear()
    [void](Invoke-Workflow Read @params -ReadApproved -Action ContainerFileLogs -Name web -LogDate 20261218 -LogMatch 'scheduled run' -LogAfter 5 -Lines 40)
    Assert-True ($attempts.Count -eq 2 -and $attempts[0] -ceq $files -and $attempts[1] -ceq "sudo -n -- $files") 'preserve validated log filter'
    $attempts.Clear()
    [void](Invoke-Workflow Read @params -ReadApproved -Action Memory)
    Assert-True ($attempts.Count -eq 1) 'host diagnostic ignores socket failures'
    $reason = 'permission-denied'
    $attempts.Clear()
    [void](Invoke-Workflow Read @params -ReadApproved -Action BackupFiles -Name db)
    Assert-True ($attempts.Count -eq 1) 'no elevation for failed access inside container'
    $sudoResult = 'sudo-password-required'
    foreach ($action in 'Disk','DiskUsage','Memory','Processes','ServiceState','ServiceLogs','JournalStatus') {
        $item = switch ($action) {
            'DiskUsage' { 'Var' }
            { $_ -in 'ServiceState','ServiceLogs' } { 'nginx' }
            default { '' }
        }
        $attempts.Clear()
        $answer = Invoke-Workflow Read @params -ReadApproved -Action $action -Name $item
        $expected = Get-RemoteLine $action $item 100
        Assert-True ($answer.usedSudo -and $answer.status -ceq 'ok' -and $attempts.Count -eq 3 -and $attempts[0] -ceq $expected) "host retry $action"
        if ($action -ceq 'JournalStatus') {
            $expected = "/bin/sh -ec '" + $journalStatus.Replace("'", "'\''") + "'"
        }
        Assert-True ($attempts[1] -ceq "sudo -n -- $expected" -and $attempts[2] -ceq "/usr/bin/sudo -k -S -p '' -- $expected") "bounded host retry $action"
    }
    $reason = 'container-not-found'
    $attempts.Clear()
    [void](Invoke-Workflow Read @params -ReadApproved -Action ContainerState -Name web)
    Assert-True ($attempts.Count -eq 1) 'no elevation for unrelated failures'
    $reason = 'permission-denied'
    foreach ($sudoResult in 'sudo-terminal-required','sudo-auth-failed','sudo-denied','sudo-missing','command-failed') {
        $attempts.Clear()
        $answer = Invoke-Workflow Read @params -ReadApproved -Action DiskUsage -Name Var
        Assert-True ($attempts.Count -eq 2 -and $answer.usedSudo -and $answer.code -ceq $sudoResult) "no password retry for $sudoResult"
    }
    $sudoResult = 'sudo-password-required'
    $attempts.Clear()
    Assert-Blocked { Invoke-Workflow Read @params -ReadApproved -Action RestartContainer -Name web } 'unsupported-read'
    Assert-True ($attempts.Count -eq 0) 'no restart through read'
    $reason = 'docker-socket-permission-denied'
    foreach ($action in 'Containers','ContainerStats','ContainerState','ContainerLogs','DockerDisk','DockerImages','BackupFiles','SqlMemoryLimits','ContainerMemory','ContainerMounts','WpfReleaseStatus','VolumeCreatedAt','VolumeEvents','ContainerFileLogs','DockerNetwork','ContainerNetworks') {
        $attempts.Clear()
        $item = if ($action -in 'Containers','ContainerStats','DockerDisk','DockerImages') { '' } else { 'sample' }
        $extra = if ($action -ceq 'ContainerFileLogs') { @{LogDate='20261218'} } else { @{} }
        $answer = Invoke-Workflow Read @params -ReadApproved -Action $action -Name $item @extra
        Assert-True ($answer.usedSudo -and $answer.status -ceq 'ok' -and $attempts.Count -eq 3 -and $attempts[1] -ceq ('sudo -n -- ' + $attempts[0]) -and $attempts[2] -ceq ("/usr/bin/sudo -k -S -p '' -- " + $attempts[0])) "single stdin sudo retry $action"
        Assert-True (($attempts -join ' ') -notmatch 'testpass') 'no password in command'
    }
    $remote = [pscustomobject]@{Stream=[IO.MemoryStream]::new();Result='ok'}
    $remote | Add-Member ScriptMethod ExecuteAsync { param($Token) return [Threading.Tasks.Task]::CompletedTask }
    $remote | Add-Member ScriptMethod CreateInputStream { return $this.Stream }
    $answer = Invoke-SudoInput $remote 'testpass'
    Assert-True ($answer -ceq 'ok' -and !$remote.Stream.CanWrite) 'output only and stdin closed'
    Assert-True ([Text.Encoding]::UTF8.GetString($remote.Stream.ToArray()) -ceq "testpass`n") 'one password line'
    $remote.Stream = [IO.MemoryStream]::new()
    $answer = Invoke-RemoteInput $remote @('sample-login', 'sample-! $value')
    Assert-True ($answer -ceq 'ok' -and !$remote.Stream.CanWrite) 'two-field input closed'
    Assert-True ([Text.Encoding]::UTF8.GetString($remote.Stream.ToArray()) -ceq ("sample-login`n" + 'sample-! $value' + "`n")) 'literal values on separate stdin lines'
    Assert-Blocked { Invoke-SudoInput $remote "first`nsecond" } 'unsupported-sudo-password'
    Assert-True ((Get-DockerFailure 'sudo: 1 incorrect password attempt') -eq 'sudo-auth-failed') 'stop on sudo authentication failure'
    function Invoke-PinnedTransport($Settings,$Line) {
        return @{status='ok';output="one`ntwo`nthree`n";truncated=$false}
    }
    $minute = Invoke-Workflow Read @params -ReadApproved -Action ContainerLogs -Name web -UntilUtc '2026-12-18T01:06:45Z' -Lines 2
    Assert-True ($minute.truncated -and $minute.output -ceq "one`ntwo") 'historical read signals omitted lines'
    function Get-JiraRegistry { throw 'unexpected-jira-access' }
    Assert-Blocked { Invoke-Workflow Resolve } 'absolute-local-repository-required'
    Assert-Blocked { Invoke-Workflow Resolve -ServerProfile '' } 'invalid-server-profile'
    Assert-Blocked { Invoke-Workflow Resolve -ServerProfile LAB5 -RepositoryPath $root } 'mixed-server-targets'
    Assert-Blocked { Invoke-Workflow Resolve -ServerProfile LAB5 -Server DEFAULT } 'mixed-server-targets'
    Assert-Blocked { Invoke-Workflow Resolve -ServerProfile LAB5 -Project ABC } 'mixed-server-targets'
    Assert-Blocked { Invoke-Workflow Register -ServerProfile LAB5 } 'confirmation-required'
    Assert-Blocked { Invoke-Workflow Register -ServerProfile LAB5 -Confirmed -Action Disk } 'unexpected-profile-parameters'
    Assert-True ((Invoke-Workflow Resolve -ServerProfile UNKNOWN).status -ceq 'unregistered-profile') 'explicit registration required'
    Assert-Blocked { Invoke-Workflow Read -ServerProfile UNKNOWN -Action Disk -ReadApproved } 'profile-not-registered'
    $independent = Invoke-Workflow Resolve -ServerProfile ABC
    Assert-True ($independent.source -ceq 'profile' -and $independent.profile -ceq 'ABC' -and
        $independent.prefix -ceq 'SERVER_PROFILE_ABC_SSH_' -and $independent.missing.Count -eq 4) 'same-name project credentials isolated'
    $names = @('HOST','USER','PASSWORD','PORT' | ForEach-Object { 'SERVER_PROFILE_LAB5_SSH_' + $_ })
    $lab = Invoke-Workflow Resolve -ServerProfile LAB5
    Assert-True ($lab.missing.Count -eq 0 -and !$lab.project) 'standalone host without Jira'
    Assert-True ((Invoke-Workflow SqlSetup -ServerProfile LAB5).userVariable -ceq 'SERVER_PROFILE_LAB5_SQL_USER') 'profile SQL identity isolated'
    Assert-Blocked { Invoke-Workflow SqlList -ServerProfile LAB5 -ReadApproved } 'sql-read-approval-required'
    Assert-Blocked { Invoke-Workflow Fingerprint -ServerProfile LAB5 } 'read-approval-required'
    Assert-Blocked { Invoke-Workflow Read -ServerProfile LAB5 -Action Disk } 'read-approval-required'
    Assert-Blocked { Invoke-Workflow Execute -ServerProfile LAB5 -Action RestartService -Name nginx } 'confirmation-required'
    $response = Invoke-Workflow Read -ServerProfile LAB5 -Action Disk -ReadApproved
    Assert-True ($response.status -ceq 'ok') 'approved standalone read uses test transport'
    $pending = Invoke-ChangeStep $root 'thread' 'profile:LAB5' $lab $sample RestartService nginx '' $false
    Assert-True ($pending.profile -ceq 'LAB5') 'pending action identifies standalone profile'
    Assert-Blocked { Invoke-ChangeStep $root 'thread' 'profile:ABC' $independent $sample RestartService nginx $pending.operationId $true } 'operation-changed'
    "PASS $count offline checks"
} finally {
    $tempRoot = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
    if ($fixture.Parent.FullName -eq $tempRoot -and $fixture.Name.StartsWith('server-workflow-')) {
        Remove-Item -LiteralPath $fixture.FullName -Recurse -Force
    }
}
