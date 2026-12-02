<#
.SYNOPSIS
  CCG (Claude-Codex-Gemini) Windows PowerShell - Zero-dependency multi-model orchestrator.
  Calls Magpie Gateway (/v1/chat/completions) for debate, review, and consult modes.
#>
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("debate", "frontend", "review", "consult")]
    [string]$Mode,

    [string]$Prompt = "",
    [string[]]$ContextFile = @(),
    [string]$RepoPath = "",
    [ValidateSet("planner", "frontend", "coder", "reviewer")]
    [string]$Role = "planner",
    [ValidateSet(1, 2)]
    [int]$Rounds = 2,
    [string]$BaseUrl = "",
    [string]$ApiKey = "",
    [switch]$AllowInsecureHttp
)

$ErrorActionPreference = "Stop"
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[Console]::InputEncoding  = $utf8NoBom
[Console]::OutputEncoding = $utf8NoBom
$OutputEncoding           = $utf8NoBom
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Assert-OutboundText {
    param([string]$Text)
    $patterns = @(
        '-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----',
        '\bBearer\s+[A-Za-z0-9._~+/=-]{16,}',
        '\b(?:api[_-]?key|access[_-]?token|client[_-]?secret|password)[''"]?\s*[:=]\s*[''"]?[^\s''"]{8,}'
    )
    foreach ($pattern in $patterns) {
        if ($Text -match $pattern) { throw "Refusing to send possible secret; remove or redact it first." }
    }
}

function Assert-SafePath {
    param([string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path)
    if ($full -match '(?i)(^|[\\/])(?:\.env(?:\.[^\\/]*)?|\.ssh|\.git|\.aws|\.gnupg|\.ccg\.json|\.magpie-council\.json|credentials?|secrets?|id_rsa|id_ed25519)([\\/]|$)' -or
        $full -match '(?i)\.(pem|key|p12|pfx)$') {
        throw "Refusing to send sensitive-path file: $Path"
    }
    $current = $full
    while ($current) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                throw "Refusing linked context: $Path; select an explicit regular file."
            }
        }
        $current = [System.IO.Path]::GetDirectoryName($current)
    }
}

function Get-CouncilConfig {
    $cfg = @{
        baseUrl       = "http://10.89.10.199:3425/v1"
        apiKey        = ""
        planModel     = "group/planner"
        frontendModel = "group/gemini"
        codeModel     = "group/coder"
        reviewModel   = "group/reviewer"
        timeoutSec    = 120
    }
    $cfgPath = Join-Path $env:USERPROFILE ".ccg.json"
    if (-not (Test-Path $cfgPath)) {
        $cfgPath = Join-Path $env:USERPROFILE ".magpie-council.json"
    }
    if (Test-Path $cfgPath) {
        $raw = [System.IO.File]::ReadAllText($cfgPath, $utf8NoBom) | ConvertFrom-Json
        foreach ($k in @("baseUrl", "apiKey", "planModel", "frontendModel", "codeModel", "reviewModel", "timeoutSec")) {
            if ($null -ne $raw.$k -and "$($raw.$k)" -ne "") { $cfg[$k] = $raw.$k }
        }
    }
    if ($env:MAGPIE_BASE_URL) { $cfg.baseUrl = $env:MAGPIE_BASE_URL }
    if ($env:MAGPIE_API_KEY)  { $cfg.apiKey  = $env:MAGPIE_API_KEY }
    if ($BaseUrl) { $cfg.baseUrl = $BaseUrl }
    if ($ApiKey)  { $cfg.apiKey  = $ApiKey }

    if (-not $cfg.apiKey) {
        throw "Missing Magpie API key. Set MAGPIE_API_KEY or create ~/.ccg.json."
    }
    $cfg.baseUrl = $cfg.baseUrl.TrimEnd("/")
    $endpoint = [Uri]$cfg.baseUrl
    if (-not $endpoint.IsAbsoluteUri -or $endpoint.Scheme -notin @('https', 'http') -or
        -not $endpoint.Host -or $endpoint.UserInfo -or $endpoint.Query -or $endpoint.Fragment) {
        throw "Gateway URL must be HTTP(S) with a host and without credentials, query, or fragment."
    }
    if ($endpoint.Scheme -eq 'http') {
        if (-not ($AllowInsecureHttp -or $env:CCG_ALLOW_INSECURE_HTTP -eq '1')) {
            throw "Refusing plaintext HTTP; use HTTPS or explicitly opt in with -AllowInsecureHttp / CCG_ALLOW_INSECURE_HTTP=1."
        }
        [Console]::Error.WriteLine('[WARN] Insecure HTTP explicitly enabled; API key and prompts are not encrypted in transit.')
    }
    return $cfg
}

