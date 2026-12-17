#requires -Version 7.5
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
foreach ($file in 'Projects','Connection','Operations','Workflow') { . "$PSScriptRoot/../client/$file.ps1" }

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
    Assert-Blocked { Get-RemoteLine 'Shell' 'x' 1 } 'unexpected-target-name'
    Assert-True ((Get-RemoteLine 'ServiceLogs' 'nginx' 42) -match '-n 42 -u nginx.service') 'service log range'

    Import-SshTransport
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
    function Get-SettingNames { return $script:names }
    function Get-ConnectionSettings($Target,[switch]$Probe) { return $script:sample }
    function Invoke-ServerTransport($Settings,$Line,[switch]$Probe,[switch]$Change) {
        if ($Probe) {
            $script:probes++
            if (!$script:presented) { return @{status='ssh-failed'} }
            return @{status='unverified'; fingerprint=$script:presented}
        }
        if ($Settings.HOSTKEY -cne $script:presented) { return @{status='host-key-mismatch'} }
        $script:calls++
        if ($Change) { throw 'simulated-timeout' }
        return @{status='ok'; line=$Line}
    }
    $params = @{RepositoryPath='D:/Work/Repo';Project='ABC';Server='DEFAULT'}
    Assert-True ((Invoke-Workflow Resolve -RepositoryPath 'D:/Work/Repo').status -eq 'select-server') 'no automatic selection'
    Assert-True ((Invoke-Workflow Resolve -RepositoryPath 'D:/Work/Repo/Child').status -eq 'select-project') 'multiple projects'
    Assert-Blocked { Invoke-Workflow Read @params -Action Containers } 'read-approval-required'
    Assert-Blocked { Invoke-Workflow Fingerprint @params } 'read-approval-required'
    Assert-Blocked { Invoke-Workflow Read @params -ReadApproved -Action RestartService -Name nginx } 'unsupported-read'
    Assert-Blocked { Invoke-Workflow Execute @params -Action RestartService -Name nginx } 'confirmation-required'
    Assert-Blocked { Invoke-Workflow Read -RepositoryPath 'D:/Work/Repo' -Project XYZ -Server PROD -ReadApproved } 'project-not-registered'
    Assert-Blocked { Invoke-Workflow Register @params } 'confirmation-required'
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
    "PASS $count offline checks"
} finally {
    $tempRoot = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
    if ($fixture.Parent.FullName -eq $tempRoot -and $fixture.Name.StartsWith('server-workflow-')) {
        Remove-Item -LiteralPath $fixture.FullName -Recurse -Force
    }
}
