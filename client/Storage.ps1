function Get-ContainerFileLogLine([string]$Docker, [string]$Name, [int]$Lines, [string]$LogDate, [string]$LogMatch, [int]$LogAfter) {
    $day = [datetime]::MinValue
    if ($LogDate -cnotmatch '\A[0-9]{8}\z' -or
        ![datetime]::TryParseExact($LogDate, 'yyyyMMdd', [cultureinfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None, [ref]$day)) { throw 'invalid-log-date' }
    if ($LogMatch -cnotmatch '\A[a-zA-Z0-9 .:_-]{0,80}\z') { throw 'invalid-log-match' }
    if ($LogAfter -lt 0 -or $LogAfter -gt 100 -or ($LogAfter -and !$LogMatch)) { throw 'invalid-log-context' }

    # Pin the physical directory. Only the daily Serilog file and numbered rolls are eligible.
    $script = @'
cd -P /app/Logs && test "$(pwd -P)" = /app/Logs || { echo log-directory-unavailable >&2; exit 1; }
day=$1; limit=$2; needle=$3; after=$4; program=$5
shift 5
for f in "log_$day.txt" "log_$day"_[0-9][0-9][0-9].txt; do
    if test -L "$f"; then echo unsafe-log-file >&2; exit 1; fi
    if ! test -e "$f"; then continue; fi
    if ! test -f "$f" || ! test -r "$f"; then echo unreadable-log-file >&2; exit 1; fi
    set -- "$@" "$f"
done
test "$#" -gt 0 || { echo log-file-not-found >&2; exit 1; }
exec awk -v limit="$limit" -v needle="$needle" -v after="$after" "$program" "$@"
'@
    $select = @'
BEGIN { needle = tolower(needle) }
needle == "" || index(tolower($0), needle) { through = NR + after }
NR <= through { rows[count % limit] = length($0) > 4096 ? substr($0, 1, 4096) " [truncated]" : $0; count++ }
END { for (i = count > limit ? count - limit : 0; i < count; i++) print rows[i % limit] }
'@
    return "$Docker exec $Name sh -ec '$script' sh $LogDate $Lines '$LogMatch' $LogAfter '$select'".Replace([string][char]13, '')
}

function Get-WpfReleaseStatusLine([string]$Docker, [string]$Name) {
    $script = @'
export LC_ALL=C
root=/app/WpfReleases
cd -P "$root" && test "$(pwd -P)" = "$root" && test -r . && test -x . || { echo directoryAccess=unavailable; exit 0; }
if test -w .; then echo directoryAccess=writable; else echo directoryAccess=read-only; fi
is_version() {
    case "$1" in ""|*[!0-9.]*) return 1;; esac
    printf "%s\n" "$1" | grep -Eq "^[0-9]{1,10}\.[0-9]{1,10}\.[0-9]{1,10}$"
}
file_state() {
    if test -L "$1"; then echo symlink
    elif ! test -e "$1"; then echo missing
    elif ! test -f "$1" || ! test -r "$1"; then echo unavailable
    elif ! test -s "$1"; then echo empty
    else echo readable; fi
}
count=0
for d in [0-9]*; do
    if is_version "$d" && ! test -L "$d" && test -d "$d"; then count=$((count+1)); fi
done
echo "versionDirectories=$count"
state=$(file_state current)
if test "$state" != readable; then echo "current=$state"; exit 0; fi
test "$(wc -c < current)" -le 64 || { echo current=invalid; exit 0; }
v=$(head -c 64 current)
is_version "$v" || { echo current=invalid; exit 0; }
echo "current=$v"
if test -L "$v" || ! test -d "$v" || ! test -x "$v"; then echo versionDirectory=unavailable; exit 0; fi
echo "manifest=$(file_state "$v/releases.stable.json")"
echo "stablePackage=$(file_state "$v/AquaByte.AutoOrder-$v-stable-full.nupkg")"
echo "package=$(file_state "$v/AquaByte.AutoOrder-$v-full.nupkg")"
echo "installer=$(file_state "$v/AutoOrder-Setup.exe")"
'@
    return "$Docker exec $Name sh -ec '$script'".Replace([string][char]13, '')
}

function Get-JournalStatusLine {
    # Only emit size directives in configuration order, never the complete host configuration.
    return @'
set -e
# journalctl may report success for just the files visible to this user.
for f in /var/log/journal /run/log/journal /var/log/journal/* /run/log/journal/* /var/log/journal/*/*.journal* /run/log/journal/*/*.journal*; do
    if test -e "$f" && { ! test -r "$f" || { test -d "$f" && ! test -x "$f"; }; }; then
        echo 'journal: permission denied' >&2
        exit 1
    fi
done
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
        'Containerd' { '/var/lib/containerd' }
        'VarOpt' { '/var/opt' }
        'Opt'    { '/opt' }
        'Home'   { '/home' }
        default  { throw 'unsupported-disk-location' }
    }
    return "du -x -h --max-depth=1 -- $path"
}

function Get-BackupLine([string]$Docker, [string]$Name, [switch]$Delete, [string]$BackupFiles) {
    # Pin the physical working directory before examining or removing any entry.
    $directory = 'cd -P /var/opt/mssql/backups; test "$(pwd -P)" = /var/opt/mssql/backups; '
    $pattern = 'backup_[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}_([0-9]{4}\.[0-9]{2}\.[0-9]{2}_[0-9]{6}|[0-9]{2}\.[0-9]{2}\.[0-9]{4}_[0-9]{9})\.bak'
    if (!$Delete) {
        $list = 'export TZ=UTC; find . -maxdepth 1 -regextype posix-extended -type f -regex "\./' + $pattern + '" -printf "%s %f %T+ %i\n"'
        return "$Docker exec $Name sh -ec '$directory$list'"
    }

    $files = $BackupFiles.Split(',')
    if ($BackupFiles.StartsWith('keep=', [StringComparison]::Ordinal)) {
        # A masked filename cannot be reconstructed. Pin each file by inode and size, including the retained copy.
        if ($files.Count -lt 2 -or $files.Count -gt 101) { throw 'invalid-backup-list' }
        $files[0] = $files[0].Substring(5)
        $inodes = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($ref in $files) {
            if ($ref -cnotmatch '\A([1-9][0-9]{0,19}):[1-9][0-9]{0,19}\z' -or !$inodes.Add($Matches[1])) {
                throw 'invalid-backup-list'
            }
        }
        $lookup = 'find . -maxdepth 1 -regextype posix-extended -type f -links 1 -regex "\./' + $pattern +
            '" -inum "${ref%:*}" -size "${ref#*:}c" -printf "%f"'
        $remove = 'keep=""; for ref in "$@"; do shift; file=$(' + $lookup +
            '); test -f "$file"; test ! -L "$file"; if test -z "$keep"; then keep=$file; else ' +
            'test "$keep" -nt "$file"; set -- "$@" "$file"; fi; done; test -s "$keep"; test ! -L "$keep"; rm -- "$@"'
        return "$Docker exec $Name sh -ec '$directory$remove' sh " + ($files -join ' ')
    }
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