function Expand-ContextPaths {
    param([string[]]$RawPaths)
    $expanded = @()
    foreach ($item in $RawPaths) {
        if (-not $item) { continue }
        if (-not (Test-Path -LiteralPath $item) -and $item.Contains(",")) {
            foreach ($part in ($item -split ",")) {
                $trimmed = $part.Trim()
                if ($trimmed) { $expanded += $trimmed }
            }
        } else {
            $expanded += $item
        }
    }
    return ,$expanded
}

function Read-BoundedFile {
    param([string]$Path, [int]$Limit)
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $probeLen = [Math]::Min(4096, [int]$fs.Length)
        if ($probeLen -gt 0) {
            $probe = New-Object byte[] $probeLen
            $readBytes = $fs.Read($probe, 0, $probeLen)
            for ($i = 0; $i -lt $readBytes; $i++) {
                if ($probe[$i] -eq 0) { return @{ IsBinary = $true; Text = "" } }
            }
            $fs.Position = 0
        }
        $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
        $sr = New-Object System.IO.StreamReader($fs, $strictUtf8, $false)
        $buf = New-Object char[] ($Limit + 1)
        $total = 0
        while ($total -lt ($Limit + 1)) {
            $n = $sr.Read($buf, $total, ($Limit + 1 - $total))
            if ($n -le 0) { break }
            $total += $n
        }
        $txt = New-Object string($buf, 0, $total)
        return @{ IsBinary = $txt.Contains([string][char]0); Text = $txt }
    } finally {
        if ($sr) { $sr.Dispose() }
        $fs.Dispose()
    }
}

function Read-ContextFiles {
    param([string[]]$Paths, [int]$MaxChars = 24000)
    $norm = Expand-ContextPaths -RawPaths $Paths
    if (-not $norm -or $norm.Count -eq 0) { return "" }
    $chunks = @()
    $used = 0
    foreach ($p in $norm) {
        Assert-SafePath -Path $p
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
            throw "[INCOMPLETE] Context is missing or not a file: $p"
        }
        $prefix = "### File: $p`n```````n"
        $suffix = "`n``````"
        $overhead = $prefix.Length + $suffix.Length
        if ($chunks.Count) { $overhead += 2 }
        $rem = $MaxChars - $used - $overhead
        if ($rem -lt 0) { throw "[INCOMPLETE] Context budget exceeded at $p; split the scope." }
        $res = Read-BoundedFile -Path (Resolve-Path -LiteralPath $p).Path -Limit $rem
        if ($res.IsBinary) { throw "[INCOMPLETE] Binary context cannot be reviewed: $p" }
        $txt = $res.Text
        if ($txt.Length -gt $rem) { throw "[INCOMPLETE] Context would be truncated: $p; split the scope." }
        Assert-OutboundText -Text $txt
        $used += $overhead + $txt.Length
        $chunks += $prefix + $txt + $suffix
    }
    return ($chunks -join "`n`n")
}

