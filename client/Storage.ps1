function Get-JournalStatusLine {
    # Only emit size directives in configuration order, never the complete host configuration.
    return @'
set -e
journalctl --disk-usage
f=/etc/systemd/journald.conf.d/90-server-workflow.conf
if test -e "$f" || test -L "$f"; then echo dropin=present; else echo dropin=absent; fi
config=$(systemd-analyze --no-pager cat-config systemd/journald.conf)
printf '%s\n' "$config" | awk '/^[[:space:]]*\[/ { journal = ($0 ~ /^[[:space:]]*\[Journal\][[:space:]]*$/) }
journal && /^[[:space:]]*(SystemMaxUse|SystemKeepFree)[[:space:]]*=/ {
    gsub(/[[:space:]]/, "")
    if ($0 !~ /^(SystemMaxUse|SystemKeepFree)=([0-9]+([.][0-9]+)?[KMGTPE]?)?$/) exit 2
    print
}'
'@ -replace '\r', ''
}

function Get-JournalLimitLine([int]$JournalMiB) {
    # Exclusive creation only. Never edit the distribution config or overwrite a local override.
    return 'set -eC; d=/etc/systemd/journald.conf.d; test ! -L "$d"; mkdir -p -- "$d"; cd -P "$d"; ' +
        'test "$(pwd -P)" = "$d"; f=90-server-workflow.conf; test ! -e "$f"; test ! -L "$f"; ' +
        'printf ''[Journal]\nSystemMaxUse=' + $JournalMiB + 'M\n'' > "$f"'
}

function Get-DiskUsageLine([string]$Name) {
    $path = switch -CaseSensitive ($Name) {
        'Root'   { '/' }
        'Var'    { '/var' }
        'Log'    { '/var/log' }
        'Docker' { '/var/lib/docker' }
        'Opt'    { '/opt' }
        'Home'   { '/home' }
        default  { throw 'unsupported-disk-location' }
    }
    return "du -x -h --max-depth=1 -- $path"
}

function Get-BackupLine([string]$Docker, [string]$Name, [switch]$Delete, [string]$BackupFiles) {
    # Pin the physical working directory before examining or removing any entry.
    $directory = 'cd -P /var/opt/mssql/backups; test "$(pwd -P)" = /var/opt/mssql/backups; '
    $pattern = 'backup_[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}_[0-9]{4}\.[0-9]{2}\.[0-9]{2}_[0-9]{6}\.bak'
    if (!$Delete) {
        $list = 'find . -maxdepth 1 -regextype posix-extended -type f -regex "\./' + $pattern + '" -printf "%s %f\n"'
        return "$Docker exec $Name sh -ec '$directory$list'"
    }

    $files = $BackupFiles.Split(',')
    if ($files.Count -gt 100) { throw 'too-many-backups' }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($file in $files) {
        if ($file -cnotmatch "\A$pattern\z" -or !$seen.Add($file)) { throw 'invalid-backup-list' }
    }
    # Check every argument before the first unlink. No glob, recursion or force.
    $remove = 'for file in "$@"; do test -f "$file"; test ! -L "$file"; done; rm -- "$@"'
    return "$Docker exec $Name sh -ec '$directory$remove' sh " + ($files -join ' ')
}

function Get-SqlLimitsLine([string]$Docker, [string]$Name) {
    # Limit what leaves the container to two numeric settings. Never return raw config lines.
    $select = @'
BEGIN {
    env = ENVIRON["MSSQL_MEMORY_LIMIT_MB"]
    if (env != "" && env !~ /^[0-9]+$/) exit 2
    print "MSSQL_MEMORY_LIMIT_MB=" (env == "" ? "unset" : env)
}
/^[[:space:]]*\[/ { memory = (tolower($0) ~ /^[[:space:]]*\[memory\][[:space:]]*$/) }
memory && tolower($0) ~ /^[[:space:]]*memorylimitmb[[:space:]]*=/ {
    sub(/^[^=]*=[[:space:]]*/, "")
    sub(/[[:space:]]+$/, "")
    if (found || $0 !~ /^[0-9]+$/) exit 2
    found = 1
    limit = $0
}
END { print "memory.memorylimitmb=" (found ? limit : "unset") }
'@
    $script = 'f=/var/opt/mssql/mssql.conf; if test ! -e "$f"; then f=/dev/null; fi; exec awk "$1" "$f"'
    return "$Docker exec $Name sh -ec '$script' sh '$($select.Replace([string][char]13, ''))'"
}

function Get-SqlMemoryLine([string]$Docker, [string]$Name) {
    # Only the human-operated command can request a SQL session. The query has no user input.
    $query = "SET NOCOUNT ON; SELECT name, CONVERT(int,value), CONVERT(int,value_in_use) FROM sys.configurations WHERE name IN ('min server memory (MB)','max server memory (MB)') ORDER BY name;"
    $script = 'tool=/opt/mssql-tools18/bin/sqlcmd; if test ! -x "$tool"; then tool=/opt/mssql-tools/bin/sqlcmd; fi; ' +
        'test -x "$tool" || exit 127; IFS= read -r SQLCMDUSER; IFS= read -r SQLCMDPASSWORD; ' +
        'unset SQLCMDINI; export SQLCMDUSER SQLCMDPASSWORD; exec "$tool" -S localhost -d master -C -b -l 8 -t 10 -W -h -1 -s "|" -Q "$1"'
    return "$Docker exec -i $Name sh -ec '$script' sh `"$query`""
}

function Invoke-ManualSqlInput($Remote) {
    $login = Read-Host 'SQL login' -MaskInput
    $password = Read-Host 'SQL password' -MaskInput
    if (!$login -or !$password -or $login -match '[\r\n\x00]' -or $password -match '[\r\n\x00]') {
        throw 'invalid-sql-input'
    }
    return Invoke-RemoteInput $Remote @($login, $password)
}

function ConvertFrom-SqlMemoryOutput([string]$Text) {
    $values = @{}
    foreach ($line in ($Text.Trim() -split '\r?\n')) {
        if ($line -cnotmatch '\A(min|max) server memory \(MB\)\s*\|\s*([0-9]{1,10})\s*\|\s*([0-9]{1,10})\s*\z' -or
            $values.ContainsKey($Matches[1])) {
            return @{status='failed'; code='invalid-memory-output'}
        }
        $values[$Matches[1]] = @{configuredMB=[long]$Matches[2]; inUseMB=[long]$Matches[3]}
    }
    if ($values.Count -ne 2) { return @{status='failed'; code='invalid-memory-output'} }
    return @{status='ok'; memory=$values}
}
