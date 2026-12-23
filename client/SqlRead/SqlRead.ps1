function Get-SqlIdentity($Target) {
    $id = if ($Target.project) { $Target.project + '_' + $Target.server } else { 'SERVER_PROFILE_' + $Target.server }
    return @{login=('codex_ro_' + $id); prefix=($id + '_SQL_')}
}

function Get-SqlSetup($Target) {
    $identity = Get-SqlIdentity $Target
    $login = $identity.login
    # Маркер пароля заменяет только администратор в редакторе SQL.
    $sql = @"
USE [master];
SET XACT_ABORT ON;
BEGIN TRANSACTION;
CREATE LOGIN [$login] WITH PASSWORD = <QUOTED_PASSWORD>, CHECK_POLICY = ON, DEFAULT_DATABASE = [master];
GRANT VIEW ANY DATABASE, CONNECT ANY DATABASE, SELECT ALL USER SECURABLES TO [$login];
COMMIT;
"@
    return @{
        status='setup'; login=$login
        userVariable=($identity.prefix + 'USER'); passwordVariable=($identity.prefix + 'PASSWORD')
        setupSql=$sql
    }
}

function Get-SqlSetting([string]$Name) {
    return [Environment]::GetEnvironmentVariable($Name, 'User')
}

function Get-SqlCredentials($Target) {
    $values = @{}
    $missing = @(foreach ($field in 'USER','PASSWORD') {
        $name = $Target.prefix + $field
        $value = Get-SqlSetting $name
        if ([string]::IsNullOrWhiteSpace($value)) { $name }
        else { $values[$field] = $value }
    })
    if ($missing.Count) { return @{status='missing-settings'; missing=$missing} }
    if (!$Target.login.Equals($values.USER, [StringComparison]::Ordinal)) { throw 'sql-reader-login-required' }
    if ($values.PASSWORD -match '[\r\n\x00]' -or $values.PASSWORD.Length -gt 128) { throw 'invalid-sql-password' }
    return $values
}

function Import-ReadQuery {
    if ('ServerWorkflow.ReadQuery' -as [type]) { return }
    $cache = if ($env:NUGET_PACKAGES) { $env:NUGET_PACKAGES } else { Join-Path $HOME '.nuget/packages' }
    $path = Join-Path $cache 'microsoft.sqlserver.transactsql.scriptdom/180.154.0/lib/net8.0/Microsoft.SqlServer.TransactSql.ScriptDom.dll'
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw 'sql-parser-missing' }
    [void][Reflection.Assembly]::LoadFrom($path)
    Add-Type -Path "$PSScriptRoot/ReadQuery.cs" -ReferencedAssemblies $path -CompilerOptions '/nowarn:1701'
}

function New-SqlBatch([string]$Login, [string]$Database, [string]$Query, [switch]$ListOnly) {
    $loginHex = [Convert]::ToHexString([Text.Encoding]::Unicode.GetBytes($Login))
    $databaseHex = [Convert]::ToHexString([Text.Encoding]::Unicode.GetBytes($Database))
    $guard = @"
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
SET LOCK_TIMEOUT 5000;
IF CONVERT(varbinary(256), ORIGINAL_LOGIN()) <> 0x$loginHex
    THROW 51000, 'Invalid reader permissions [login-mismatch]', 1;
IF CONVERT(varbinary(256), DB_NAME()) <> 0x$databaseHex
    THROW 51000, 'Invalid reader permissions [database-mismatch]', 1;
IF ISNULL(IS_SRVROLEMEMBER('sysadmin'), 1) <> 0
    THROW 51000, 'Invalid reader permissions [sysadmin]', 1;
IF EXISTS (SELECT 1 FROM sys.server_role_members WHERE member_principal_id = SUSER_ID())
    THROW 51000, 'Invalid reader permissions [server-role]', 1;
IF ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, 'SELECT ALL USER SECURABLES'), 0) <> 1
    THROW 51000, 'Invalid reader permissions [missing-select-all]', 1;