function Invoke-GitText {
    param([string]$Repo, [string[]]$GitArgs)
    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = 'git'
    $start.WorkingDirectory = (Resolve-Path -LiteralPath $Repo).Path
    # All arguments are internal constants; repository paths use WorkingDirectory.
    $start.Arguments = $GitArgs -join ' '
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false, $true)
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $start
    try {
        [void]$proc.Start()
        $stdout = $proc.StandardOutput.ReadToEndAsync()
        $stderr = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit(10000)) {
            $proc.Kill()
            throw '[INCOMPLETE] Git command timed out.'
        }
        $text = $stdout.GetAwaiter().GetResult()
        [void]$stderr.GetAwaiter().GetResult()
        if ($proc.ExitCode -ne 0) { throw "[INCOMPLETE] git $($GitArgs -join ' ') failed (exit $($proc.ExitCode))." }
        return $text
    } finally {
        $proc.Dispose()
    }
}

function Get-GitCollectionState {
    param([string]$Repo, [string[]]$DiffOptions)
    $status = Invoke-GitText -Repo $Repo -GitArgs @('status', '--porcelain=v2', '--untracked-files=all', '-z')
    $staged = Invoke-GitText -Repo $Repo -GitArgs (@('diff', '--cached', '--patch') + $DiffOptions)
    $unstaged = Invoke-GitText -Repo $Repo -GitArgs (@('diff', '--patch') + $DiffOptions)
    return ('{0}:{1}{2}:{3}{4}:{5}' -f $status.Length, $status, $staged.Length, $staged, $unstaged.Length, $unstaged)
}

function Get-GitDiffText {
    param([string]$Repo, [int]$MaxChars = 30000)
    $Repo = (Invoke-GitText -Repo $Repo -GitArgs @('rev-parse', '--show-toplevel')).TrimEnd([char[]]"`r`n")
    $diffOptions = @('--no-ext-diff', '--no-textconv', '--ignore-submodules=none', '--no-relative', '--no-color', '--no-renames', '--submodule=short')
    # Best-effort before/after guard across independently collected Git scopes.
    # It detects observed changes; it is not an atomic repository snapshot.
    $stateBefore = Get-GitCollectionState -Repo $Repo -DiffOptions $diffOptions
    # Check metadata and use the patch from the same capture for each scope.
    # No later patch command may read a changed index/worktree after this check.
    $patches = @()
    foreach ($cached in @($true, $false)) {
        $gitArgs = @('diff')
        if ($cached) { $gitArgs += '--cached' }
        $gitArgs += @('--raw', '-z', '--patch') + $diffOptions
        $snapshot = Invoke-GitText -Repo $Repo -GitArgs $gitArgs
        if (-not $snapshot) { continue }
        $boundary = $snapshot.IndexOf("`0`0", [StringComparison]::Ordinal)
        if ($boundary -lt 0) { throw '[INCOMPLETE] Invalid raw/patch Git snapshot; cannot check changed paths.' }
        $records = @($snapshot.Substring(0, $boundary) -split "`0")
        $patchText = $snapshot.Substring($boundary + 2)
        if ($records.Count % 2 -ne 0 -or -not $patchText.StartsWith('diff --git ') -or $patchText.Contains([string][char]0)) {
            throw '[INCOMPLETE] Invalid raw/patch Git snapshot; cannot check changed paths.'
        }
        for ($i = 0; $i -lt $records.Count; $i += 2) {
            $header = [regex]::Match($records[$i], '\A:([0-7]{6}) ([0-7]{6}) [0-9a-f]+ [0-9a-f]+ [ADMTUXB][0-9]*\z')
            if (-not $header.Success -or -not $records[$i + 1]) {
                throw '[INCOMPLETE] Invalid raw Git record; cannot check changed paths.'
            }
            if ($header.Groups[1].Value -eq '160000' -or $header.Groups[2].Value -eq '160000') {
                throw '[INCOMPLETE] Submodule changes require separate review.'
            }
            Assert-SafePath -Path (Join-Path $Repo $records[$i + 1])
        }
        $patches += $patchText.Trim()
    }
    $untracked = Invoke-GitText -Repo $Repo -GitArgs @('ls-files', '--others', '--exclude-standard', '-z')
    $sections = @()
    $used = 0
    $untrackedSnapshots = @()
    $trackedDiff = $patches -join "`n"
    Assert-OutboundText -Text $trackedDiff
    if ($trackedDiff -match '(?m)^(?:Binary files |GIT binary patch|[ +-]Subproject commit )') {
        throw '[INCOMPLETE] Binary or submodule changes require separate review.'
    }
    if ($trackedDiff) {
        $section = "### Tracked Git Diff`n``````diff`n$trackedDiff`n``````"
        if ($section.Length -gt $MaxChars) { throw '[INCOMPLETE] Git diff would be truncated; split the scope.' }
        $sections += $section
        $used += $section.Length
    }
    foreach ($rel in ($untracked -split "`0" | Where-Object { $_ })) {
        $fullPath = Join-Path $Repo $rel
        Assert-SafePath -Path $fullPath
        if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) { throw "[INCOMPLETE] Untracked file is unavailable: $rel" }
        $prefix = "### Untracked New File: $rel`n```````n"
        $suffix = "`n``````"
        $overhead = $prefix.Length + $suffix.Length
        if ($sections.Count) { $overhead += 2 }
        $rem = $MaxChars - $used - $overhead
        if ($rem -lt 0) { throw "[INCOMPLETE] Diff budget exceeded at $rel; split the scope." }
        $res = Read-BoundedFile -Path $fullPath -Limit $rem
        if ($res.IsBinary) { throw "[INCOMPLETE] Binary untracked file cannot be reviewed: $rel" }
        $txt = $res.Text
        if ($txt.Length -gt $rem) { throw "[INCOMPLETE] Untracked file would be truncated: $rel; split the scope." }
        Assert-OutboundText -Text $txt
        $used += $overhead + $txt.Length
        $sections += $prefix + $txt + $suffix
        $untrackedSnapshots += @{ Path = $fullPath; Text = $txt }
    }
    foreach ($saved in $untrackedSnapshots) {
        Assert-SafePath -Path $saved.Path
        if (-not (Test-Path -LiteralPath $saved.Path -PathType Leaf)) {
            throw '[INCOMPLETE] Repository changed during input collection; retry with a stable worktree.'
        }
        $again = Read-BoundedFile -Path $saved.Path -Limit $saved.Text.Length
        if ($again.IsBinary -or $again.Text -cne $saved.Text) {
            throw '[INCOMPLETE] Repository changed during input collection; retry with a stable worktree.'
        }
    }
    $stateAfter = Get-GitCollectionState -Repo $Repo -DiffOptions $diffOptions
    if ($stateAfter -cne $stateBefore) {
        throw '[INCOMPLETE] Repository changed during input collection; retry with a stable worktree.'
    }
    if ($sections.Count -eq 0) {
        [void](Invoke-GitText -Repo $Repo -GitArgs @('status', '--short'))
        throw '[INCOMPLETE] No changes to review; select explicit context files if needed.'
    }
    return ($sections -join "`n`n")
}

