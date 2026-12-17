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

function Invoke-PinnedTransport($Settings, [string]$Line, [switch]$Probe, [switch]$Change, [string]$ExpectedFingerprint) {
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
    return Invoke-ServerTransport $Settings $Line -Change:$Change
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

function Invoke-ServerTransport($Settings, [string]$Line, [switch]$Probe, [switch]$Change) {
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
            $output = $remote.Execute()
            if ($null -eq $remote.ExitStatus) { throw 'unknown-exit-status' }
            if ($remote.ExitStatus -ne 0) { return @{status='failed'; exitCode=$remote.ExitStatus} }
            if ($Change) { return @{status='completed'} }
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
