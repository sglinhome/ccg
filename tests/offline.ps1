# Offline only: AST parsing/function extraction and mocked CLI responses. No gateway/config reads.
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $repo 'scripts/ccg.ps1'), [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors -join "`n") }
$null = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $repo 'install.ps1'), [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors -join "`n") }
$functions = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)
foreach ($fn in $functions) { . ([scriptblock]::Create($fn.Extent.Text)) }
$main = @($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.TryStatementAst] })[-1].Extent.Text
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Assert-Throws {
    param([scriptblock]$Action, [string]$Pattern = '')
    $threw = $false
    try { & $Action | Out-Null } catch {
        $threw = $true
        if ($Pattern -and $_.Exception.Message -notmatch $Pattern) { throw }
    }
    if (-not $threw) { throw 'Expected a refusal/failure.' }
}

function Invoke-FixtureGit {
    param([string]$Repo, [string[]]$GitArgs)
    $result = & git -C $Repo @GitArgs
    if ($LASTEXITCODE -ne 0) { throw "Fixture git failed: $($GitArgs -join ' ')" }
    return $result
}

function Assert-RepoRefusedBeforeModel {
    param([string]$Repo, [string]$ExtraDefinitions = '', [string]$Pattern = '\[INCOMPLETE\].*[Ss]ubmodule', [int]$ExpectedExit = 1)
    $marker = Join-Path $temp 'model-called.txt'
    $harness = Join-Path $temp 'gitlink-fixture.ps1'
    $defs = ($functions | ForEach-Object { $_.Extent.Text }) -join "`n"
    $stub = @'
$ErrorActionPreference = 'Stop'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$Mode = 'review'
$Prompt = 'offline task'
$ContextFile = @()
function Get-CouncilConfig { return @{ planModel = 'group/planner'; frontendModel = 'group/gemini'; codeModel = 'group/coder'; reviewModel = 'group/reviewer' } }
function Invoke-ParallelChats {
    [System.IO.File]::WriteAllText($ModelMarker, 'called')
    throw 'Model must not be called.'
}
'@
    $fixture = '$RepoPath = ''' + $Repo.Replace("'", "''") + "'`n" + '$ModelMarker = ''' + $marker.Replace("'", "''") + "'`n"
    [System.IO.File]::WriteAllText($harness, ($defs + "`n" + $fixture + $stub + "`n" + $ExtraDefinitions + "`n" + $main + "`nexit 0`n"), $utf8NoBom)
    $savedErrorAction = $ErrorActionPreference
    try {
        # Windows PowerShell can wrap native stderr in nonterminating records.
        $ErrorActionPreference = 'Continue'
        $output = & $engine -NoProfile -File $harness 2>&1
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $savedErrorAction }
    if ($code -ne $ExpectedExit) { throw "Expected snapshot CLI exit ${ExpectedExit}: $output" }
    if (($output -join "`n") -notmatch $Pattern) { throw "Unexpected snapshot CLI output: $output" }
    if (Test-Path -LiteralPath $marker) { throw 'Unchecked material reached model transport.' }
}

