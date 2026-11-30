#requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$CheckOnly,
    [switch]$NoPublicProxy
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$repository = 'qhuwa/sunbringer-calculator'
$api = "https://api.github.com/repos/$repository"
$remote = "https://github.com/$repository.git"
$curl = (Get-Command curl.exe -CommandType Application | Select-Object -First 1).Source
$curlOptions = @('--disable', '--silent', '--fail', '--proto', '=https',
    '--user-agent', 'SunbringerCalculator-Updater')
$proxyLists = @(
    'https://cdn.jsdelivr.net/gh/proxyscrape/free-proxy-list@main/proxies/protocols/https/data.json',
    'https://cdn.jsdelivr.net/gh/proxyscrape/free-proxy-list@main/proxies/protocols/socks5/data.txt',
    'https://cdn.jsdelivr.net/gh/proxifly/free-proxy-list@main/proxies/protocols/http/data.txt',
    'https://raw.githubusercontent.com/proxyscrape/free-proxy-list/main/proxies/protocols/https/data.txt'
)
$transport = @{ Proxy = $null; Candidates = $null }

function Test-PublicProxyAddress($Address) {
    $octets = $Address.Split('.') | ForEach-Object { [int]$_ }
    $a, $b, $c = $octets
    if (($octets | Where-Object { $_ -gt 255 }) -or $a -in @(0, 10, 127) -or $a -ge 224) {
        return $false
    }
    return -not (($a -eq 100 -and $b -ge 64 -and $b -le 127) -or
        ($a -eq 169 -and $b -eq 254) -or ($a -eq 172 -and $b -ge 16 -and $b -le 31) -or
        ($a -eq 192 -and ($b -in @(0, 168) -or ($b -eq 88 -and $c -eq 99))) -or
        ($a -eq 198 -and ($b -in @(18, 19) -or ($b -eq 51 -and $c -eq 100))) -or
        ($a -eq 203 -and $b -eq 0 -and $c -eq 113))
}

function Get-ProxyCandidates {
    $seen = @{}
    foreach ($url in $proxyLists) {
        $lines = & $curl @curlOptions --connect-timeout 4 --max-time 7 --max-filesize 1048576 $url
        if ($LASTEXITCODE -ne 0) { continue }
        if ($url.EndsWith('/data.json')) {
            try { $records = ($lines -join [Environment]::NewLine) | ConvertFrom-Json } catch { continue }
            $lines = $records | Where-Object { $_.protocol -eq 'http' -and $_.ssl -eq $true } |
                Sort-Object @{ Expression = 'uptime_percent'; Descending = $true }, latency_ms |
                ForEach-Object { 'http://{0}:{1}' -f $_.ip, $_.port }
        }
        $added = 0
        foreach ($line in $lines) {
            if ($line -cmatch '^(?:http|socks5)://((?:[1-9]\d{0,2}|0)(?:\.(?:[1-9]\d{0,2}|0)){3}):([1-9]\d{0,4})$' -and
                [int]$Matches[2] -le 65535 -and (Test-PublicProxyAddress $Matches[1]) -and !$seen[$line]) {
                $seen[$line] = $true
                $line -replace '^socks5:', 'socks5h:'
                if (++$added -eq 24) { break }
            }
        }
    }
}

function Get-GitHubFileThroughProxy([string]$Url, [string]$OutputPath, [string]$Accept) {
    if ($null -eq $transport.Candidates) {
        Write-Host 'GitHub connection failed. Checking public proxy candidates...'
        $transport.Candidates = @(Get-ProxyCandidates)
    }
    for ($offset = 0; $offset -lt $transport.Candidates.Count; $offset += 12) {
        $last = [Math]::Min($offset + 11, $transport.Candidates.Count - 1)
        $argsForCurl = @('--disable', '--parallel', '--parallel-max', '12')
        for ($i = $offset; $i -le $last; $i++) {
            if ($i -ne $offset) { $argsForCurl += '--next' }
            $proxy = $transport.Candidates[$i]
            $argsForCurl += @('--silent', '--fail', '--proto', '=https',
                '--user-agent', 'SunbringerCalculator-Updater', '--connect-timeout', '4', '--max-time', '6',
                '--proxy', $proxy, '--noproxy', 'no-proxy.invalid',
                '--head', '--output', 'NUL', '--write-out', "$proxy %{http_code}\n", $Url)
        }
        $results = & $curl @argsForCurl
        foreach ($result in $results) {
            $candidate = $result -replace ' 200$', ''
            if ($result -like '* 200' -and $transport.Candidates -contains $candidate -and
                (Invoke-Curl $Url $OutputPath $candidate $Accept) -eq 0) {
                $transport.Proxy = $candidate
                Write-Host 'Using a public proxy tunnel with GitHub TLS verification.'
                return $true
            }
        }
    }
    return $false
}

