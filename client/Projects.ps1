function Get-RepositoryRoot([string]$Path) {
    if (![IO.Path]::IsPathFullyQualified($Path) -or $Path -notmatch '\A[A-Za-z]:[\\/]') {
        throw 'absolute-local-repository-required'
    }
    return [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Path))
}

function Find-Registration($Entries, [string]$Root) {
    $best = $null
    $length = 0
    foreach ($entry in $Entries) {
        $base = Get-RepositoryRoot $entry.path
        $prefix = $base.TrimEnd('\') + '\'
        if ($Root -ine $base -and !$Root.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($base.Length -eq $length) { throw 'duplicate-registration' }
        if ($base.Length -gt $length) {
            $length = $base.Length
            $best = $entry
        }
    }
    return $best
}

function Assert-ProjectKey([string]$Key) {
    if ($Key -cnotmatch '\A[A-Z][A-Z0-9]{0,63}\z') { throw 'invalid-project-key' }
}

function Read-RegistryFile([string]$File) {
    if (!(Test-Path -LiteralPath $File -PathType Leaf)) { throw 'registry-missing' }
    $registry = Get-Content -Raw -Encoding UTF8 -LiteralPath $File | ConvertFrom-Json
    if ($registry.schemaVersion -ne 1 -or $registry.repositories -isnot [array]) { throw 'invalid-registry' }
    return $registry
}

function Get-JiraRegistry {
    $file = Join-Path $HOME '.codex/skills/jira-workflow/references/local-client.json'
    if ($env:CODEX_HOME) { $file = Join-Path $env:CODEX_HOME 'skills/jira-workflow/references/local-client.json' }
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw 'jira-location-missing' }
    $location = Get-Content -Raw -Encoding UTF8 -LiteralPath $file | ConvertFrom-Json
    $base = Get-RepositoryRoot $location.clientRepositoryPath
    foreach ($part in 'jira.ps1','modules/JiraApi.psm1','modules/JiraStorage.psm1','modules/JiraIssueChanges.psm1','modules/JiraOperations.psm1') {
        if (!(Test-Path -LiteralPath (Join-Path $base "client/$part") -PathType Leaf)) { throw 'jira-client-incomplete' }
    }
    return Read-RegistryFile (Join-Path $base 'config.json')
}

function Resolve-Registration($Jira, $Custom, [string]$Root) {
    $registered = Find-Registration $Jira.repositories $Root
    if ($registered) {
        $keys = @($registered.jiraProjectKeys)
        if (!$keys.Count) { throw 'invalid-jira-registration' }
        foreach ($key in $keys) {
            Assert-ProjectKey $key
            foreach ($item in $Custom.repositories) {
                if ($item.key -eq $key) { throw 'custom-jira-key-conflict' }
            }
        }
        return @{source='jira'; keys=$keys}
    }
    $local = Find-Registration $Custom.repositories $Root
    if (!$local) { return @{source='none'; keys=@()} }
    Assert-ProjectKey $local.key
    Assert-CustomKey $Jira $local.key
    return @{source='custom'; keys=@($local.key)}
}

function Assert-CustomKey($Jira, [string]$Key) {
    Assert-ProjectKey $Key
    foreach ($entry in $Jira.repositories) {
        if ($entry.jiraProjectKeys -contains $Key) { throw 'jira-key-reserved' }
    }
    foreach ($project in $Jira.jiraProjects) {
        if ($project.key -eq $Key) { throw 'jira-key-reserved' }
    }
}

function Update-ServerRegistry([string]$File, [scriptblock]$Update) {
    $lock = [IO.File]::Open("$File.lock", 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        $custom = Read-RegistryFile $File
        $result = & $Update $custom
        $temp = "$File.$([guid]::NewGuid()).tmp"
        [IO.File]::WriteAllText($temp, ($custom | ConvertTo-Json -Depth 8))
        [IO.File]::Move($temp, $File, $true)
        return $result
    } finally { $lock.Dispose() }
}

function Add-Registration($Jira, [string]$File, [string]$Root, [string]$Key) {
    Assert-CustomKey $Jira $Key
    if (!(Test-Path -LiteralPath $Root -PathType Container)) { throw 'repository-missing' }
    return Update-ServerRegistry $File {
        param($custom)
        if ((Resolve-Registration $Jira $custom $Root).source -ne 'none') { throw 'already-registered' }
        foreach ($item in $custom.repositories) {
            if ($item.key -eq $Key) { throw 'custom-key-in-use' }
        }
        $custom.repositories += @{path=$Root; key=$Key}
        return @{registered=$Key}
    }
}

function Assert-ServerProfile([string]$Id) {
    if ($Id -cnotmatch '\A[A-Z][A-Z0-9]{0,31}\z') { throw 'invalid-server-profile' }
}

function Get-ServerProfiles($Registry) {
    if (!$Registry.PSObject.Properties['serverProfiles']) { return }
    if ($Registry.serverProfiles -isnot [array]) { throw 'invalid-profile-registry' }
    $seen = @{}
    foreach ($id in $Registry.serverProfiles) {
        if ($id -isnot [string]) { throw 'invalid-profile-registry' }
        Assert-ServerProfile $id
        if ($seen.ContainsKey($id)) { throw 'duplicate-server-profile' }
        $seen[$id] = $true
    }
    return $Registry.serverProfiles
}

function Add-ServerProfile([string]$File, [string]$Id) {
    Assert-ServerProfile $Id
    return Update-ServerRegistry $File {
        param($custom)
        $profiles = @(Get-ServerProfiles $custom)
        if ($profiles -ccontains $Id) { throw 'profile-already-registered' }
        $custom | Add-Member -NotePropertyName serverProfiles -NotePropertyValue ($profiles + $Id) -Force
        return @{registeredProfile=$Id}
    }
}

function Get-SettingNames {
    $registry = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment')
    if (!$registry) { return }
    try { $registry.GetValueNames() } finally { $registry.Dispose() }
}

function Get-ServerOptions([string]$Key, [string[]]$Names) {
    Assert-ProjectKey $Key
    $aliases = @{}
    foreach ($name in $Names) {
        if ($name -match "\A${Key}(?:_([A-Z][A-Z0-9]{0,31}))?_SSH_(HOST|PORT|USER|PASSWORD|HOSTKEY)\z") {
            $aliasName = if ($Matches[1]) { $Matches[1].ToUpperInvariant() } else { 'DEFAULT' }
            if ($Matches[1] -and $aliasName -eq 'DEFAULT') { throw 'reserved-server-alias' }
            $aliases[$aliasName] = $true
        }
    }
    if (!$aliases.Count) { return 'DEFAULT' }
    $aliases.Keys | Sort-Object
}

function Get-Target([string]$Key, [string]$Server, [string[]]$Names) {
    Assert-ProjectKey $Key
    if ($Server -cnotmatch '\A[A-Z][A-Z0-9]{0,31}\z') { throw 'invalid-server' }
    $prefix = if ($Server -ceq 'DEFAULT') { $Key } else { $Key + '_' + $Server }
    return New-ServerTarget $Key $Server ($prefix + '_SSH_') $Names
}

function New-ServerTarget($Key, [string]$Server, [string]$Prefix, [string[]]$Names) {
    $missing = @(foreach ($field in 'HOST','PORT','USER','PASSWORD') {
        if ($Names -notcontains ($prefix + $field)) { $prefix + $field }
    })
    return @{project=$Key; server=$Server; prefix=$prefix; missing=$missing}
}