# Fixture Git must not read personal/system configuration. Restore on exit.
$gitEnv = @{}
foreach ($name in @('GIT_CONFIG_NOSYSTEM', 'GIT_CONFIG_GLOBAL', 'GIT_TERMINAL_PROMPT')) {
    $gitEnv[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}
$env:GIT_CONFIG_NOSYSTEM = '1'
$env:GIT_CONFIG_GLOBAL = if ($env:OS -eq 'Windows_NT') { 'NUL' } else { '/dev/null' }
$env:GIT_TERMINAL_PROMPT = '0'
$engine = (Get-Process -Id $PID).Path

$temp = Join-Path ([System.IO.Path]::GetTempPath()) ('ccg-offline-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $temp | Out-Null
try {
    $file = Join-Path $temp 'input.txt'
    Assert-Throws { Read-ContextFiles -Paths @($file) }
    [System.IO.File]::WriteAllText($file, 'abcdef', $utf8NoBom)
    Assert-Throws { Read-ContextFiles -Paths @($file) -MaxChars 5 }
    $context = Read-ContextFiles -Paths @($file)
    if ((Read-ContextFiles -Paths @($file) -MaxChars $context.Length) -ne $context) { throw 'Context missing.' }
    Assert-Throws { Read-ContextFiles -Paths @($file) -MaxChars ($context.Length - 1) } -Pattern 'truncated'
    $empty = Join-Path $temp 'empty.txt'
    [System.IO.File]::WriteAllText($empty, '', $utf8NoBom)
    $context = Read-ContextFiles -Paths @($file, $empty)
    if ((Read-ContextFiles -Paths @($file, $empty) -MaxChars $context.Length) -ne $context) { throw 'Combined context missing.' }
    Assert-Throws { Read-ContextFiles -Paths @($file, $empty) -MaxChars ($context.Length - 1) } -Pattern 'budget|truncated'
    [System.IO.File]::WriteAllBytes($file, [byte[]]@(65, 0, 66))
    Assert-Throws { Read-ContextFiles -Paths @($file) }
    foreach ($name in @('.env.local', '.ccg.json', 'private.pem')) {
        Assert-Throws { Assert-SafePath -Path (Join-Path $temp $name) }
    }
    Assert-Throws { Assert-OutboundText -Text '"apiKey": "offline-secret-value"' }

    # Real local gitlink changes: no clone, fetch, or remote is involved.
    $gitRepo = Join-Path $temp 'repository'
    $nested = Join-Path $gitRepo 'vendor'
    New-Item -ItemType Directory -Path $nested -Force | Out-Null
    Invoke-FixtureGit $gitRepo @('init', '-q')
    Invoke-FixtureGit $nested @('init', '-q')
    $moduleFile = Join-Path $nested 'module.txt'
    [System.IO.File]::WriteAllText($moduleFile, "base`n", $utf8NoBom)
    Invoke-FixtureGit $nested @('add', 'module.txt')
    Invoke-FixtureGit $nested @('-c', 'user.name=Offline', '-c', 'user.email=offline@example.invalid', 'commit', '-qm', 'base')
    $old = Invoke-FixtureGit $nested @('rev-parse', 'HEAD')
    Invoke-FixtureGit $gitRepo @('update-index', '--add', '--cacheinfo', "160000,$old,vendor")
    Assert-RepoRefusedBeforeModel $gitRepo
    Invoke-FixtureGit $gitRepo @('-c', 'user.name=Offline', '-c', 'user.email=offline@example.invalid', 'commit', '-qm', 'base')
    Invoke-FixtureGit $gitRepo @('config', 'diff.ignoreSubmodules', 'all')
    Invoke-FixtureGit $gitRepo @('config', 'diff.submodule', 'log')
    [System.IO.File]::WriteAllText($moduleFile, "next`n", $utf8NoBom)
    Assert-RepoRefusedBeforeModel $gitRepo # dirty tracked file
    [System.IO.File]::WriteAllText($moduleFile, "base`n", $utf8NoBom)
    $newFile = Join-Path $nested 'new.txt'
    [System.IO.File]::WriteAllText($newFile, 'new', $utf8NoBom)
    Assert-RepoRefusedBeforeModel $gitRepo # untracked module file
    Remove-Item -LiteralPath $newFile
    [System.IO.File]::WriteAllText($moduleFile, "next`n", $utf8NoBom)
    Invoke-FixtureGit $nested @('add', 'module.txt')
    Invoke-FixtureGit $nested @('-c', 'user.name=Offline', '-c', 'user.email=offline@example.invalid', 'commit', '-qm', 'next')
    Assert-RepoRefusedBeforeModel $gitRepo # unstaged commit update
    $next = Invoke-FixtureGit $nested @('rev-parse', 'HEAD')
    Invoke-FixtureGit $gitRepo @('update-index', '--cacheinfo', "160000,$next,vendor")
    Assert-RepoRefusedBeforeModel $gitRepo # staged commit update
    Invoke-FixtureGit $gitRepo @('update-index', '--force-remove', 'vendor')
    Assert-RepoRefusedBeforeModel $gitRepo # staged deletion / old mode 160000
    Remove-Item -LiteralPath $nested -Recurse -Force
    [System.IO.File]::WriteAllText($nested, 'regular file', $utf8NoBom)
    Invoke-FixtureGit $gitRepo @('add', 'vendor')
    Assert-RepoRefusedBeforeModel $gitRepo # type change

    foreach ($cached in @($false, $true)) {
        foreach ($modes in @('160000 160000', '000000 160000', '160000 000000')) {
            $mockGit = @'
function Invoke-GitText {
    param([string]$Repo, [string[]]$GitArgs)
    if ($GitArgs[0] -eq 'rev-parse') { return $Repo }
    if ($GitArgs[0] -eq 'diff') {
        if (($GitArgs -contains '--cached') -ne $FixtureCached) { return '' }
        $summary = "diff --git a/vendor b/vendor`nSubmodule vendor 1234567..7654321 (commits not present)`n"
        if ($GitArgs -contains '--raw') {
            $raw = ":$FixtureModes 1234567 7654321 M`0vendor`0"
            if ($GitArgs -contains '--patch') { return $raw + "`0" + $summary }
            return $raw
        }
        return $summary
    }
    return ''
}
'@
            $fixture = '$FixtureCached = $' + $cached.ToString().ToLower() + "`n" + '$FixtureModes = ''' + $modes + "'`n"
            Assert-RepoRefusedBeforeModel $gitRepo ($fixture + $mockGit)
        }
    }

    # Same-capture snapshots are bracketed by best-effort state checks; this is not a repository-wide atomic snapshot.
    foreach ($cached in @($false, $true)) {
        foreach ($kind in @('sensitive', 'submodule')) {
            $mockGit = @'
$script:CapturedPatch = "diff --git a/code.txt b/code.txt`n--- a/code.txt`n+++ b/code.txt`n@@ -1 +1 @@`n-before`n+authorized captured edit`n"
function Invoke-GitText {
    param([string]$Repo, [string[]]$GitArgs)
    if ($GitArgs[0] -eq 'rev-parse') { return $Repo }
    if ($GitArgs[0] -eq 'diff') {
        if (($GitArgs -contains '--cached') -ne $FixtureCached) { return '' }
        if ($GitArgs -contains '--raw') {
            $raw = ":100644 100644 abc def M`0code.txt`0"
            if ($GitArgs -contains '--patch') { return $raw + "`0" + $script:CapturedPatch }
            return $raw
        }
        if ($FixtureKind -eq 'sensitive') {
            return "diff --git a/.env b/.env`n+late private content without a secret pattern`n"
        }
        return "diff --git a/vendor b/vendor`nSubmodule vendor 1234567..7654321 (commits not present)`n"
    }
    return ''
}
function Invoke-ParallelChats {
    param($Cfg, [array]$Calls)
    $expected = "## Review Goal`noffline task`n`n## Repository Changes`n### Tracked Git Diff`n``````diff`n" + $script:CapturedPatch.Trim() + "`n``````"
    if ($Calls.Count -ne 1 -or $Calls[0].User -cne $expected) { throw 'Captured diff differs from sent material.' }
    [Console]::WriteLine('SNAPSHOT_SENT')
    return ,@(@{ Ok = $true; Model = 'fixture'; Text = 'LGTM' })
}
'@
            $fixture = '$FixtureCached = $' + $cached.ToString().ToLower() + "`n" + '$FixtureKind = ''' + $kind + "'`n"
            Assert-RepoRefusedBeforeModel -Repo $gitRepo -ExtraDefinitions ($fixture + $mockGit) -Pattern 'SNAPSHOT_SENT' -ExpectedExit 0
        }
    }
    # Deterministic state changes between the pre-collection guard and input capture.
    # The collector must abort rather than send mixed snapshots across Git scopes.
    $raceMock = @'
$script:FixtureCollectionState = 'before'
function Invoke-GitText {
    param([string]$Repo, [string[]]$GitArgs)
    if ($GitArgs[0] -eq 'rev-parse') { return $Repo }
    if ($GitArgs[0] -eq 'status') { return $script:FixtureCollectionState }
    if ($GitArgs[0] -eq 'diff') {
        $patch = "diff --git a/code.txt b/code.txt`n--- a/code.txt`n+++ b/code.txt`n@@ -1 +1 @@`n-before`n+captured`n"
        if (($GitArgs -contains '--raw') -and ($GitArgs -contains '--patch')) {
            $script:FixtureCollectionState = 'after'
            return ":100644 100644 abc def M`0code.txt`0`0" + $patch
        }
        if ($GitArgs -contains '--patch') { return $patch }
        return ":100644 100644 abc def M`0code.txt`0"
    }
    return ''
}
'@
    Assert-RepoRefusedBeforeModel -Repo $gitRepo -ExtraDefinitions $raceMock -Pattern 'changed during input collection'

    foreach ($case in @('no-separator', 'no-patch', 'no-raw', 'bad-header', 'odd-records', 'nul-patch')) {
        $mockGit = @'
function Invoke-GitText {
    param([string]$Repo, [string[]]$GitArgs)
    if ($GitArgs[0] -eq 'rev-parse') { return $Repo }
    if ($GitArgs[0] -eq 'diff') {
        $raw = ":100644 100644 abc def M`0code.txt"
        $body = "diff --git a/code.txt b/code.txt`n"
        switch ($FixtureCase) {
            'no-separator' { return $raw + "`0" }
            'no-patch' { return $raw + "`0`0" }
            'no-raw' { return $body }
            'bad-header' { return "invalid`0code.txt`0`0" + $body }
            'odd-records' { return $raw + "`0extra`0`0" + $body }
            'nul-patch' { return $raw + "`0`0" + $body + "`0" }
        }
    }
    return ''
}
'@
        $fixture = '$FixtureCase = ''' + $case + "'`n"
        Assert-RepoRefusedBeforeModel -Repo $gitRepo -ExtraDefinitions ($fixture + $mockGit) -Pattern '\[INCOMPLETE\].*Invalid raw'
    }

    # Full rendered Git budget, including empty files, paths and separators.
    Invoke-FixtureGit $gitRepo @('-c', 'user.name=Offline', '-c', 'user.email=offline@example.invalid', 'commit', '-qm', 'regular')
    [System.IO.File]::WriteAllText($nested, 'updated', $utf8NoBom)
    $tracked = Get-GitDiffText -Repo $gitRepo
    if ((Get-GitDiffText -Repo $gitRepo -MaxChars $tracked.Length) -ne $tracked) { throw 'Tracked diff missing.' }
    Assert-Throws { Get-GitDiffText -Repo $gitRepo -MaxChars ($tracked.Length - 1) } -Pattern 'truncated'
    [System.IO.File]::WriteAllText((Join-Path $gitRepo 'empty.txt'), '', $utf8NoBom)
    $diff = Get-GitDiffText -Repo $gitRepo
    if ((Get-GitDiffText -Repo $gitRepo -MaxChars $diff.Length) -ne $diff) { throw 'Combined diff missing.' }
    Assert-Throws { Get-GitDiffText -Repo $gitRepo -MaxChars ($diff.Length - 1) } -Pattern 'budget|truncated'

    # Test real response parsing with an in-memory HttpMessageHandler (no socket).
    Add-Type -AssemblyName System.Net.Http
    Add-Type -ReferencedAssemblies 'System.Net.Http' -TypeDefinition @'
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
public class CcgOfflineHandler : HttpMessageHandler {
    public string Json;
    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage r, CancellationToken c) {
        return Task.FromResult(new HttpResponseMessage() { Content = new StringContent(Json) });
    }
}
'@
    $handler = New-Object CcgOfflineHandler
    $client = New-Object System.Net.Http.HttpClient($handler)
    try {
        foreach ($case in @(
            @{ Content = 'LGTM'; Finish = 'stop'; Ok = $true },
            @{ Content = ''; Finish = 'stop'; Ok = $false },
            @{ Content = 'LGTM'; Finish = 'length'; Ok = $false },
            @{ Content = 'LGTM'; Finish = $null; Ok = $false }
        )) {
            $handler.Json = @{ choices = @(@{ message = @{ content = $case.Content; reasoning_content = 'notes' }; finish_reason = $case.Finish }) } | ConvertTo-Json -Depth 6
            $result = Invoke-SingleChatWithRetry -Client $client -Url 'https://gateway.invalid/v1' -Call @{ Label = 'fixture'; Model = 'group/planner'; System = 'system'; User = 'question' } -MaxRetries 0
            if ($result.Ok -ne $case.Ok) { throw "Wrong response state: $($result.Text)" }
            if ($result.Model -notmatch 'reported=unreported') { throw 'Request name used as served identity.' }
        }
    } finally { $client.Dispose() }

    # Child CLI runs only the original main block with safe local stubs.
    $engine = (Get-Process -Id $PID).Path
    foreach ($case in @(
        @{ Mode = 'review'; Text = 'LGTM'; Ok = $true; Exit = 0 },
        @{ Mode = 'review'; Text = '- **[Blocker]** bug'; Ok = $true; Exit = 1 },
        @{ Mode = 'review'; Text = '[Concern] pending'; Ok = $true; Exit = 1 },
        @{ Mode = 'review'; Text = 'no conclusion'; Ok = $true; Exit = 1 },
        @{ Mode = 'review'; Text = 'LGTM'; Ok = $false; Exit = 1 },
        @{ Mode = 'debate'; Text = 'proposal'; Ok = $true; Exit = 0 },
        @{ Mode = 'debate'; Text = 'proposal'; Ok = $false; Exit = 1 },
        @{ Mode = 'frontend'; Text = 'component'; Ok = $true; Exit = 0 },
        @{ Mode = 'frontend'; Text = 'component'; Ok = $false; Exit = 1 },
        @{ Mode = 'consult'; Text = 'advice'; Ok = $true; Exit = 0 }
    )) {
        $stub = @'
$ErrorActionPreference = 'Stop'
$Prompt = 'offline task'
$ContextFile = @()
$RepoPath = ''
$Role = 'coder'
$Rounds = 2
$script:Round = 0
function Get-CouncilConfig { return @{ planModel = 'group/planner'; frontendModel = 'group/gemini'; codeModel = 'group/coder'; reviewModel = 'group/reviewer' } }
function Read-ContextFiles { return '' }
function Invoke-ParallelChats {
    param($Cfg, [array]$Calls)
    $script:Round++
    $results = @()
    foreach ($call in $Calls) {
        $ok = if ($Mode -eq 'debate' -and $script:Round -eq 1) { $true } else { $FixtureOk }
        $results += @{ Ok = $ok; Model = 'fixture'; Text = $FixtureText }
    }
    return ,$results
}
'@
        $fixture = '$Mode = ''' + $case.Mode + "'`n" + '$FixtureText = ''' + $case.Text + "'`n" + '$FixtureOk = $' + $case.Ok.ToString().ToLower() + "`n"
        $harness = Join-Path $temp 'fixture.ps1'
        [System.IO.File]::WriteAllText($harness, ($fixture + $stub + "`n" + $main + "`nexit 0`n"), $utf8NoBom)
        & $engine -NoProfile -File $harness
        if ($LASTEXITCODE -ne $case.Exit) { throw "Unexpected exit for $($case.Mode): $LASTEXITCODE" }
    }
    Write-Output 'PASS: PowerShell AST, input/submodule/budget guards, in-memory responses and mocked CLI states.'
} finally {
    foreach ($name in $gitEnv.Keys) {
        [Environment]::SetEnvironmentVariable($name, $gitEnv[$name], 'Process')
    }
    Remove-Item -LiteralPath $temp -Recurse -Force
}