function Invoke-Curl([string]$Url, [string]$OutputPath, [string]$Proxy, [string]$Accept) {
    $request = $curlOptions + @('--connect-timeout', '6', '--max-time', '45', '--output', $OutputPath)
    if ($Accept) { $request += @('--header', "Accept: $Accept") }
    if ($Proxy) { $request += @('--proxy', $Proxy, '--noproxy', 'no-proxy.invalid') }
    & $curl @request $Url | Out-Null
    return $LASTEXITCODE
}

function Get-GitHubFile([string]$Url, [string]$OutputPath, [string]$Accept) {
    if ($transport.Proxy -and (Invoke-Curl $Url $OutputPath $transport.Proxy $Accept) -eq 0) { return }
    $result = Invoke-Curl $Url $OutputPath '' $Accept
    if ($result -eq 0) { return }
    if (!$NoPublicProxy -and $result -in @(5, 6, 7, 28, 52, 55, 56)) {
        if (Get-GitHubFileThroughProxy $Url $OutputPath $Accept) { return }
        throw "Could not reach $Url directly or through the tested public proxies (curl $result). Try again or use your network proxy."
    }
    throw "Could not download $Url (curl $result)."
}

function Update-GitCheckout([string]$Tag, [string]$Commit, [string]$TempPath) {
    $git = (Get-Command git -CommandType Application | Select-Object -First 1).Source
    $gitArgs = @('-C', $root)
    $head = & $git @gitArgs rev-parse HEAD
    if ($LASTEXITCODE) { throw 'Cannot read current Git commit.' }
    if ($head -eq $Commit) { Write-Host "Already at $Tag."; return }
    & $git @gitArgs cat-file -e "$Commit^{commit}" 2>$null
    if ($LASTEXITCODE -eq 0) {
        & $git @gitArgs merge-base --is-ancestor $Commit HEAD
        if ($LASTEXITCODE -eq 0) { Write-Host "This checkout already contains $Tag."; return }
    }
    $changes = & $git @gitArgs status --porcelain
    if ($LASTEXITCODE -or $changes) { throw 'Commit or stash local changes before updating this Git checkout.' }
    $probeUrl = $remote + '/info/refs?service=git-upload-pack'
    Get-GitHubFile $probeUrl (Join-Path $TempPath 'git-refs')
    $gitArgs += @('-c', 'credential.helper=', '-c', 'http.extraHeader=', '-c', 'http.sslVerify=true',
        '-c', 'http.followRedirects=false', '-c', 'http.lowSpeedLimit=1', '-c', 'http.lowSpeedTime=15')
    if ($transport.Proxy) { $gitArgs += @('-c', "http.proxy=$($transport.Proxy)") }
    $previousNoProxy = $env:NO_PROXY
    $previousPrompt = $env:GIT_TERMINAL_PROMPT
    try {
        if ($transport.Proxy) { $env:NO_PROXY = $null }
        $env:GIT_TERMINAL_PROMPT = '0'
        & $git @gitArgs fetch --no-tags $remote "refs/tags/$Tag"
        if ($LASTEXITCODE) { throw "Failed to fetch $Tag." }
    } finally {
        $env:NO_PROXY = $previousNoProxy
        $env:GIT_TERMINAL_PROMPT = $previousPrompt
    }
    $fetched = & $git @gitArgs rev-parse 'FETCH_HEAD^{commit}'
    if ($LASTEXITCODE -or $fetched -ne $Commit) { throw "The fetched tag does not match GitHub release $Tag." }
    & $git @gitArgs merge --ff-only $Commit
    if ($LASTEXITCODE) { throw 'Cannot fast-forward this checkout to the release.' }
    Write-Host "Updated to $Tag."
}