function Invoke-SingleChatWithRetry {
    param([System.Net.Http.HttpClient]$Client, [string]$Url, [hashtable]$Call, [int]$MaxRetries = 2)
    $retryCodes = @(408, 429, 500, 502, 503, 504)
    $bodyObj = @{
        model      = $Call.Model
        messages   = @(
            @{ role = "system"; content = $Call.System },
            @{ role = "user";   content = $Call.User }
        )
        max_tokens = 8192
    }
    $json = $bodyObj | ConvertTo-Json -Depth 5
    $lastErr = ""

    for ($attempt = 0; $attempt -le $MaxRetries; $attempt++) {
        $content = New-Object System.Net.Http.StringContent($json, $utf8NoBom, "application/json")
        try {
            $resp  = $Client.PostAsync($Url, $content).GetAwaiter().GetResult()
            $bytes = $resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
            $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
            $raw   = $strictUtf8.GetString($bytes)
            $code  = [int]$resp.StatusCode

            if (-not $resp.IsSuccessStatusCode) {
                $lastErr = "HTTP $code (response body omitted to avoid exposing echoed input)"
                if (($retryCodes -contains $code) -and ($attempt -lt $MaxRetries)) {
                    Start-Sleep -Milliseconds ([int](1500 * ($attempt + 1)))
                    continue
                }
                return @{ Label = $Call.Label; Ok = $false; Model = $Call.Model; Text = $lastErr }
            }

            $parsed = $raw | ConvertFrom-Json
            $choice = $parsed.choices[0]
            $msgObj = $choice.message
            $txt = if ($msgObj.content -is [string]) { $msgObj.content.Trim() } else { '' }
            $complete = $txt -and $choice.finish_reason -eq 'stop'
            if (-not $complete) { $txt += "`n`n[INCOMPLETE] Empty/invalid final response or finish_reason is not stop (reasoning alone is not an answer)." }
            $reported = if ($parsed.model) { "$($parsed.model)" } else { 'unreported' }
            $metadata = @()
            foreach ($hk in @("x-magpie-model", "x-upstream-model", "x-magpie-provider", "openai-model")) {
                $vals = $null
                if ($resp.Headers.TryGetValues($hk, [ref]$vals)) { $metadata += "$hk=$($vals -join ',')" }
            }
            $served = "requested=$($Call.Model); reported=$reported; metadata=$($metadata -join ', '); identity unverified"
            return @{ Label = $Call.Label; Ok = [bool]$complete; Model = $served; Text = $txt }
        } catch {
            $msg = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
            $lastErr = "Error: $msg"
            if ($attempt -lt $MaxRetries) {
                Start-Sleep -Milliseconds ([int](1500 * ($attempt + 1)))
                continue
            }
            return @{ Label = $Call.Label; Ok = $false; Model = $Call.Model; Text = $lastErr }
        } finally {
            if ($resp) { $resp.Dispose(); $resp = $null }
            $content.Dispose()
        }
    }
    return @{ Label = $Call.Label; Ok = $false; Model = $Call.Model; Text = $lastErr }
}