IF ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, 'CONNECT ANY DATABASE'), 0) <> 1
    THROW 51000, 'Invalid reader permissions [missing-connect-any]', 1;
DECLARE @denial nvarchar(2048);
SELECT TOP (1) @denial = N'Invalid reader permissions [server-permission] [' + permission_name + N']'
FROM sys.fn_my_permissions(NULL, 'SERVER')
WHERE permission_name NOT IN ('CONNECT SQL','VIEW ANY DATABASE','CONNECT ANY DATABASE','SELECT ALL USER SECURABLES')
ORDER BY permission_name;
IF @denial IS NOT NULL
    THROW 51000, @denial, 1;
"@
    if ($ListOnly) {
        # Только фиксированный запрос к master. Имена передаются без разделителей и управляющих символов.
        return @"
$guard
SELECT 'DB:' + CONVERT(varchar(512), CONVERT(varbinary(256), name), 2)
FROM sys.databases
WHERE database_id > 4 AND state = 0 AND HAS_DBACCESS(name) = 1
ORDER BY name;
SELECT 'END';
GO
"@
    }

    $hex = [Convert]::ToHexString([Text.Encoding]::Unicode.GetBytes($Query))
    # Keep sqlcmd input lines short. Decode only after joining all UTF-16 bytes.
    $chunkSize = 2048
    $chunks = for ($offset = 0; $offset -lt $hex.Length; $offset += $chunkSize) {
        $length = [Math]::Min($chunkSize, $hex.Length - $offset)
        "SET @queryBytes = @queryBytes + 0x$($hex.Substring($offset, $length));"
    }
    return @"
$guard
IF DB_ID() <= 4
    THROW 51000, 'Invalid reader permissions [system-database]', 1;
IF USER_NAME() = 'dbo'
    THROW 51000, 'Invalid reader permissions [database-owner]', 1;
DECLARE @readerId int = (SELECT principal_id FROM sys.database_principals
                         WHERE sid = SUSER_SID() AND type = 'S');
IF USER_ID() IS NULL OR SUSER_SID() IS NULL
    THROW 51000, 'Invalid reader permissions [database-principal]', 1;
IF @readerId IS NOT NULL AND @readerId <> USER_ID()
    THROW 51000, 'Invalid reader permissions [database-principal]', 1;
IF @readerId IS NULL AND NOT EXISTS
    (SELECT 1 FROM sys.database_principals WHERE principal_id = USER_ID() AND type = 'R' AND name = N'public')
    THROW 51000, 'Invalid reader permissions [database-principal]', 1;
IF EXISTS (SELECT 1 FROM sys.database_role_members
           WHERE member_principal_id = @readerId
             AND USER_NAME(role_principal_id) NOT IN ('db_datareader','db_denydatawriter'))
    THROW 51000, 'Invalid reader permissions [database-role]', 1;
SELECT TOP (1) @denial = N'Invalid reader permissions [database-grant] [' + permission_name + N']'
FROM sys.database_permissions
WHERE grantee_principal_id = @readerId AND state IN ('G','W')
  AND permission_name NOT IN ('CONNECT','SELECT')
  AND NOT (state = 'G' AND class_desc = 'DATABASE' AND permission_name IN
           ('VIEW ANY COLUMN ENCRYPTION KEY DEFINITION','VIEW ANY COLUMN MASTER KEY DEFINITION'))
ORDER BY permission_name;
IF @denial IS NOT NULL
    THROW 51000, @denial, 1;
SELECT TOP (1) @denial = N'Invalid reader permissions [database-permission] [' + permission_name + N']'
FROM sys.fn_my_permissions(NULL, 'DATABASE')
WHERE permission_name IN ('CONTROL','ALTER','EXECUTE','INSERT','UPDATE','DELETE','CREATE TABLE','ALTER ANY ROLE')
ORDER BY permission_name;
IF @denial IS NOT NULL
    THROW 51000, @denial, 1;
