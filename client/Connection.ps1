function Import-SshTransport {
    if ('ServerWorkflow.Pin' -as [type]) { return }
    $cache = if ($env:NUGET_PACKAGES) { $env:NUGET_PACKAGES } else { Join-Path $HOME '.nuget/packages' }
    $assemblies = @(
        'microsoft.extensions.dependencyinjection.abstractions/8.0.2/lib/net8.0/Microsoft.Extensions.DependencyInjection.Abstractions.dll'
        'microsoft.extensions.logging.abstractions/8.0.3/lib/net8.0/Microsoft.Extensions.Logging.Abstractions.dll'
        'bouncycastle.cryptography/2.7.0/lib/net6.0/BouncyCastle.Cryptography.dll'
        'ssh.net/2026.0.0/lib/net8.0/Renci.SshNet.dll'
    )
    foreach ($assembly in $assemblies) {
        $path = Join-Path $cache $assembly
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw 'ssh-dependency-missing' }
        [void][Reflection.Assembly]::LoadFrom($path)
    }
    # SSH.NET dispatches the event on a transport thread without a PowerShell runspace.
    # PowerShell runs on a newer .NET runtime than the net8.0 SSH.NET binary.
    Add-Type -ReferencedAssemblies $path -CompilerOptions '/nowarn:1701' -TypeDefinition @'
namespace ServerWorkflow {
    /// <summary>Проверяет ключ сервера до передачи учётных данных.</summary>
    public sealed class Pin {
        private readonly string expected;
        public string Seen { get; private set; }
        public bool Rejected { get; private set; }
        public Pin(string expected) { this.expected = expected; }
        public bool Verify(string fingerprint) {
            Seen = "SHA256:" + fingerprint;
            Rejected |= Seen != expected;
            return !Rejected;
        }
        public void Attach(Renci.SshNet.SshClient client) {
            client.HostKeyReceived += (_, args) => {
                args.CanTrust = false;
                args.CanTrust = Verify(args.FingerPrintSHA256);
            };
        }
    }
}
'@
}

function Get-PinnedFingerprint([string]$Path, [string]$Configured) {
    if ($Configured -and $Configured -cnotmatch '\ASHA256:[A-Za-z0-9+/]{43}\z') { throw 'invalid-hostkey' }
    if (![IO.File]::Exists($Path)) { return $Configured }
    $stored = [IO.File]::ReadAllText($Path)
    if ($stored -cnotmatch '\ASHA256:[A-Za-z0-9+/]{43}\z') { throw 'invalid-stored-hostkey' }
    if ($Configured -and $Configured -cne $stored) { throw 'host-key-mismatch' }
    return $stored
}

function Save-FirstFingerprint([string]$Path, [string]$Fingerprint) {
    if ($Fingerprint -cnotmatch '\ASHA256:[A-Za-z0-9+/]{43}\z') { throw 'invalid-hostkey' }
    if ([IO.File]::Exists($Path)) {
        [void](Get-PinnedFingerprint $Path $Fingerprint)
        return
    }
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    try {
        $file = [IO.File]::Open($Path, 'CreateNew', 'Write', 'None')
        try { $file.Write([Text.Encoding]::ASCII.GetBytes($Fingerprint)) }
        finally { $file.Dispose() }
    } catch [IO.IOException] {
        if (![IO.File]::Exists($Path)) { throw }
        # A concurrent first connection can only have pinned the same key.
        [void](Get-PinnedFingerprint $Path $Fingerprint)
    }
}

function Get-ConnectionSettings($Target, [switch]$Probe) {
    $values = @{}
    foreach ($field in 'HOST','PORT','USER','PASSWORD') {
        if ($Probe -and $field -eq 'PASSWORD') { continue }
        $value = [Environment]::GetEnvironmentVariable($Target.prefix + $field, 'User')
        if ([string]::IsNullOrWhiteSpace($value)) { throw "missing-$field" }
        $values[$field] = $value
    }
    if ($values.PORT -notmatch '\A[0-9]{1,5}\z' -or [int]$values.PORT -lt 1 -or [int]$values.PORT -gt 65535) { throw 'invalid-port' }
    $values.PinPath = Join-Path (Split-Path $PSScriptRoot -Parent) ('data/hostkeys/' + $Target.prefix + 'HOSTKEY')
    $configured = [Environment]::GetEnvironmentVariable($Target.prefix + 'HOSTKEY', 'User')
    $values.HOSTKEY = Get-PinnedFingerprint $values.PinPath $configured
    return $values
}

