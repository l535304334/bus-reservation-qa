#requires -Version 7.0
<#
share-scan.ps1 — 分享 / 发布前的只读敏感信息扫描（凭据、手机号、本机用户路径）。

只读约定：仅读取待分享内容并计算/匹配正则；不修改、不删除任何文件；绝不进入 secrets/ 目录，
绝不读取或输出凭据文件内容（*.cnf/*.env/*.pem/*.key 按扩展名跳过）。命中内容不打印原文，只输出
文件:行号与模式名，避免二次泄露。

用法：
  pwsh -NoProfile -File scripts\share-scan.ps1 [-Path <path>...] [-RunId <id>] [-RunsRoot <path>]
       [-IncludeAcceptance] [-AllowLocalPaths] [-Out <file>] [-MaxFindings <n>]

默认目标（未指定 -Path/-RunId）：发布仓库内容
  = reservation-qa/**（排除 target/、evidence/、reports/、secrets/、依赖/IDE 目录与凭据类文件）
    + 项目根级发布文件 README.md、LICENSE、.gitignore、.github/workflows/ci.yml。
-RunId <id>        追加运行实例 <RunsRoot>\<id>（扫描 evidence/、reports/、instance.json 等；跳过 secrets/）。
-RunsRoot <path>   运行根（默认 $env:USERPROFILE\karate-qa-runs，与 _common.ps1 一致）。
-Path <path>...    追加任意文件/目录（如运行目录、本地归档）；可多次/多个。
-IncludeAcceptance 追加项目根 _local_archive/acceptance-reports/（存在时）。
-AllowLocalPaths   本机用户路径命中只作提示、不计失败（用于本机运行目录/验收报告等不外发产物）；
                   凭据/手机号命中仍计失败。
-Out <file>        同时把完整输出写入该文件（UTF-8，无 BOM）。
-MaxFindings <n>   每个目标每类模式最多列出的明细条数（默认 10；总数始终统计）。

扫描模式（逐行正则）：
  private-key  BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY      （PEM 私钥）
  bcrypt       \$2[aby]\$\d{2}\$[./A-Za-z0-9]{20,}        （bcrypt 哈希）
  jwt          eyJ[A-Za-z0-9\-_]{10,}\.[A-Za-z0-9\-_]{10,}
  bearer       (?i)\bBearer\s+[A-Za-z0-9\-_\.=]{10,}      （Bearer token 值）
  cnphone      (?<![0-9A-Za-z])1[3-9]\d{9}(?![0-9A-Za-z]) （中国大陆手机号；要求前后非字母数字，
                                                            避免把 SHA-256 十六进制串中的 11 位数字串误判为手机号）
  userpath     <盘符>:\Users\<用户名> 或 /Users/<用户名>（本机用户目录路径）

限制：仅按已知格式正则扫描，无法发现“无固定格式的已知明文口令”；如需更严格，可另行把
secrets 中的值以内存方式对照（本脚本按约定不读取 secrets）。

退出码：0=通过（无敏感命中；或仅本机路径命中且已 -AllowLocalPaths）；1=发现敏感信息；2=参数/路径错误。
#>
[CmdletBinding()]
param(
  [string[]]$Path = @(),
  [string]$RunId = '',
  [string]$RunsRoot = '',
  [switch]$IncludeAcceptance,
  [switch]$AllowLocalPaths,
  [string]$Out = '',
  [int]$MaxFindings = 10
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }
try { $OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }

. (Join-Path $PSScriptRoot '_common.ps1')

$script:ShareScanExit = 2
$script:Lines = [System.Collections.Generic.List[string]]::new()
function Emit([string]$Text) { $script:Lines.Add($Text); Write-Host $Text }

# 模式定义（顺序 = 报告顺序）
$rxUserPath = '[A-Za-z]:\\Users\\[^\\\s<>|]+|/' + 'Users/[^/\s<>|]+'
$script:Patterns = @(
  [pscustomobject]@{ Name = 'private-key'; Kind = 'secret'; Regex = [regex]::new('BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY', [System.Text.RegularExpressions.RegexOptions]::Compiled) },
  [pscustomobject]@{ Name = 'bcrypt'; Kind = 'secret'; Regex = [regex]::new('\$2[aby]\$\d{2}\$[./A-Za-z0-9]{20,}', [System.Text.RegularExpressions.RegexOptions]::Compiled) },
  [pscustomobject]@{ Name = 'jwt'; Kind = 'secret'; Regex = [regex]::new('eyJ[A-Za-z0-9\-_]{10,}\.[A-Za-z0-9\-_]{10,}', [System.Text.RegularExpressions.RegexOptions]::Compiled) },
  [pscustomobject]@{ Name = 'bearer'; Kind = 'secret'; Regex = [regex]::new('(?i)\bBearer\s+[A-Za-z0-9\-_\.=]{10,}', [System.Text.RegularExpressions.RegexOptions]::Compiled) },
[pscustomobject]@{ Name = 'cnphone'; Kind = 'secret'; Regex = [regex]::new('(?<![0-9A-Za-z])1[3-9]\d{9}(?![0-9A-Za-z])', [System.Text.RegularExpressions.RegexOptions]::Compiled) },
  [pscustomobject]@{ Name = 'userpath'; Kind = 'localpath'; Regex = [regex]::new($rxUserPath, [System.Text.RegularExpressions.RegexOptions]::Compiled) }
)
$script:CredentialExt = @('.cnf', '.env', '.pem', '.key')
$script:MaxBytes = 8 * 1024 * 1024

function Get-FullPathSafe([string]$P) {
  $expanded = [Environment]::ExpandEnvironmentVariables($P)
  if (-not [System.IO.Path]::IsPathRooted($expanded)) { $expanded = Join-Path (Get-Location).Path $expanded }
  return ([System.IO.Path]::GetFullPath($expanded)).TrimEnd('\')
}
function Get-RelPathSafe([string]$BaseDir, [string]$FullPath) {
  $base = ([System.IO.Path]::GetFullPath($BaseDir)).TrimEnd('\')
  $full = [System.IO.Path]::GetFullPath($FullPath)
  if ($full.StartsWith($base + '\', [System.StringComparison]::OrdinalIgnoreCase)) { return $full.Substring($base.Length + 1).Replace('\', '/') }
  return [System.IO.Path]::GetFileName($full)
}

# 递归枚举文件：跳过 .git/secrets 与指定目录；不跟随重解析点
function Get-ScanFiles {
  param(
    [Parameter(Mandatory)][string]$BaseDir,
    [Parameter(Mandatory)][string]$StartDir,
    [string[]]$PruneDirNames = @(),
    [string[]]$PruneDirPaths = @()
  )
  $files = [System.Collections.Generic.List[string]]::new()
  $prunedDirs = [System.Collections.Generic.List[string]]::new()
  $skippedCred = [System.Collections.Generic.List[string]]::new()
  $skippedOther = [System.Collections.Generic.List[string]]::new()
  $stack = [System.Collections.Generic.Stack[string]]::new()
  $stack.Push($StartDir)
  $pruneAll = @('.git', 'secrets') + @($PruneDirNames)
  while ($stack.Count -gt 0) {
    $dir = $stack.Pop()
    foreach ($sd in @(Get-ChildItem -LiteralPath $dir -Directory -Force -ErrorAction Stop | Sort-Object Name)) {
      $relDir = Get-RelPathSafe -BaseDir $BaseDir -FullPath $sd.FullName
      if ($pruneAll -contains $sd.Name) { [void]$prunedDirs.Add($relDir + '/'); continue }
      if (($sd.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { [void]$prunedDirs.Add($relDir + '/ (重解析点)'); continue }
      $skipByPath = $false
      foreach ($pp in $PruneDirPaths) { if ($sd.FullName.TrimEnd('\').Equals($pp.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) { $skipByPath = $true; break } }
      if ($skipByPath) { [void]$prunedDirs.Add($relDir + '/'); continue }
      $stack.Push($sd.FullName)
    }
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Force -ErrorAction Stop | Sort-Object Name)) {
      $rel = Get-RelPathSafe -BaseDir $BaseDir -FullPath $f.FullName
      if (($f.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { [void]$skippedOther.Add($rel + ' (重解析点)'); continue }
      if ($script:CredentialExt -contains $f.Extension.ToLowerInvariant() -or $f.Name -ieq 'id_rsa' -or $f.Name -ieq 'id_ed25519') { [void]$skippedCred.Add($rel); continue }
      [void]$files.Add($f.FullName)
    }
  }
  return [pscustomobject]@{ Files = @($files); PrunedDirs = @($prunedDirs); SkippedCred = @($skippedCred); SkippedOther = @($skippedOther) }
}

# 单文件扫描：返回命中列表
function Scan-FileText {
  param([Parameter(Mandatory)][string]$FullPath, [Parameter(Mandatory)][string]$RelPath)
  $hits = [System.Collections.Generic.List[object]]::new()
  $fi = [System.IO.FileInfo]::new($FullPath)
  if ($fi.Length -gt $script:MaxBytes) { return [pscustomobject]@{ Status = 'large'; Hits = @(); Bytes = $fi.Length } }
  $bytes = [System.IO.File]::ReadAllBytes($FullPath)
  # 二进制判定：前 8KB 含 NUL 字节
  $probe = [Math]::Min($bytes.Length, 8192)
  for ($i = 0; $i -lt $probe; $i++) { if ($bytes[$i] -eq 0) { return [pscustomobject]@{ Status = 'binary'; Hits = @(); Bytes = $fi.Length } } }
  $text = Convert-BytesToText -Bytes $bytes
  $lineNo = 0
  foreach ($line in ($text -split "`r?`n")) {
    $lineNo++
    foreach ($pat in $script:Patterns) {
      if ($pat.Regex.IsMatch($line)) {
        $m = $pat.Regex.Match($line)
        [void]$hits.Add([pscustomobject]@{ Pattern = $pat.Name; Kind = $pat.Kind; RelPath = $RelPath; Line = $lineNo; Length = $m.Length })
      }
    }
  }
  return [pscustomobject]@{ Status = 'ok'; Hits = @($hits); Bytes = $fi.Length }
}

try {
  Emit '=== 分享前敏感信息扫描（只读；不读取 secrets/ 与凭据文件） ==='
  Emit ("时间: {0}" -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz'))

  # ---- 目标解析 ----
  $targets = [System.Collections.Generic.List[object]]::new()
  $repoDir = Join-Path $script:QaRepoRoot ''
  $repoDir = ([System.IO.Path]::GetFullPath($script:QaRepoRoot)).TrimEnd('\')
  $projectRoot = ([System.IO.Path]::GetFullPath((Split-Path -Parent $repoDir))).TrimEnd('\')

  $addRepo = $false
  $addRun = $false
  $addAcceptance = [bool]$IncludeAcceptance
  if ($Path.Count -eq 0 -and -not $RunId) { $addRepo = $true }
  if ($addRepo -or ($Path.Count -eq 0 -and -not $RunId)) {
    if ($addRepo) {
      if (Test-Path -LiteralPath $repoDir -PathType Container) {
        [void]$targets.Add([pscustomobject]@{ Label = '仓库：reservation-qa（发布内容）'; BaseDir = $repoDir; StartDir = $repoDir; ExtraPrune = @('target', 'evidence', 'reports'); IsRepo = $true })
      } else { throw "reservation-qa 仓库根不存在: $repoDir" }
      foreach ($rootName in @('README.md', 'LICENSE', '.gitignore', '.github/workflows/ci.yml')) {
        $rf = Join-Path $projectRoot $rootName
        if (Test-Path -LiteralPath $rf -PathType Leaf) {
          [void]$targets.Add([pscustomobject]@{ Label = "仓库：根级文件 $rootName"; BaseDir = $projectRoot; StartPath = $rf; ExtraPrune = @(); IsRepo = $false })
        }
      }
    }
  }
  if ($RunId) {
    if (-not (Test-RunIdValid -RunId $RunId)) { throw "RunId 非法（要求 ^[a-z0-9][a-z0-9_]{2,31}$）: '$RunId'" }
    $rr = Resolve-RunsRootPath -RunsRoot $RunsRoot
    $runDir = Join-Path $rr $RunId
    if (-not (Test-Path -LiteralPath $runDir -PathType Container)) { throw "运行实例目录不存在: $runDir" }
    [void]$targets.Add([pscustomobject]@{ Label = "运行实例 $RunId（本机运行证据，跳过 secrets/）"; BaseDir = $runDir; StartDir = $runDir; ExtraPrune = @(); IsRepo = $false })
    $addRun = $true
  }
  foreach ($p in $Path) {
    if ([string]::IsNullOrWhiteSpace($p)) { continue }
    $fp = Get-FullPathSafe -P $p
    if (-not (Test-Path -LiteralPath $fp)) { throw "扫描路径不存在: $p" }
    if (Test-Path -LiteralPath $fp -PathType Container) {
      [void]$targets.Add([pscustomobject]@{ Label = "路径：$p"; BaseDir = $fp; StartDir = $fp; ExtraPrune = @(); IsRepo = $false })
    } else {
      [void]$targets.Add([pscustomobject]@{ Label = "文件：$p"; BaseDir = (Split-Path -Parent $fp); StartPath = $fp; ExtraPrune = @(); IsRepo = $false })
    }
  }
  $accDir = Join-Path $projectRoot '_local_archive\acceptance-reports'
  if ($addAcceptance) {
    if (Test-Path -LiteralPath $accDir -PathType Container) {
      [void]$targets.Add([pscustomobject]@{ Label = '本地归档报告（_local_archive/acceptance-reports，不随仓库分发）'; BaseDir = $accDir; StartDir = $accDir; ExtraPrune = @(); IsRepo = $false })
    } else {
      Emit '[提示] 未找到 _local_archive/acceptance-reports/，跳过 -IncludeAcceptance'
    }
  }
  if ($targets.Count -eq 0) { throw '没有可扫描的目标（请检查 -Path/-RunId）' }

  $totalScanned = 0; $totalSecret = 0; $totalLocal = 0
  $totalBinary = 0; $totalLarge = 0; $totalCredSkipped = 0
  $targetIndex = 0
  foreach ($t in $targets) {
    $targetIndex++
    Emit ''
    Emit ("== 目标 {0}/{1}: {2} ==" -f $targetIndex, $targets.Count, $t.Label)
    $scanFiles = [System.Collections.Generic.List[string]]::new()
    $pruned = [System.Collections.Generic.List[string]]::new()
    $cred = [System.Collections.Generic.List[string]]::new()
    $other = [System.Collections.Generic.List[string]]::new()
    if ($t.PSObject.Properties['StartPath'] -and $t.StartPath) {
      $scanFiles.Add([string]$t.StartPath)
      Emit ("   路径: {0}（单文件）" -f $t.StartPath)
    } else {
      $w = Get-ScanFiles -BaseDir $t.BaseDir -StartDir $t.StartDir -PruneDirNames @($t.ExtraPrune)
      foreach ($f in $w.Files) { [void]$scanFiles.Add([string]$f) }
      foreach ($x in $w.PrunedDirs) { [void]$pruned.Add([string]$x) }
      foreach ($x in $w.SkippedCred) { [void]$cred.Add([string]$x) }
      foreach ($x in $w.SkippedOther) { [void]$other.Add([string]$x) }
      Emit ("   路径: {0}" -f $t.StartDir)
    }
    $hits = [System.Collections.Generic.List[object]]::new()
    $scanned = 0; $bin = 0; $large = 0
    foreach ($f in $scanFiles) {
      $rel = Get-RelPathSafe -BaseDir $t.BaseDir -FullPath $f
      $r = Scan-FileText -FullPath $f -RelPath $rel
      if ($r.Status -eq 'binary') { $bin++; continue }
      if ($r.Status -eq 'large') { $large++; continue }
      $scanned++
      foreach ($h in $r.Hits) { [void]$hits.Add($h) }
    }
    $secretHits = @($hits | Where-Object { $_.Kind -eq 'secret' })
    $localHits = @($hits | Where-Object { $_.Kind -eq 'localpath' })
    Emit ("   文件: 扫描 {0}；跳过 二进制 {1}、超大(>8MB) {2}、凭据类 {3}；排除目录 {4}" -f $scanned, $bin, $large, $cred.Count, $(if ($pruned.Count -gt 0) { ($pruned -join '、') } else { '（无）' }))
    if ($other.Count -gt 0) { Emit ("   其他跳过: {0}" -f (($other | Select-Object -First 6) -join '、')) }
    # 按模式统计与明细
    foreach ($pat in $script:Patterns) {
      $ph = @($hits | Where-Object { $_.Pattern -eq $pat.Name })
      if ($ph.Count -eq 0) { Emit ("   [OK]   {0,-12} 0 处" -f $pat.Name); continue }
      $tag = if ($pat.Kind -eq 'localpath' -and $AllowLocalPaths) { '提示' } elseif ($pat.Kind -eq 'localpath') { '命中' } else { '命中' }
      Emit ("   [{0}] {1,-12} {2} 处（明细只列路径:行号，不输出原文）" -f $tag, $pat.Name, $ph.Count)
      foreach ($h in ($ph | Select-Object -First $MaxFindings)) {
        Emit ("          {0}:{1}（命中长度 {2}）" -f $h.RelPath, $h.Line, $h.Length)
      }
      if ($ph.Count -gt $MaxFindings) { Emit ("          …… 其余 {0} 处省略" -f ($ph.Count - $MaxFindings)) }
    }
    $totalScanned += $scanned; $totalSecret += $secretHits.Count; $totalLocal += $localHits.Count
    $totalBinary += $bin; $totalLarge += $large; $totalCredSkipped += $cred.Count
  }

  Emit ''
  Emit '=== 汇总 ==='
  Emit ("  目标 {0} 个；扫描文件 {1} 个（跳过二进制 {2}、超大 {3}、凭据类 {4}）" -f $targets.Count, $totalScanned, $totalBinary, $totalLarge, $totalCredSkipped)
  Emit ("  凭据/手机号类命中（private-key/bcrypt/jwt/bearer/cnphone）: {0} 处" -f $totalSecret)
  Emit ("  本机用户路径命中（userpath）: {0} 处{1}" -f $totalLocal, $(if ($AllowLocalPaths) { '（-AllowLocalPaths：仅提示，不计失败）' } else { '' }))
  $failed = ($totalSecret -gt 0) -or (($totalLocal -gt 0) -and (-not $AllowLocalPaths))
  if ($failed) {
    Emit '  结果: FAIL（存在不应分享的敏感信息；请清理/脱敏后复扫）'
    $script:ShareScanExit = 1
  } else {
    Emit '  结果: PASS（未发现凭据/手机号类敏感信息；本机路径检查通过或已声明允许）'
    $script:ShareScanExit = 0
  }

  if ($Out) {
    $outFull = Get-FullPathSafe -P $Out
    $outDir = Split-Path -Parent $outFull
    if (-not (Test-Path -LiteralPath $outDir -PathType Container)) { [void](New-Item -ItemType Directory -Path $outDir -Force) }
    [System.IO.File]::WriteAllText($outFull, (($script:Lines -join "`n") + "`n"), [System.Text.UTF8Encoding]::new($false))
    Write-Host ("（输出已写入: {0}）" -f $outFull)
  }
} catch {
  Write-Host ("[FAIL] share-scan 失败: {0}" -f $_.Exception.Message) -ForegroundColor Red
  $script:ShareScanExit = 2
}

exit $script:ShareScanExit
