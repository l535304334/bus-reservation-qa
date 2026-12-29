#requires -Version 7.0
<#
manifest.ps1 — 只读生成两份 SHA-256 清单（仓库侧 + 运行侧证据完整性）。

只读约定：
  - 仅读取文件计算 SHA-256 与字节数；不删除、不改写任何既有产物。
  - 唯一写入：两份清单输出（仓库侧 docs/SHA256SUMS.md、运行侧 <run>/evidence/SHA256SUMS.txt；
    可用 -RepoOut / -RunOut 改到临时路径做干跑）。
  - 绝不枚举或读取 secrets 目录，也绝不哈希或输出凭据内容；凭据类文件（*.cnf/*.env/*.pem/*.key）
    与任意 secrets/ 目录一律跳过，仅按路径名排除（不打开文件）。

用法：
  pwsh -NoProfile -File scripts\manifest.ps1 -RunId <id> [-RepoRoot <reservation-qa>] [-RunsRoot <path>]
       [-RepoOut <path>] [-RunOut <path>]

参数：
  -RunId    必填。运行实例 id（须匹配 ^[a-z0-9][a-z0-9_]{2,31}$；与对应 <runsRoot>\<runId>\instance.json 一致）。
  -RepoRoot 可选。reservation-qa 仓库根（默认脚本上级目录）；项目根 = 其父目录。
  -RunsRoot 可选。运行根（默认 $env:USERPROFILE\karate-qa-runs，与 _common.ps1 一致）。
  -RepoOut   可选。仓库侧清单输出路径（默认 <repoRoot>\docs\SHA256SUMS.md；干跑可指向临时目录）。
  -RunOut    可选。运行侧清单输出路径（默认 <runDir>\evidence\SHA256SUMS.txt；干跑可指向临时目录；禁止落在 <runDir>\secrets 下）。

覆盖范围（仓库侧 = 发布仓库基线文件，与根 .gitignore 的跟踪范围一致）：
  仓库侧（相对路径基于项目根 = reservation-qa 的父目录）：
    a) reservation-qa 下全部交付文件（递归），排除任意层级同名目录 target/、.git/、reports/、evidence/，
       以及 secrets/ 与凭据类文件（*.cnf/*.env/*.pem/*.key）；不跟随符号链接/重解析点；排除清单自身。
b) 项目根级发布文件（非递归）：README.md、.gitignore、LICENSE（存在时纳入；均为仓库基线文件）；
c) 项目根级 .github/ 下发布工作流（递归，如 .github/workflows/ci.yml；存在时纳入；与根 .gitignore 跟踪范围一致）；
d) 不纳入（本地归档与运行产物，不入库、不参与哈希）：_local_archive/、jiangnan-travel/（上游只读快照，独立 git 仓库）、reservation-qa/evidence/。
  运行侧（相对路径基于 <runDir>）：
    a) evidence/ 与 reports/ 下全部文件（递归）；排除任意层级 secrets/ 与凭据类文件（*.cnf/*.env/*.pem/*.key，
       防御性，不读取）、不跟随重解析点；排除清单自身（evidence/SHA256SUMS.txt 与本次输出文件）；
       防御性排除运行控制台日志 evidence/manifest-console.log（避免 stdout 重定向进 evidence 时自引用）。

输出格式：
  仓库侧 docs/SHA256SUMS.md : Markdown（生成时间、基准目录、范围、排除项与统计 + 表格：相对路径 | 字节数 | SHA-256）。
  运行侧 evidence/SHA256SUMS.txt : 文本，头注释行（# 生成时间/runId/基准目录/范围/格式/排除项/统计），
    数据行每行以制表符分隔：<相对路径>\t<字节数>\t<sha256（小写）>，按相对路径排序。
  两份清单均先写同目录临时文件再原子改名，失败不留下半成品。

退出码：0=成功；1=失败（含参数/路径/实例校验失败、无文件可哈希、写入失败）。
#>
param(
    [Parameter(Mandatory = $true)][string]$RunId,
    [string]$RepoRoot,
    [string]$RunsRoot,
    [string]$RepoOut,
    [string]$RunOut
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }
try { $OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }
. (Join-Path $PSScriptRoot '_common.ps1')

$script:ManifestExit = 1

# ---------------- 通用工具 ----------------
function Resolve-FullPath {
    param([Parameter(Mandatory)][string]$Path)
    $expanded = [Environment]::ExpandEnvironmentVariables($Path)
    if (-not [System.IO.Path]::IsPathRooted($expanded)) { $expanded = Join-Path (Get-Location).Path $expanded }
    return ([System.IO.Path]::GetFullPath($expanded)).TrimEnd('\')
}

function Test-SamePath {
    param([string]$A, [string]$B)
    if ([string]::IsNullOrWhiteSpace($A) -or [string]::IsNullOrWhiteSpace($B)) { return $false }
    try {
        $fa = ([System.IO.Path]::GetFullPath($A)).TrimEnd('\')
        $fb = ([System.IO.Path]::GetFullPath($B)).TrimEnd('\')
        return $fa.Equals($fb, [System.StringComparison]::OrdinalIgnoreCase)
    } catch { return $false }
}

function Get-RelPath {
    param([Parameter(Mandatory)][string]$BaseDir, [Parameter(Mandatory)][string]$FullPath)
    $base = ([System.IO.Path]::GetFullPath($BaseDir)).TrimEnd('\')
    $full = [System.IO.Path]::GetFullPath($FullPath)
    if ($full.StartsWith($base + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        return $full.Substring($base.Length + 1).Replace('\', '/')
    }
    throw "路径不在基准目录内，拒绝生成清单: $FullPath（基准=$BaseDir）"
}

function Get-FileDigest {
    # 仅读取：共享只读打开（允许并发读写/删除），一次打开同时取字节数与 SHA-256，降低 TOCTOU。
    param([Parameter(Mandatory)][string]$Path)
    $fs = $null
    try {
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
        $len = [long]$fs.Length
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { $hash = $sha.ComputeHash($fs) } finally { $sha.Dispose() }
        $hex = ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
        if ($hex.Length -ne 64) { throw "SHA-256 结果长度异常: $($hex.Length)" }
        return [pscustomobject]@{ Sha256 = $hex; Bytes = $len }
    } finally {
        if ($null -ne $fs) { $fs.Dispose() }
    }
}

function Get-FilesUnder {
    # 递归枚举 StartDir 下的普通文件（不跟随重解析点/符号链接目录），按排除规则跳过凭据类文件与自引用路径。
    # 返回相对 BaseDir 的路径列表与排除统计，便于在清单头部如实记录排除项。
    param(
        [Parameter(Mandatory)][string]$BaseDir,
        [Parameter(Mandatory)][string]$StartDir,
        [string[]]$PruneDirNames = @('secrets'),
        [string[]]$SkipExtensions = @('.cnf', '.env', '.pem', '.key'),
        [string[]]$ExcludeFullPaths = @(),
        [string[]]$SkipFileName = @()
    )
    $files = [System.Collections.Generic.List[string]]::new()
    $skipped = [System.Collections.Generic.List[string]]::new()
    $pruned = [System.Collections.Generic.List[string]]::new()
    if (-not (Test-Path -LiteralPath $StartDir -PathType Container)) {
        return [pscustomobject]@{ Files = @(); Skipped = @(); Pruned = @() }
    }
    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push(([System.IO.Path]::GetFullPath($StartDir)).TrimEnd('\'))
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        $subDirs = @(Get-ChildItem -LiteralPath $dir -Directory -Force -ErrorAction Stop | Sort-Object Name)
        foreach ($sd in $subDirs) {
            $relDir = Get-RelPath -BaseDir $BaseDir -FullPath $sd.FullName
            if ($PruneDirNames -contains $sd.Name) { [void]$pruned.Add($relDir + '/'); continue }
            if (($sd.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { [void]$pruned.Add($relDir + '/ (重解析点)'); continue }
            $stack.Push($sd.FullName)
        }
        $fileItems = @(Get-ChildItem -LiteralPath $dir -File -Force -ErrorAction Stop | Sort-Object Name)
        foreach ($f in $fileItems) {
            $rel = Get-RelPath -BaseDir $BaseDir -FullPath $f.FullName
            if (($f.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { [void]$skipped.Add($rel + ' (重解析点)'); continue }
            if ($SkipExtensions -contains $f.Extension.ToLowerInvariant()) { [void]$skipped.Add($rel + ' (凭据类扩展名)'); continue }
            $skipReason = $null
            foreach ($sn in $SkipFileName) {
                if ($f.Name.Equals($sn, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $skipReason = if ($sn -ieq 'SHA256SUMS.txt') { ' (清单自身)' } else { ' (运行控制台日志，防自引用)' }
                    break
                }
            }
            if ($skipReason) { [void]$skipped.Add($rel + $skipReason); continue }
            $isExcluded = $false
            foreach ($ex in $ExcludeFullPaths) {
                if (Test-SamePath -A $f.FullName -B $ex) { $isExcluded = $true; break }
            }
            if ($isExcluded) { [void]$skipped.Add($rel + ' (清单自身)'); continue }
            [void]$files.Add($f.FullName)
        }
    }
    return [pscustomobject]@{ Files = @($files); Skipped = @($skipped); Pruned = @($pruned) }
}

function New-ManifestEntryList {
    param(
        [Parameter(Mandatory)][string]$BaseDir,
        [Parameter(Mandatory)][string[]]$FullPaths,
        [switch]$ForbidSecrets
    )
    $entries = [System.Collections.Generic.List[object]]::new()
    $totalBytes = [long]0
    foreach ($full in ($FullPaths | Sort-Object)) {
        $rel = Get-RelPath -BaseDir $BaseDir -FullPath $full
        if ($ForbidSecrets -and ($rel -match '(^|/)secrets(/|$)')) {
            throw "内部错误：待哈希路径包含 secrets 目录，已中止（绝不哈希凭据）: $rel"
        }
        $d = Get-FileDigest -Path $full
        $totalBytes += [long]$d.Bytes
        [void]$entries.Add([pscustomobject]@{ Rel = $rel; Bytes = [long]$d.Bytes; Sha256 = [string]$d.Sha256 })
    }
    $sorted = @($entries | Sort-Object -Property @{ Expression = { $_.Rel.ToLowerInvariant() } }, @{ Expression = { $_.Rel } })
    return [pscustomobject]@{ Entries = $sorted; TotalBytes = $totalBytes }
}

function Write-ManifestFile {
    # 先写同目录临时文件再原子改名；失败清理临时文件，不留下半成品。
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Text)
    $full = Resolve-FullPath -Path $Path
    $dir = Split-Path -Parent $full
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $tmp = Join-Path $dir ('.' + (Split-Path -Leaf $full) + '.tmp-' + (New-RandomHex -Bytes 4))
    try {
        [System.IO.File]::WriteAllText($tmp, $Text, [System.Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $tmp -Destination $full -Force -ErrorAction Stop
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Format-ExclusionList {
    param([string[]]$Items)
    $arr = @($Items)
    if ($arr.Count -eq 0) { return '（无）' }
    if ($arr.Count -le 12) { return (($arr | ForEach-Object { "``$_``" }) -join '、') }
    return ((($arr | Select-Object -First 12 | ForEach-Object { "``$_``" }) -join '、') + " 等共 $($arr.Count) 项")
}

# ---------------- 主流程 ----------------
try {
    Write-QaBanner "manifest.ps1 — 生成 SHA-256 清单（只读；RunId=$RunId）"

    # 1) 参数校验（任何写入之前）
    if (-not (Test-RunIdValid -RunId $RunId)) {
        throw "RunId 非法（要求 ^[a-z0-9][a-z0-9_]{2,31}$，小写且不含连字符）: '$RunId'"
    }
    $runsRootFull = Resolve-RunsRootPath -RunsRoot $RunsRoot
    $runDir = Join-Path $runsRootFull $RunId
    if (-not (Test-Path -LiteralPath $runDir -PathType Container)) { throw "运行实例目录不存在: $runDir" }
    $instancePath = Join-Path $runDir 'instance.json'
    if (-not (Test-Path -LiteralPath $instancePath -PathType Leaf)) { throw "运行实例缺少 instance.json: $instancePath（拒绝对非实例目录生成清单）" }
    $instance = Read-JsonFile -Path $instancePath
    $instRunIdProp = $instance.PSObject.Properties['runId']
    $instRunId = if ($null -ne $instRunIdProp) { [string]$instRunIdProp.Value } else { '' }
    if ($instRunId -ne $RunId) { throw "instance.json 的 runId='$instRunId' 与 -RunId '$RunId' 不一致，拒绝生成清单" }

    if ([string]::IsNullOrWhiteSpace($RepoRoot)) { $RepoRoot = $script:QaRepoRoot }
    $repoDir = Resolve-FullPath -Path $RepoRoot
    if (-not (Test-Path -LiteralPath $repoDir -PathType Container)) { throw "reservation-qa 仓库根不存在: $repoDir" }
    $projectRoot = ([System.IO.Path]::GetFullPath((Split-Path -Parent $repoDir))).TrimEnd('\')

    $canonicalRepoManifest = Join-Path $repoDir 'docs\SHA256SUMS.md'
    $repoOutFull = if ([string]::IsNullOrWhiteSpace($RepoOut)) { $canonicalRepoManifest } else { Resolve-FullPath -Path $RepoOut }
    $canonicalRunManifest = Join-Path $runDir 'evidence\SHA256SUMS.txt'
    $runOutFull = if ([string]::IsNullOrWhiteSpace($RunOut)) { $canonicalRunManifest } else { Resolve-FullPath -Path $RunOut }
    # 安全守卫：运行侧清单绝不写入 secrets 目录
    if (Test-PathInside -Child $runOutFull -Parent (Join-Path $runDir 'secrets')) {
        throw "拒绝把清单写入 secrets 目录: $runOutFull"
    }
    if (Test-SamePath -A $repoOutFull -B $runOutFull) { throw "仓库侧与运行侧清单输出路径相同，拒绝覆盖: $repoOutFull" }
    if (Test-SamePath -A $repoOutFull -B $instancePath) { throw "仓库侧清单输出路径不能是 instance.json: $repoOutFull" }
    if (Test-SamePath -A $runOutFull -B $instancePath) { throw "运行侧清单输出路径不能是 instance.json: $runOutFull" }

    $generatedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz')
    $cmdLine = "pwsh -NoProfile -File scripts\manifest.ps1 -RunId $RunId"
    if (-not [string]::IsNullOrWhiteSpace($RepoOut) -or -not [string]::IsNullOrWhiteSpace($RunOut)) { $cmdLine += '（干跑：-RepoOut/-RunOut 指向临时路径，不写入清单）' }
    Write-QaLog "运行目录: $runDir（status=$([string]$instance.status)）" 'INFO'
    Write-QaLog "仓库根: $repoDir；项目根: $projectRoot" 'INFO'

    # 2) 仓库侧文件集合
    Write-QaStep '1/2 仓库侧：枚举文件并计算 SHA-256'
    $repoWalk = Get-FilesUnder -BaseDir $projectRoot -StartDir $repoDir `
        -PruneDirNames @('target', '.git', 'reports', 'evidence', 'secrets') `
        -SkipExtensions @('.cnf', '.env', '.pem', '.key') `
        -ExcludeFullPaths @($repoOutFull, $canonicalRepoManifest)
    $repoFullPaths = [System.Collections.Generic.List[string]]::new()
    foreach ($f in $repoWalk.Files) { [void]$repoFullPaths.Add([string]$f) }
    # 项目根级发布文件（与根 .gitignore 的跟踪范围一致）；本地归档与上游快照不纳入
    $rootExtraSkipped = [System.Collections.Generic.List[string]]::new()
    $rootMissing = [System.Collections.Generic.List[string]]::new()
    foreach ($rootName in @('README.md', '.gitignore', 'LICENSE')) {
        $rootFile = Join-Path $projectRoot $rootName
        if (-not (Test-Path -LiteralPath $rootFile -PathType Leaf)) { [void]$rootMissing.Add($rootName); continue }
        $rootFull = ([System.IO.Path]::GetFullPath($rootFile)).TrimEnd('\')
        if (Test-SamePath -A $rootFull -B $repoOutFull) { [void]$rootExtraSkipped.Add($rootName + ' (清单自身)'); continue }
        [void]$repoFullPaths.Add($rootFull)
    }
    # 项目根级 .github/ 发布工作流（发布基线的一部分，随仓库跟踪）
    $ghDir = Join-Path $projectRoot '.github'
    if (Test-Path -LiteralPath $ghDir -PathType Container) {
        $ghWalk = Get-FilesUnder -BaseDir $projectRoot -StartDir $ghDir `
            -PruneDirNames @('target', '.git', 'reports', 'evidence', 'secrets') `
            -SkipExtensions @('.cnf', '.env', '.pem', '.key') `
            -ExcludeFullPaths @($repoOutFull, $canonicalRepoManifest)
        foreach ($f in $ghWalk.Files) { [void]$repoFullPaths.Add([string]$f) }
        foreach ($s in @($ghWalk.Skipped) + @($ghWalk.Pruned)) { [void]$rootExtraSkipped.Add([string]$s) }
    }
    if ($repoFullPaths.Count -eq 0) { throw "仓库侧未找到任何可哈希文件（repoRoot=$repoDir）" }
    $repoResult = New-ManifestEntryList -BaseDir $projectRoot -FullPaths @($repoFullPaths)

    $sbRepo = [System.Text.StringBuilder]::new()
    [void]$sbRepo.AppendLine('# SHA-256 清单（仓库侧）')
    [void]$sbRepo.AppendLine('')
    [void]$sbRepo.AppendLine('> 由 `reservation-qa/scripts/manifest.ps1` 只读生成；本文件列出交付源码/脚本/文档与仓库基线文件（README/LICENSE/.gitignore/.github）的 SHA-256，供完整性复核。')
    [void]$sbRepo.AppendLine('')
    [void]$sbRepo.AppendLine("- 生成时间（本地）：$generatedAt")
    [void]$sbRepo.AppendLine("- 生成命令：``$cmdLine``")
    [void]$sbRepo.AppendLine('- 基准目录（相对路径相对于此）：项目根（含 `reservation-qa/` 与只读上游快照 `jiangnan-travel/` 的父目录；不在清单中记录本机绝对路径）')
    [void]$sbRepo.AppendLine('- 覆盖范围：① `reservation-qa/` 下全部交付文件（递归）；② 项目根级发布文件：`README.md`、`.gitignore`、`LICENSE`（存在时纳入）；③ `.github/` 下发布工作流（存在时纳入）')
    [void]$sbRepo.AppendLine('- 排除目录：`reservation-qa/target/`、`reservation-qa/.git/`、`reservation-qa/reports/`、`reservation-qa/evidence/`（任意层级同名目录）；`secrets/`（防御性）；不跟随符号链接/重解析点')
    [void]$sbRepo.AppendLine('- 排除文件：凭据类 `*.cnf`/`*.env`/`*.pem`/`*.key`（防御性，不读取、不哈希）；清单自身 `reservation-qa/docs/SHA256SUMS.md` 及本次输出文件')
    [void]$sbRepo.AppendLine('- 不纳入（本地归档与运行证据，不入库、不参与哈希）：`_local_archive/`、`jiangnan-travel/`（上游只读快照，独立 git 仓库）、`reservation-qa/evidence/`')
    [void]$sbRepo.AppendLine("- 实际排除：目录 $(Format-ExclusionList -Items @($repoWalk.Pruned))；文件 $(Format-ExclusionList -Items (@($repoWalk.Skipped) + @($rootExtraSkipped)))")
    [void]$sbRepo.AppendLine("- 文件数：$($repoResult.Entries.Count)；总字节数：$($repoResult.TotalBytes)")
    if ($rootMissing.Count -gt 0) { [void]$sbRepo.AppendLine("- 根级发布文件当前不存在（未纳入）：$(Format-ExclusionList -Items @($rootMissing))") }
    [void]$sbRepo.AppendLine('')
    [void]$sbRepo.AppendLine('| 相对路径 | 字节数 | SHA-256 |')
    [void]$sbRepo.AppendLine('|---|---:|---|')
    foreach ($e in $repoResult.Entries) {
        $relEsc = ([string]$e.Rel).Replace('|', '\|')
        [void]$sbRepo.AppendLine("| ``$relEsc`` | $($e.Bytes) | ``$($e.Sha256)`` |")
    }
    Write-QaLog "仓库侧：$($repoResult.Entries.Count) 个文件，$($repoResult.TotalBytes) 字节" 'OK'

    # 3) 运行侧文件集合（仅 evidence/ 与 reports/；绝不进入 secrets/）
    Write-QaStep '2/2 运行侧：枚举 evidence/ 与 reports/ 并计算 SHA-256'
    $runFullPaths = [System.Collections.Generic.List[string]]::new()
    $runPruned = [System.Collections.Generic.List[string]]::new()
    $runSkipped = [System.Collections.Generic.List[string]]::new()
    foreach ($sub in @('evidence', 'reports')) {
        $startDir = Join-Path $runDir $sub
        $w = Get-FilesUnder -BaseDir $runDir -StartDir $startDir `
            -PruneDirNames @('secrets') `
            -SkipExtensions @('.cnf', '.env', '.pem', '.key') `
            -ExcludeFullPaths @($runOutFull, $canonicalRunManifest) `
            -SkipFileName @('SHA256SUMS.txt', 'manifest-console.log')
        foreach ($f in $w.Files) { [void]$runFullPaths.Add([string]$f) }
        foreach ($p in $w.Pruned) { [void]$runPruned.Add([string]$p) }
        foreach ($s in $w.Skipped) { [void]$runSkipped.Add([string]$s) }
    }
    if ($runFullPaths.Count -eq 0) { throw "运行侧 evidence/ 与 reports/ 下未找到任何文件（runDir=$runDir）" }
    $runResult = New-ManifestEntryList -BaseDir $runDir -FullPaths @($runFullPaths) -ForbidSecrets

    $sbRun = [System.Text.StringBuilder]::new()
    [void]$sbRun.AppendLine('# SHA-256 清单（运行侧证据）')
    [void]$sbRun.AppendLine("# generatedAt: $generatedAt")
    [void]$sbRun.AppendLine("# runId: $RunId")
    [void]$sbRun.AppendLine("# baseDir: $runDir")
    [void]$sbRun.AppendLine('# scope: evidence/ 与 reports/ 下全部文件（递归）')
    [void]$sbRun.AppendLine('# format: <relativePath>\t<bytes>\t<sha256-lowercase>（每行一条，按相对路径排序）')
    [void]$sbRun.AppendLine('# excluded: 任意层级 secrets/ 目录；凭据类 *.cnf/*.env/*.pem/*.key（不读取、不哈希）；不跟随符号链接/重解析点；清单自身（evidence/SHA256SUMS.txt 及本次输出文件）；运行控制台日志 manifest-console.log（防自引用）')
    [void]$sbRun.AppendLine("# actualExcludedDirs: $(Format-ExclusionList -Items @($runPruned))")
    [void]$sbRun.AppendLine("# actualExcludedFiles: $(Format-ExclusionList -Items @($runSkipped))")
    [void]$sbRun.AppendLine("# files: $($runResult.Entries.Count); bytes: $($runResult.TotalBytes)")
    [void]$sbRun.AppendLine('#')
    foreach ($e in $runResult.Entries) {
        [void]$sbRun.AppendLine("$($e.Rel)`t$($e.Bytes)`t$($e.Sha256)")
    }
    Write-QaLog "运行侧：$($runResult.Entries.Count) 个文件，$($runResult.TotalBytes) 字节" 'OK'

    # 4) 原子落盘
    Write-ManifestFile -Path $repoOutFull -Text $sbRepo.ToString()
    Write-ManifestFile -Path $runOutFull -Text $sbRun.ToString()
    Write-QaLog "仓库侧清单: $repoOutFull" 'OK'
    Write-QaLog "运行侧清单: $runOutFull" 'OK'
    Write-QaLog "完成：仅写入上述两份清单；未删除/未改写任何其他文件；未读取 secrets 目录。" 'OK'
    $script:ManifestExit = 0
} catch {
    Write-QaLog "manifest 失败: $($_.Exception.Message)" 'FAIL'
    $script:ManifestExit = 1
}

exit $script:ManifestExit