function Invoke-PinnedTransport($Settings, [string]$Line, [switch]$Probe, [switch]$Change, [string]$ExpectedFingerprint, [switch]$ManualSql, $SqlRead,
                                [hashtable]$SudoRead, [switch]$WithPassword, [hashtable]$Cleanup) {
    if ($Cleanup -and (!$Change -or $Probe -or $ManualSql -or $SqlRead -or $SudoRead -or $WithPassword)) {
        throw 'unsupported-sudo-cleanup'
    }
    if ($SudoRead -or $WithPassword) {
        if ($Line -or $Probe -or $Change -or $ManualSql -or $SqlRead -or !$SudoRead) { throw 'unsupported-sudo-command' }
    }
    if ($Probe -or !$Settings.HOSTKEY) {
        # The probe always rejects the handshake before password authentication.
        $seen = Invoke-ServerTransport $Settings '' -Probe
        if ($seen.status -cne 'unverified') { return $seen }
        if (($Settings.HOSTKEY -and $seen.fingerprint -cne $Settings.HOSTKEY) -or
            ($ExpectedFingerprint -and $seen.fingerprint -cne $ExpectedFingerprint)) {
            return @{status='host-key-mismatch'}
        }
        $Settings.HOSTKEY = $seen.fingerprint
    }
    Save-FirstFingerprint $Settings.PinPath $Settings.HOSTKEY
    if ($Probe) { return @{status='pinned'; fingerprint=$Settings.HOSTKEY} }
    if ($Cleanup) { return Invoke-ServerTransport $Settings $Line -Change -Cleanup $Cleanup }
    if ($SudoRead) { return Invoke-ServerTransport $Settings -SudoRead $SudoRead -WithPassword:$WithPassword }
    if ($SqlRead) { return Invoke-ServerTransport $Settings $Line -SqlRead $SqlRead }
    return Invoke-ServerTransport $Settings $Line -Change:$Change -ManualSql:$ManualSql
}

function Protect-Output([string]$Text, $Settings) {
    foreach ($field in 'PASSWORD','HOST','USER','PORT') {
        $value = $Settings[$field]
        if (![string]::IsNullOrEmpty($value)) {
            $Text = $Text.Replace($value, '[hidden]', [StringComparison]::OrdinalIgnoreCase)
        }
    }
    return $Text -replace '[\x00-\x08\x0B-\x1F\x7F]', ''
}

function New-TransportClient($Settings, [switch]$Probe) {
    $password = if ($Probe) { '' } else { $Settings.PASSWORD }
    return [Renci.SshNet.SshClient]::new($Settings.HOST, [int]$Settings.PORT, $Settings.USER, $password)
}

function Get-SudoFailure([string]$Text) {
    switch -Regex ($Text) {
        '(?m)^sudo: (a )?password is required\s*$' { return 'sudo-password-required' }
        'sudo:.*(incorrect password|authentication failure)|sorry, try again' { return 'sudo-auth-failed' }
        'sudo:.*(terminal is required|no tty|must have a tty)' { return 'sudo-terminal-required' }
        'not in the sudoers|not allowed to execute|may not run sudo|sudo:.*(denied|not allowed)' { return 'sudo-denied' }
        'sudo: (command )?not found' { return 'sudo-missing' }
    }
}

function Get-DockerFailure([string]$Text) {
    # Never include raw daemon output, socket paths or SSH parameters in error reports.
    $sudo = Get-SudoFailure $Text
    if ($sudo) { return $sudo }
    switch -Regex ($Text) {
        '(permission denied|access is denied).*?(docker (daemon )?socket|docker (daemon )?api|docker\.sock)|docker\.sock.*permission denied' { return 'docker-socket-permission-denied' }
        'no such (container|object)' { return 'container-not-found' }
        '(?m)^(log-directory-unavailable|unsafe-log-file|unreadable-log-file|log-file-not-found)\r?$' { return $Matches[1] }
        'client version .*too (old|new)|minimum supported api version' { return 'docker-api-version' }
        'logging driver does not support reading' { return 'docker-logs-unsupported' }
        'docker\.sock.*no such file or directory' { return 'docker-socket-missing' }
        'connection refused|cannot connect to the docker daemon' { return 'docker-daemon-unavailable' }
        'authorization denied|not authorized' { return 'docker-authorization-denied' }
        'docker: (command )?not found' { return 'docker-cli-missing' }
        'unknown flag|unknown shorthand flag' { return 'docker-invalid-flag' }
        'permission denied' { return 'permission-denied' }
        default { return 'docker-error' }
    }
}

function Test-PartialJournalRead([string]$Line, [string]$ErrorText) {
    return $Line -cmatch '^(?:sudo -n -- |/usr/bin/sudo -k -S -p '' -- )?journalctl --no-pager ' -and
        $ErrorText -match 'not seeing messages from other users and the system|insufficient permissions'
}

function Get-HostReadFailure([string]$Text) {
    $sudo = Get-SudoFailure $Text
    if ($sudo) { return $sudo }
    if ($Text -match 'permission denied|access denied|insufficient permissions|operation not permitted') {
        return 'permission-denied'
    }
    return 'command-failed'
}

function Invoke-SudoInput($Remote, [string]$Password) {
    if (!$Password -or $Password -match '[\r\n\x00]') { throw 'unsupported-sudo-password' }
    return Invoke-RemoteInput $Remote @($Password)
}