SET ROWCOUNT 500;
DECLARE @queryBytes varbinary(max) = 0x;
$($chunks -join "`n")
IF DATALENGTH(@queryBytes) <> $($Query.Length * 2)
    THROW 51000, 'Invalid query length', 1;
DECLARE @query nvarchar(max) = CONVERT(nvarchar(max), @queryBytes);
EXEC sys.sp_executesql @query;
GO
"@
}

function Get-SqlReadLine([string]$ContainerId, [switch]$ListOnly) {
    if ($ContainerId -cnotmatch '\A[0-9a-f]{64}\z') { throw 'invalid-sql-container' }
    $format = if ($ListOnly) { '-h -1 -W' } else { '-y 256 -Y 256 -s "|"' }
    $script = 'tool=/opt/mssql-tools18/bin/sqlcmd; if test ! -x "$tool"; then tool=/opt/mssql-tools/bin/sqlcmd; fi; ' +
        'test -x "$tool" || exit 127; IFS= read -r SQLCMDUSER; IFS= read -r SQLCMDPASSWORD; IFS= read -r db; ' +
        'unset SQLCMDINI; export SQLCMDUSER SQLCMDPASSWORD; ' +
        'exec "$tool" -S localhost -d "$db" -C -I -x -b -r1 -l 8 -t 15 -w 65535 ' + $format
    return "docker --host unix:///var/run/docker.sock exec -i $ContainerId sh -ec '$script'"
}

function Get-SqlReadFailure([int]$ExitCode, [string]$ErrorText) {
    # Сообщения sqlcmd могут включать данные запроса и имя пользователя.
    $failure = @{status='failed'; exitCode=$ExitCode; code='sql-read-failed'}
    if ($ExitCode -eq 127) {
        $failure.code = 'sqlcmd-missing'
        return $failure
    }
    if ($ErrorText -cnotmatch 'Invalid reader permissions') { return $failure }
    $failure.code = 'sql-reader-permissions'
    if ($ErrorText -cnotmatch 'Invalid reader permissions \[([a-z-]+)\](?: \[([A-Z ]+)\])?') { return $failure }

    # В JSON попадают только известные метки, без имён объектов, ролей и учётных записей.
    $reason = $Matches[1]
    if ($reason -cin @('login-mismatch','database-mismatch','sysadmin','server-role','missing-select-all',
        'missing-connect-any','server-permission','system-database','database-owner','database-principal','database-role',
        'database-grant','database-permission')) {
        $failure.reason = $reason
    }
    if ($reason -cin 'server-permission','database-grant','database-permission' -and
        $Matches[2] -cin @('CONTROL','ALTER','EXECUTE','INSERT','UPDATE','DELETE','CREATE TABLE','ALTER ANY ROLE',
        'CONTROL SERVER','ALTER ANY LOGIN','VIEW SERVER STATE','VIEW DATABASE STATE','VIEW DEFINITION',
        'VIEW ANY DEFINITION','VIEW ANY COLUMN ENCRYPTION KEY DEFINITION','VIEW ANY COLUMN MASTER KEY DEFINITION')) {
        $failure.permission = $Matches[2]
    }
    return $failure
}