function Update-ExtractedCopy([string]$Tag, [string]$Commit, [string]$TempPath) {
    $stateName = '.github-release.json'
    $statePath = Join-Path $root $stateName
    if (Test-Path -LiteralPath $statePath -PathType Leaf) {
        $installed = Get-Content -LiteralPath $statePath -Encoding UTF8 -Raw | ConvertFrom-Json
        if ($installed.commit -eq $Commit) { Write-Host "Already at $Tag."; return }
    }

    $zip = Join-Path $TempPath 'source.zip'
    Get-GitHubFile "https://codeload.github.com/$repository/zip/$Commit" $zip
    $unpacked = Join-Path $TempPath 'source'
    Expand-Archive -LiteralPath $zip -DestinationPath $unpacked
    $source = Join-Path $unpacked "sunbringer-calculator-$Commit"
    if (!(Test-Path -LiteralPath (Join-Path $source 'index.html') -PathType Leaf) -or
        !(Test-Path -LiteralPath (Join-Path $source 'ui/app.js') -PathType Leaf)) {
        throw 'The downloaded archive does not have the expected calculator layout.'
    }
    @{ tag = $Tag; commit = $Commit } | ConvertTo-Json -Compress |
        Set-Content -LiteralPath (Join-Path $source $stateName) -Encoding UTF8

    $managed = @('assets', 'characters', 'data', 'engine', 'ui', 'index.html', 'README.md', 'AGENTS.md', 'update.ps1', $stateName)
    $backup = Join-Path $TempPath 'backup'
    New-Item -ItemType Directory -Path $backup | Out-Null
    $saved = @()
    $replaced = @()
    try {
        foreach ($name in $managed) {
            $replacement = Join-Path $source $name
            if (!(Test-Path -LiteralPath $replacement)) { continue }
            $current = Join-Path $root $name
            if (Test-Path -LiteralPath $current) {
                Move-Item -LiteralPath $current -Destination (Join-Path $backup $name)
                $saved += $name
            }
            Move-Item -LiteralPath $replacement -Destination $current
            $replaced += $name
        }
    } catch {
        $failure = $_
        try {
            foreach ($name in $replaced) {
                Move-Item -LiteralPath (Join-Path $root $name) -Destination (Join-Path $source $name)
            }
            foreach ($name in $saved) {
                Move-Item -LiteralPath (Join-Path $backup $name) -Destination (Join-Path $root $name)
            }
        } catch {
            $script:keepUpdateScratch = $true
            throw "Update and rollback failed. The recovery files are in $TempPath. $($_.Exception.Message)"
        }
        throw $failure
    }
    Write-Host "Updated to $Tag. Reload index.html in your browser."
}

if (!(Test-Path -LiteralPath (Join-Path $root 'index.html') -PathType Leaf)) {
    throw 'Place update.ps1 next to index.html before running it.'
}
$gitCheckout = Test-Path -LiteralPath (Join-Path $root '.git')
$useInstallDirectory = !$CheckOnly -and !$gitCheckout
$workRoot = if ($useInstallDirectory) { $root } else { [IO.Path]::GetTempPath() }
$workRoot = (Resolve-Path -LiteralPath $workRoot).Path
$scratch = Join-Path $workRoot ('.sunbringer-update-' + [Guid]::NewGuid().ToString('N'))
$script:keepUpdateScratch = $false
$updateLock = $null
try {
    if ($useInstallDirectory) {
        $lockPath = Join-Path $root '.sunbringer-update.lock'
        try {
            $updateLock = [IO.FileStream]::new($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite,
                [IO.FileShare]::None, 4096, [IO.FileOptions]::DeleteOnClose)
        } catch [IO.IOException] {
            throw 'Cannot lock this installation for updating. Check whether an update is already running.'
        }
    }
    New-Item -ItemType Directory -Path $scratch | Out-Null
    $scratch = (Resolve-Path -LiteralPath $scratch).Path
    Write-Host 'Checking GitHub Releases...'
    $metadata = Join-Path $scratch 'release.json'
    Get-GitHubFile "$api/releases/latest" $metadata
    $release = Get-Content -LiteralPath $metadata -Encoding UTF8 -Raw | ConvertFrom-Json
    $tag = $release.tag_name
    if ($tag -cnotmatch '^v\d+\.\d+\.\d+$' -or $release.draft -or $release.prerelease) {
        throw 'GitHub did not return a recognizable stable release.'
    }
    Get-GitHubFile "$api/commits/$tag" $metadata 'application/vnd.github.sha'
    $commit = (Get-Content -LiteralPath $metadata -Encoding UTF8 -Raw).Trim()
    if ($commit -cnotmatch '^[0-9a-f]{40}$') { throw 'GitHub did not return a valid release commit.' }
    if ($CheckOnly) {
        [pscustomobject]@{ Version = $tag; Commit = $commit }
    } elseif ($gitCheckout) {
        Update-GitCheckout $tag $commit $scratch
    } else {
        Update-ExtractedCopy $tag $commit $scratch
    }
} finally {
    if (!$script:keepUpdateScratch -and (Test-Path -LiteralPath $scratch -PathType Container)) {
        $resolvedScratch = (Resolve-Path -LiteralPath $scratch).Path
        if ((Split-Path -Parent $resolvedScratch) -eq $workRoot) {
            Remove-Item -LiteralPath $resolvedScratch -Recurse -Force
        }
    }
    if ($updateLock) { $updateLock.Dispose() }
}