function Invoke-RemoteInput($Remote, [string[]]$Fields) {
    $running = $Remote.ExecuteAsync([Threading.CancellationToken]::None)
    $stream = $Remote.CreateInputStream()
    try {
        foreach ($field in $Fields) {
            $bytes = [Text.Encoding]::UTF8.GetBytes($field + [char]10)
            try { $stream.Write($bytes, 0, $bytes.Length) }
            finally { [Array]::Clear($bytes, 0, $bytes.Length) }
        }
    } finally { $stream.Dispose() }
    [void]$running.GetAwaiter().GetResult()
    return $Remote.Result
}

function Invoke-ServerTransport($Settings, [string]$Line, [switch]$Probe, [switch]$Change, [switch]$ManualSql, $SqlRead,
                                [hashtable]$SudoRead, [switch]$WithPassword, [hashtable]$Cleanup) {
    if ($Cleanup) {
        if (!$Change -or $Probe -or $ManualSql -or $SqlRead -or $SudoRead -or $WithPassword -or
            ![string]::Equals($Line, (Get-SudoCleanupLine @Cleanup), [StringComparison]::Ordinal)) {
            throw 'unsupported-sudo-cleanup'
        }
    } elseif ($Line -match '^\s*(/usr/bin/)?sudo\b') { throw 'unsupported-sudo-command' }
    if ($SudoRead -or $WithPassword) {
        if ($Line -or $Probe -or $Change -or $ManualSql -or $SqlRead -or !$SudoRead) { throw 'unsupported-sudo-command' }
        $Line = Get-SudoReadLine $SudoRead -WithPassword:$WithPassword
    }
    Import-SshTransport
    $expected = if ($Probe) { '' } else { $Settings.HOSTKEY }
    $pin = [ServerWorkflow.Pin]::new($expected)
    $client = New-TransportClient $Settings -Probe:$Probe
    $sent = $false
    try {
        $client.ConnectionInfo.Timeout = [TimeSpan]::FromSeconds(12)
        $pin.Attach($client)
        $client.Connect()
        if ($Probe -or !$pin.Seen -or $pin.Rejected) { throw 'unverified-host' }
        $remote = $client.CreateCommand($Line)
        try {
            $remote.CommandTimeout = [TimeSpan]::FromSeconds(45)
            $sent = $true
            if ($SqlRead -and $SqlRead.mode -cne 'containers') {
                $output = Invoke-RemoteInput $remote @($SqlRead.user, $SqlRead.password, $SqlRead.database, $SqlRead.batch)
            } elseif ($ManualSql) {
                if ($Change -or $Probe -or $env:CODEX_THREAD_ID -or [Console]::IsInputRedirected) { throw 'interactive-only' }
                $output = Invoke-ManualSqlInput $remote
            } elseif ($WithPassword -or $Cleanup) {
                $output = Invoke-SudoInput $remote $Settings.PASSWORD
            } else {
                $output = $remote.Execute()
            }
            if ($null -eq $remote.ExitStatus) { throw 'unknown-exit-status' }
            if ($remote.ExitStatus -eq 0 -and !$Change -and !$SqlRead -and !$ManualSql -and
                (Test-PartialJournalRead $Line $remote.Error)) {
                return @{status='failed'; code='permission-denied'}
            }
            if ($remote.ExitStatus -ne 0) {
                if ($SqlRead -and $SqlRead.mode -cne 'containers') { return Get-SqlReadFailure $remote.ExitStatus $remote.Error }
                $failure = @{status='failed'; exitCode=$remote.ExitStatus}
                if ($ManualSql) {
                    $failure.code = if ($remote.ExitStatus -eq 127) { 'sqlcmd-missing' } else { 'sql-memory-failed' }
                    return $failure
                }
                if ($Line -cmatch "^(?:sudo -n -- |/usr/bin/sudo -k -S -p '' -- )?docker --host ") {
                    $failure.code = Get-DockerFailure ($remote.Error + "`n" + $output)
                } elseif (!$Change) {
                    $failure.code = Get-HostReadFailure $remote.Error
                }
                return $failure
            }
            if ($Change) { return @{status='completed'} }
            if ($ManualSql) { return ConvertFrom-SqlMemoryOutput $output }
            # Разбираем служебные записи до маскирования, иначе номер порта может изменить ID или hex имени.
            if ($SqlRead -and $SqlRead.mode -cne 'query') {
                try { return ConvertFrom-SqlInventory $SqlRead.mode $output }
                catch { return @{status='failed'; code='invalid-sql-inventory'} }
            }
            if ($SqlRead) { $output = Protect-Output $output $SqlRead }
            $output = Protect-Output $output $Settings
            $limit = 32768
            return @{status='ok'; truncated=($output.Length -gt $limit); output=$output.Substring(0,[Math]::Min($limit,$output.Length))}
        } finally { $remote.Dispose() }
    } catch {
        if ($sent -and $Change) { return @{status='unknown'} }
        if ($Probe -and $pin.Seen) { return @{status='unverified'; fingerprint=$pin.Seen} }
        if ($pin.Rejected) { return @{status='host-key-mismatch'} }
        return @{status='ssh-failed'}
    } finally { $client.Dispose() }
}