function Invoke-ParallelChats {
    param($Cfg, [array]$Calls)
    foreach ($call in $Calls) {
        Assert-OutboundText -Text $call.System
        Assert-OutboundText -Text $call.User
    }
    Add-Type -AssemblyName System.Net.Http
    $pool = [RunspaceFactory]::CreateRunspacePool(1, [Math]::Max(1, $Calls.Count))
    $pool.Open()
    $workerScript = ${function:Invoke-SingleChatWithRetry}.ToString()

    $jobs = @()
    foreach ($c in $Calls) {
        $ps = [PowerShell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript("
            param(`$Cfg, `$Call, `$WorkerDef)
            Add-Type -AssemblyName System.Net.Http
            `$utf8NoBom = New-Object System.Text.UTF8Encoding(`$false)
            Set-Item -Path Function:\Invoke-Worker -Value `$WorkerDef
            `$ErrorActionPreference = 'Stop'
            `$handler = New-Object System.Net.Http.HttpClientHandler
            `$handler.AllowAutoRedirect = `$false
            `$client = New-Object System.Net.Http.HttpClient(`$handler)
            `$client.Timeout = [TimeSpan]::FromSeconds([int]`$Cfg.timeoutSec)
            `$client.DefaultRequestHeaders.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', `$Cfg.apiKey)
            try {
                return (Invoke-Worker -Client `$client -Url (`$Cfg.baseUrl + '/chat/completions') -Call `$Call)
            } finally {
                `$client.Dispose()
            }
        ").AddArgument($Cfg).AddArgument($c).AddArgument($workerScript)
        $jobs += @{ PS = $ps; Handle = $ps.BeginInvoke() }
    }

    $results = @()
    foreach ($j in $jobs) {
        try {
            $out = $j.PS.EndInvoke($j.Handle)
            if ($j.PS.HadErrors -or $out.Count -ne 1 -or $null -eq $out[0].Ok) {
                $results += @{ Ok = $false; Model = 'unreported'; Text = '[INCOMPLETE] Parallel request failed or returned no result.' }
            } else { $results += $out[0] }
        } catch {
            $results += @{ Ok = $false; Model = 'unreported'; Text = '[INCOMPLETE] Parallel request failed.' }
        } finally {
            $j.PS.Dispose()
        }
    }
    $pool.Close()
    $pool.Dispose()
    return ,$results
}

try {
    $ctx = Read-ContextFiles -Paths $ContextFile
    $cfg = Get-CouncilConfig

    if ($Mode -eq "debate") {
        if (-not $Prompt) { throw "-Prompt is required for debate mode." }
        $archSys = "You are the Adversarial Architect (Pre-Mortem Reviewer) in the CCG council. Assume the naive solution will fail in production: uncover hidden assumptions, concurrency/state traps, security boundaries, and edge cases, then propose a resilient architecture & verification plan. Respond in Chinese."
        $engSys  = "You are the Pragmatic Staff Engineer in the CCG council. Optimize for simplicity, minimal code churn, zero unnecessary abstractions, and concrete step-by-step execution with exact file boundaries and failure handling. Respond in Chinese."
        $userMsg = "## Task`n$Prompt"
        if ($ctx) { $userMsg += "`n`n## Context`n$ctx" }

        $r1 = Invoke-ParallelChats -Cfg $cfg -Calls @(
            @{ Label = "Architect"; Model = $cfg.planModel; System = $archSys; User = $userMsg },
            @{ Label = "Engineer";  Model = $cfg.codeModel; System = $engSys;  User = $userMsg }
        )
        $arch1 = $r1[0]; $eng1 = $r1[1]
        Write-Output "=== [Round 1] Architect (Pre-Mortem & Architecture) ==="
        Write-Output "(model: $($arch1.Model))`n$($arch1.Text)`n"
        Write-Output "=== [Round 1] Engineer (Pragmatic Minimal Implementation) ==="
        Write-Output "(model: $($eng1.Model))`n$($eng1.Text)`n"

        if (-not $arch1.Ok -and -not $eng1.Ok) {
            Write-Output '[WARN / DEGRADED] Both Round 1 requests failed or were incomplete; no debate completed.'
            exit 1
        }

        if (-not ($arch1.Ok -and $eng1.Ok)) {
            $failedSide = if (-not $arch1.Ok) { "Architect" } else { "Engineer" }
            Write-Output "[WARN / DEGRADED] $failedSide failed or was incomplete; Round 2 cross-critique skipped (single-response degraded mode)!`n"
            exit 1
        }

        if ($Rounds -ge 2) {
            $critSys = "You are reviewing a peer model's engineering proposal. Point out concrete flaws, missing edge cases, unnecessary complexity, or security risks, then state the optimal merged steps. Be concise and respond in Chinese."
            $a2User = "Original Task:`n$Prompt`n`nYour Proposal:`n$($arch1.Text)`n`nPeer Engineer Proposal:`n$($eng1.Text)`n`nCritique the peer proposal and merge into the best final plan."
            $e2User = "Original Task:`n$Prompt`n`nYour Proposal:`n$($eng1.Text)`n`nPeer Architect Proposal:`n$($arch1.Text)`n`nCritique the peer proposal and flag any over-engineering or feasibility issues."
            $r2 = Invoke-ParallelChats -Cfg $cfg -Calls @(
                @{ Label = "Architect"; Model = $cfg.planModel; System = $critSys; User = $a2User },
                @{ Label = "Engineer";  Model = $cfg.codeModel; System = $critSys; User = $e2User }
            )
            Write-Output "=== [Round 2] Architect Cross-Critique & Merged Plan ==="
            Write-Output "(model: $($r2[0].Model))`n$($r2[0].Text)`n"
            Write-Output "=== [Round 2] Engineer Cross-Critique ==="
            Write-Output "(model: $($r2[1].Model))`n$($r2[1].Text)`n"
            if (-not ($r2[0].Ok -and $r2[1].Ok)) {
                Write-Output '[WARN / DEGRADED] Round 2 failed or was incomplete; cross-critique did not complete.'
                exit 1
            }
        }
    }
    elseif ($Mode -eq "frontend") {
        if (-not $Prompt) { throw "-Prompt is required for frontend mode." }
        $feSys = "You are the Frontend Specialist (Gemini) in the CCG team. Design clean, accessible, responsive UI components and client-side state/interactions matching the project's existing stack and conventions. Respond in Chinese."
        $userMsg = $Prompt + $(if ($ctx) { "`n`n## Context`n$ctx" } else { "" })
        $r = Invoke-ParallelChats -Cfg $cfg -Calls @(
            @{ Label = "Frontend"; Model = $cfg.frontendModel; System = $feSys; User = $userMsg }
        )
        Write-Output "=== Frontend Specialist (Gemini) ==="
        Write-Output "(model: $($r[0].Model))`n$($r[0].Text)`n"
        if (-not $r[0].Ok) { exit 1 }
    }
    elseif ($Mode -eq "review") {
        $diffText = if ($RepoPath) { Get-GitDiffText -Repo $RepoPath } else { "" }
        $revSys = "You are a strict Senior Code Reviewer. Audit the changes (both tracked diffs and newly created files) for bugs, security issues, missing edge cases, encoding/concurrency traps, and regressions. Categorize every finding strictly as [Blocker], [Concern], or [Nit] with exact file/line references. If any material or evidence is missing, state [INCOMPLETE] and explain the missing scope. Only when complete with no Blocker or Concern, conclude with LGTM on its own line. Respond in Chinese."
        $parts = @()
        if ($Prompt)   { $parts += "## Review Goal`n$Prompt" }
        if ($diffText) { $parts += "## Repository Changes`n$diffText" }
        if ($ctx)      { $parts += "## Files Context`n$ctx" }
        if ($parts.Count -eq 0) { throw "Review requires -RepoPath, -ContextFile, or -Prompt." }

        $r = Invoke-ParallelChats -Cfg $cfg -Calls @(
            @{ Label = "Reviewer"; Model = $cfg.reviewModel; System = $revSys; User = ($parts -join "`n`n") }
        )
        Write-Output "=== Senior Diff Review ==="
        Write-Output "(model: $($r[0].Model))`n$($r[0].Text)`n"
        if (-not $r[0].Ok) { exit 1 }
        if ($r[0].Text -match '\[Blocker\]') {
            [Console]::Error.WriteLine('[REVIEW BLOCKED] Blocker finding detected; review is not passing.')
            exit 1
        }
        if ($r[0].Text -match '\[Concern\]') {
            [Console]::Error.WriteLine('[REVIEW PENDING] Concern requires a fix or explicit disclosure and disposition; not an automatic pass.')
            exit 1
        }
        if ($r[0].Text -match '\[INCOMPLETE\]' -or $r[0].Text -notmatch '(?im)^\s*(?:\*\*)?LGTM(?:\*\*)?[.!。！]?\s*$') {
            [Console]::Error.WriteLine('[REVIEW INCOMPLETE] No explicit complete review conclusion; not passing.')
            exit 1
        }
        Write-Output '[REVIEW RESULT] Explicit LGTM for supplied scope only; tests, findings triage, and identity checks remain required.'
    }
    elseif ($Mode -eq "consult") {
        if (-not $Prompt) { throw "-Prompt is required for consult mode." }
        $roleMap = @{
            planner  = $cfg.planModel
            frontend = $cfg.frontendModel
            coder    = $cfg.codeModel
            reviewer = $cfg.reviewModel
        }
        $targetModel = $roleMap[$Role]
        $conSys = "You are a Senior Technical Advisor. Give a direct, grounded, pragmatic recommendation and point out pitfalls to avoid. Respond in Chinese."
        $userMsg = $Prompt + $(if ($ctx) { "`n`n## Context`n$ctx" } else { "" })
        $r = Invoke-ParallelChats -Cfg $cfg -Calls @(
            @{ Label = "Advisor"; Model = $targetModel; System = $conSys; User = $userMsg }
        )
        Write-Output "=== Technical Advisor ($Role) ==="
        Write-Output "(model: $($r[0].Model))`n$($r[0].Text)`n"
        if (-not $r[0].Ok) { exit 1 }
    }
} catch {
    [Console]::Error.WriteLine("[ERROR] $($_.Exception.Message)")
    exit 1
}
exit 0