function ConvertFrom-SqlInventory([string]$Mode, [string]$Text) {
    $items = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    $complete = $false
    $decoder = [Text.UnicodeEncoding]::new($false, $false, $true)
    foreach ($row in ($Text -split '\r?\n')) {
        if (!$row) { continue }
        if ($Mode -ceq 'containers') {
            if ($row -cnotmatch '\A([0-9a-f]{64})\|([a-zA-Z0-9][a-zA-Z0-9_.-]*)\|([^|]+)\z') {
                throw 'invalid-container-list'
            }
            $id, $name, $image = $Matches[1], $Matches[2], $Matches[3]
            if ($image -cmatch '\Amcr\.microsoft\.com/mssql/server(?::[\w.-]+)?(?:@sha256:[a-f0-9]{64})?\z') {
                $items.Add($name, $id)
            }
        } elseif ($Mode -ceq 'databases') {
            $record = ($row -replace '^(?:[0-9]+> )+', '').Trim()
            if (!$record) { continue }
            if ($complete) { throw 'invalid-database-list' }
            if ($record -ceq 'END') { $complete = $true; continue }
            if ($record -cnotmatch '\ADB:((?:[0-9A-F]{4}){1,128})\z') { throw 'invalid-database-list' }
            $name = $decoder.GetString([Convert]::FromHexString($Matches[1]))
            if ([string]::IsNullOrWhiteSpace($name) -or $name -match '[\p{Cc}]' -or
                $name -in 'master','tempdb','model','msdb') { throw 'invalid-database-list' }
            $items.Add($name, $name)
        } else { throw 'invalid-sql-inventory' }
    }
    if ($Mode -ceq 'databases' -and !$complete) { throw 'incomplete-database-list' }
    return @{status='ok'; items=$items}
}

function Invoke-SqlRead($Target, [string]$Container, [string]$Database, [string]$Query, [switch]$ListOnly) {
    $identity = Get-SqlIdentity $Target
    $credentials = Get-SqlCredentials $identity
    if ($credentials.ContainsKey('missing')) { return $credentials }
    if ($Target.missing.Count) { return @{status='missing-settings'; missing=$Target.missing} }
    if (!$ListOnly) {
        Import-ReadQuery
        if (![ServerWorkflow.ReadQuery]::IsAllowed($Query)) { throw 'unsupported-sql-query' }
    }

    $settings = Get-ConnectionSettings $Target
    $list = "docker --host unix:///var/run/docker.sock ps --no-trunc --filter status=running --format '{{.ID}}|{{.Names}}|{{.Image}}'"
    $instances = Invoke-PinnedTransport $settings $list -SqlRead @{mode='containers'}
    if ($instances.status -cne 'ok') { return $instances }
    # Имена Keys и Count в словаре PowerShell скрывают одноимённые свойства.
    $containers = @($instances.items.PSBase.Keys)
    if (!$containers.Count) { throw 'no-sql-containers' }
    if (!$Container) {
        if ($containers.Count -gt 1) {
            return @{status='select-container'; containers=@($containers | Sort-Object)}
        }
        $Container = $containers[0]
    }
    if (!$instances.items.ContainsKey($Container)) { throw 'sql-container-unavailable' }
    $id = $instances.items[$Container]

    $catalog = $credentials.Clone()
    $catalog.mode = 'databases'
    $catalog.database = 'master'
    $catalog.batch = New-SqlBatch $identity.login 'master' -ListOnly
    $databases = Invoke-PinnedTransport $settings (Get-SqlReadLine $id -ListOnly) -SqlRead $catalog
    if ($databases.status -cne 'ok') { return $databases }
    $names = @($databases.items.PSBase.Keys)
    if (!$names.Count) { throw 'no-sql-databases' }
    if ($ListOnly -or (!$Database -and $names.Count -gt 1)) {
        $status = if ($ListOnly) { 'ok' } else { 'select-database' }
        return @{status=$status; container=$Container; databases=@($names | Sort-Object)}
    }
    if (!$Database) { $Database = $names[0] }
    if (!$databases.items.ContainsKey($Database)) { throw 'sql-database-unavailable' }

    $credentials.mode = 'query'
    $credentials.database = $Database
    $credentials.batch = New-SqlBatch $identity.login $Database $Query
    $result = Invoke-PinnedTransport $settings (Get-SqlReadLine $id) -SqlRead $credentials
    $result.container = $Container
    $result.database = $Database
    return $result
}
