#requires -Version 7.0
<#
公共函数库（由 preflight.ps1 / start.ps1 / stop.ps1 / verify.ps1 / replay.ps1 点源加载）。
约定：
- 不打印、不落盘任何密码明文；密码只写入 <run>/secrets/*.cnf 与 secrets/run.env。
- 所有固定端口仅绑定 127.0.0.1：MySQL 13316、Redis 16389、后端 18088、测试转发器 18089。
- 运行根默认 $env:USERPROFILE\karate-qa-runs（ASCII、无空格、仓库外）。
- 脚本面向 PowerShell 7+（pwsh）；所有原生进程调用都走 Invoke-QaProcess 并检查退出码。
#>

Set-StrictMode -Version Latest

# ---------------- 路径与常量 ----------------
$script:QaScriptsDir      = $PSScriptRoot
$script:QaRepoRoot        = Split-Path -Parent $PSScriptRoot
$script:QaProjectRoot     = Split-Path -Parent $script:QaRepoRoot
$script:QaUpstreamRoot    = Join-Path $script:QaProjectRoot 'jiangnan-travel'
$script:QaUpstreamInner   = Join-Path $script:QaUpstreamRoot 'jiangnan-travel'
$script:QaUpstreamPom     = Join-Path $script:QaUpstreamInner 'pom.xml'
$script:QaUpstreamJar     = Join-Path $script:QaUpstreamInner 'target\jiangnan-travel-1.0.0-SNAPSHOT.jar'
$script:QaUpstreamSqlDir  = Join-Path $script:QaUpstreamInner 'src\main\resources\sql'
$script:QaUpstreamTestsDir = Join-Path $script:QaUpstreamRoot 'tests'
$script:QaRepoPom         = Join-Path $script:QaRepoRoot 'pom.xml'
$script:QaDefaultRunsRoot = Join-Path $env:USERPROFILE 'karate-qa-runs'

$script:QaPortMySql = 13316
$script:QaPortRedis = 16389
$script:QaPortApi   = 18088
$script:QaPortRelay = 18089

$script:QaSqlOrder = @(
    'init.sql',
    'seed_data.sql',
    'migration_v1.1.sql',
    'migration_v1.2.sql',
    'migration_state_machine.sql',
    'migration_optimize.sql',
    'migration_runtime_schema.sql',
    'migration_order_consistency.sql'
)
$script:QaExpectedTableCount = 34
# 库名为 qa_<runId>_unit / qa_<runId>_it，上游夹具守卫要求匹配 ^qa_[a-z0-9_]+$（小写、无连字符），
# 因此 RunId 必须小写且仅含字母/数字/下划线；用 -cmatch 保证大小写敏感。
$script:QaRunIdPattern = '^[a-z0-9][a-z0-9_]{2,31}$'
$script:QaLogFile = $null

# ---------------- 日志 ----------------
function Set-QaLogFile {
    param([string]$Path)
    $script:QaLogFile = $Path
    if ($Path) {
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    }
}

function Write-QaLog {
    param(
        [Parameter(Mandatory, Position = 0)][string]$Message,
        [Parameter(Position = 1)][ValidateSet('INFO', 'STEP', 'OK', 'WARN', 'FAIL')][string]$Level = 'INFO'
    )
    $ts = (Get-Date).ToString('HH:mm:ss')
    $line = "[$ts] [$Level] $Message"
    $color = switch ($Level) {
        'FAIL' { 'Red' }
        'WARN' { 'Yellow' }
        'OK'   { 'Green' }
        'STEP' { 'Cyan' }
        default { 'Gray' }
    }
    Write-Host $line -ForegroundColor $color
    if ($script:QaLogFile) {
        try { Add-Content -LiteralPath $script:QaLogFile -Value $line -Encoding utf8 } catch { }
    }
}

function Write-QaStep {
    param([Parameter(Mandatory)][string]$Title)
    Write-QaLog ("=" * 8 + ' ' + $Title + ' ' + '=' * 8) 'STEP'
}

function Write-QaBanner {
    param([Parameter(Mandatory)][string]$Text)
    Write-Host ''
    Write-Host ('#' * 72) -ForegroundColor DarkCyan
    Write-Host ("# $Text") -ForegroundColor Cyan
    Write-Host ('#' * 72) -ForegroundColor DarkCyan
}

function Convert-BytesToText {
    param([byte[]]$Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return '' }
    try {
        $strict = [System.Text.UTF8Encoding]::new($false, $true)
        return $strict.GetString($Bytes)
    } catch {
        try { return [System.Text.Encoding]::GetEncoding(936).GetString($Bytes) }
        catch { return [System.Text.Encoding]::UTF8.GetString($Bytes) }
    }
}

function Read-LogText {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        return (Convert-BytesToText -Bytes $bytes)
    } catch { return '' }
}

function Show-LogTail {
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$Lines = 40,
        [string]$Title = '日志尾部'
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        Write-Host "  （日志不存在：$Path）" -ForegroundColor Yellow
        return
    }
    $text = Read-LogText -Path $Path
    $all = @($text -split "`r?`n")
    $tail = @($all | Select-Object -Last $Lines)
    Write-Host "----- $Title : $Path -----" -ForegroundColor DarkYellow
    foreach ($l in $tail) { Write-Host "  $l" -ForegroundColor DarkGray }
    Write-Host '----- 日志尾部结束 -----' -ForegroundColor DarkYellow
}

# ---------------- 日志脱敏（P3-09） ----------------
function Protect-QaLogFile {
    <#
    对已落盘的日志文件做敏感信息脱敏（幂等，可重复调用）。
    规则（按顺序应用）：
      - 私钥块（-----BEGIN ... PRIVATE KEY----- ... -----END ... PRIVATE KEY-----）→ [REDACTED_PRIVATE_KEY]
      - bcrypt 哈希（$2a$/$2b$/$2y$ + 20 位以上 base64）→ [REDACTED_BCRYPT]
      - Bearer token（Bearer 后接 10 位以上 token）→ Bearer [REDACTED_TOKEN]
      - JWT（eyJ 开头的三段式）→ [REDACTED_JWT]
      - 11 位手机号（1[3-9] 开头、前后不接其他数字）→ 保留前 3 后 4，中间 4 位打码（如 138****1001）
    以 UTF-8（无 BOM）写回，保留原换行；文件不存在时静默返回。
    返回：[pscustomobject]@{ Path; Changed; Phone; Bcrypt; Token; Jwt; PrivateKey }（各为实际替换处数；脱敏后重扫为 0）。
    #>
    param([Parameter(Mandatory)][string]$Path)
    $result = [pscustomobject][ordered]@{
        Path = $Path; Changed = $false; Phone = 0; Bcrypt = 0; Token = 0; Jwt = 0; PrivateKey = 0
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $result }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -eq 0) { return $result }
    $text = Convert-BytesToText -Bytes $bytes
    $orig = $text

    $m = [regex]::Matches($text, '-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----')
    $result.PrivateKey = $m.Count
    if ($m.Count -gt 0) { $text = [regex]::Replace($text, '-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----', '[REDACTED_PRIVATE_KEY]') }

    $m = [regex]::Matches($text, '\$2[aby]\$\d{2}\$[./A-Za-z0-9]{20,}')
    $result.Bcrypt = $m.Count
    if ($m.Count -gt 0) { $text = [regex]::Replace($text, '\$2[aby]\$\d{2}\$[./A-Za-z0-9]{20,}', '[REDACTED_BCRYPT]') }

    $m = [regex]::Matches($text, '(?i)Bearer\s+[A-Za-z0-9\-_.~+/=]{10,}')
    $result.Token = $m.Count
    if ($m.Count -gt 0) { $text = [regex]::Replace($text, '(?i)Bearer\s+[A-Za-z0-9\-_.~+/=]{10,}', 'Bearer [REDACTED_TOKEN]') }

    $m = [regex]::Matches($text, '\beyJ[A-Za-z0-9\-_]{8,}\.[A-Za-z0-9\-_]{8,}\.[A-Za-z0-9\-_]{8,}')
    $result.Jwt = $m.Count
    if ($m.Count -gt 0) { $text = [regex]::Replace($text, '\beyJ[A-Za-z0-9\-_]{8,}\.[A-Za-z0-9\-_]{8,}\.[A-Za-z0-9\-_]{8,}', '[REDACTED_JWT]') }

    $m = [regex]::Matches($text, '(?<!\d)(1[3-9]\d)\d{4}(\d{4})(?!\d)')
    $result.Phone = $m.Count
    if ($m.Count -gt 0) { $text = [regex]::Replace($text, '(?<!\d)(1[3-9]\d)\d{4}(\d{4})(?!\d)', '$1****$2') }

    if ($text -ne $orig) {
        [System.IO.File]::WriteAllText($Path, $text, [System.Text.UTF8Encoding]::new($false))
        $result.Changed = $true
    }
    return $result
}

# ---------------- 路径/参数校验 ----------------
function Resolve-RunsRootPath {
    param([string]$RunsRoot)
    if ([string]::IsNullOrWhiteSpace($RunsRoot)) { $RunsRoot = $script:QaDefaultRunsRoot }
    $expanded = [Environment]::ExpandEnvironmentVariables($RunsRoot)
    if (-not [System.IO.Path]::IsPathRooted($expanded)) {
        $expanded = Join-Path (Get-Location).Path $expanded
    }
    try { $full = [System.IO.Path]::GetFullPath($expanded) } catch { throw "运行根路径非法: $RunsRoot" }
    return $full.TrimEnd('\')
}

function Test-RunIdValid {
    param([string]$RunId)
    if ([string]::IsNullOrEmpty($RunId)) { return $false }
    return ($RunId -cmatch $script:QaRunIdPattern)
}

function Test-AsciiNoSpace {
    param([Parameter(Mandatory)][string]$Path)
    foreach ($ch in $Path.ToCharArray()) {
        $code = [int]$ch
        if ($code -lt 33 -or $code -gt 126) { return $false }
    }
    return $true
}

function Test-PathInside {
    param([Parameter(Mandatory)][string]$Child,[Parameter(Mandatory)][string]$Parent)
    $c = [System.IO.Path]::GetFullPath($Child).TrimEnd('\')
    $p = [System.IO.Path]::GetFullPath($Parent).TrimEnd('\')
    if ($c.Equals($p, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $c.StartsWith($p + '\', [System.StringComparison]::OrdinalIgnoreCase)
}

function New-RandomHex {
    param([int]$Bytes = 24)
    $buf = [byte[]]::new($Bytes)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($buf)
    return ([System.BitConverter]::ToString($buf) -replace '-', '').ToLowerInvariant()
}

function New-InstanceUuid {
    return [System.Guid]::NewGuid().ToString()
}

# ---------------- ACL / 文件 ----------------
function Set-PrivateAcl {
    # 仅当前用户 + SYSTEM + Administrators；移除继承。文件与目录均可用。
    param([Parameter(Mandatory)][string]$Path,[switch]$Directory)
    if (-not (Test-Path -LiteralPath $Path)) { throw "ACL 目标不存在: $Path" }
    $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $perm = if ($Directory) { "(OI)(CI)F" } else { "F" }
    $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
    $aclArgs = @(
        $Path, '/inheritance:r',
        '/grant:r', "*${sid}:${perm}",
        '/grant:r', "*S-1-5-18:${perm}",
        '/grant:r', "*S-1-5-32-544:${perm}",
        '/Q'
    )
    $r = Invoke-QaProcess -FilePath $icacls -Arguments $aclArgs -TimeoutSeconds 60 -NoLog
    if ($r.ExitCode -ne 0) { throw "icacls 失败 (exit=$($r.ExitCode)): $Path" }
}

function Write-PrivateFile {
    # 写入 UTF-8(无 BOM) 文本并施加仅当前用户/SYSTEM/Administrators 的 ACL。
    param([Parameter(Mandatory)][string]$Path,[Parameter(Mandatory)][AllowEmptyString()][string]$Content)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
    Set-PrivateAcl -Path $Path
}

function Read-EnvFile {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "env 文件不存在: $Path" }
    $map = [ordered]@{}
    foreach ($raw in (Get-Content -LiteralPath $Path -Encoding utf8)) {
        $line = ([string]$raw).Trim()
        if (-not $line -or $line.StartsWith('#')) { continue }
        $idx = $line.IndexOf('=')
        if ($idx -lt 1) { throw "env 文件行格式错误: $Path" }
        $k = $line.Substring(0, $idx).Trim()
        $v = $line.Substring($idx + 1)
        $map[$k] = $v
    }
    return $map
}

function Write-EnvFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Map
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($k in $Map.Keys) { $lines.Add("$k=$($Map[$k])") }
    [System.IO.File]::WriteAllLines($Path, $lines.ToArray(), [System.Text.UTF8Encoding]::new($false))
    Set-PrivateAcl -Path $Path
}

function Read-JsonFile {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "JSON 文件不存在: $Path" }
    return (Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Json)
}

function Write-JsonFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Object,
        [int]$Depth = 10
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $json = $Object | ConvertTo-Json -Depth $Depth
    [System.IO.File]::WriteAllText($Path, $json + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
}

function Get-StringSha256 {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        return ([System.BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

function Get-FileSha256 {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# ---------------- 端口 / HTTP ----------------
function Get-PortListeners {
    param([Parameter(Mandatory)][int]$Port)
    $result = @()
    try {
        $conns = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
        foreach ($c in @($conns)) {
            if ($null -ne $c -and $c.OwningProcess) {
                $result += [pscustomobject]@{
                    Port      = $Port
                    Address   = [string]$c.LocalAddress
                    ProcessId = [int]$c.OwningProcess
                    Name      = ''
                }
            }
        }
    } catch { }
    if ($result.Count -eq 0) {
        try {
            $lines = & netstat.exe -ano -p tcp 2>$null
            foreach ($l in @($lines)) {
                if ([string]$l -match "^\s*TCP\s+(\S+):$Port\s+\S+\s+LISTENING\s+(\d+)\s*$") {
                    $result += [pscustomobject]@{ Port = $Port; Address = $Matches[1]; ProcessId = [int]$Matches[2]; Name = '' }
                }
            }
        } catch { }
    }
    foreach ($item in $result) {
        if (-not $item.Name) {
            try { $item.Name = [string](Get-Process -Id $item.ProcessId -ErrorAction SilentlyContinue).ProcessName } catch { }
        }
    }
    return $result
}

function Test-TcpPort {
    param([int]$Port,[string]$HostName = '127.0.0.1',[int]$TimeoutMs = 500)
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $iar = $client.BeginConnect($HostName, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $false }
        $client.EndConnect($iar)
        return $true
    } catch { return $false } finally { $client.Dispose() }
}

function Get-HttpProbe {
    param([Parameter(Mandatory)][string]$Url,[int]$TimeoutSec = 5)
    $result = [ordered]@{ Ok = $false; StatusCode = 0; Body = ''; Error = ''; ContentType = '' }
    $handler = [System.Net.Http.HttpClientHandler]::new()
    $client = [System.Net.Http.HttpClient]::new($handler)
    try {
        $client.Timeout = [TimeSpan]::FromSeconds([Math]::Max(1, $TimeoutSec))
        $resp = $client.GetAsync($Url).GetAwaiter().GetResult()
        $result.StatusCode = [int]$resp.StatusCode
        $result.Body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $result.ContentType = [string]$resp.Content.Headers.ContentType
        $result.Ok = ($resp.StatusCode -eq [System.Net.HttpStatusCode]::OK)
    } catch {
        $result.Error = $_.Exception.Message
    } finally {
        $client.Dispose()
        $handler.Dispose()
    }
    return $result
}

function Test-BackendReady {
    # 契约：GET /api/bus-line/list 返回 HTTP 200 且响应体为 JSON。
    param([int]$Port = 18088,[int]$TimeoutSec = 5)
    $probe = Get-HttpProbe -Url "http://127.0.0.1:$Port/api/bus-line/list" -TimeoutSec $TimeoutSec
    if (-not $probe.Ok) { return $false }
    try {
        $null = $probe.Body | ConvertFrom-Json
        return $true
    } catch { return $false }
}

# ---------------- 工具探测 ----------------
function Resolve-QaExecutable {
    param([string[]]$Candidates = @(),[string]$CommandName)
    foreach ($c in @($Candidates)) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return (Resolve-Path -LiteralPath $c).Path }
    }
    if ($CommandName) {
        $cmd = Get-Command -Name $CommandName -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd -and $cmd.Source) { return [string]$cmd.Source }
    }
    return $null
}

function Resolve-Maven {
    $cands = @()
    $cmd = Get-Command -Name 'mvn' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd -and $cmd.Source) { $cands += [string]$cmd.Source }
    if ($env:MAVEN_HOME) { $cands += (Join-Path $env:MAVEN_HOME 'bin\mvn.cmd') }
    if ($env:M2_HOME) { $cands += (Join-Path $env:M2_HOME 'bin\mvn.cmd') }
    foreach ($d in @(Get-ChildItem 'C:\Code' -Filter 'apache-maven-*' -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
        $cands += (Join-Path $d.FullName 'bin\mvn.cmd')
    }
    $cands += 'C:\Code\apache-maven-3.9.14\bin\mvn.cmd'
    return Resolve-QaExecutable -Candidates $cands
}

function Resolve-Node {
    $cands = @()
    if ($env:NODE_HOME) { $cands += (Join-Path $env:NODE_HOME 'node.exe') }
    $cands += 'C:\Program Files\nodejs\node.exe'
    foreach ($c in @(Get-Command -Name 'node.exe' -All -ErrorAction SilentlyContinue)) {
        if ($c.Source) { $cands += [string]$c.Source }
    }
    foreach ($c in @(Get-Command -Name 'node' -All -ErrorAction SilentlyContinue)) {
        if ($c.Source -and ([string]$c.Source -notmatch '\.(cmd|bat|ps1)$')) { $cands += [string]$c.Source }
    }
    $exe = Resolve-QaExecutable -Candidates $cands
    if ($exe) { return $exe }
    $shim = Get-Command -Name 'node' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($shim -and $shim.Source) { return [string]$shim.Source }
    return $null
}

function Resolve-Java {
    $cands = @()
    if ($env:JAVA_HOME) { $cands += (Join-Path $env:JAVA_HOME 'bin\java.exe') }
    foreach ($c in @(Get-Command -Name 'java.exe' -All -ErrorAction SilentlyContinue)) {
        if ($c.Source) { $cands += [string]$c.Source }
    }
    return Resolve-QaExecutable -Candidates $cands -CommandName 'java'
}

function Resolve-MySqlBinaries {
    $bases = @()
    $srv = Get-Command -Name 'mysqld.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($srv -and $srv.Source) { $bases += (Split-Path -Parent (Split-Path -Parent ([string]$srv.Source))) }
    if ($env:MYSQL_HOME) { $bases += $env:MYSQL_HOME }
    foreach ($d in @(Get-ChildItem 'C:\MySQL' -Filter 'mysql-*' -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
        $bases += $d.FullName
    }
    $bases += 'C:\MySQL\mysql-8.0.42-winx64'
    foreach ($base in @($bases | Select-Object -Unique)) {
        if (-not $base) { continue }
        $bin = Join-Path $base 'bin'
        $m = @{
            MySqlD     = (Join-Path $bin 'mysqld.exe')
            MySql      = (Join-Path $bin 'mysql.exe')
            MySqlAdmin = (Join-Path $bin 'mysqladmin.exe')
        }
        if ((Test-Path -LiteralPath $m.MySqlD) -and (Test-Path -LiteralPath $m.MySql) -and (Test-Path -LiteralPath $m.MySqlAdmin)) {
            return [pscustomobject]@{
                Basedir    = (Resolve-Path -LiteralPath $base).Path
                MySqlD     = (Resolve-Path -LiteralPath $m.MySqlD).Path
                MySql      = (Resolve-Path -LiteralPath $m.MySql).Path
                MySqlAdmin = (Resolve-Path -LiteralPath $m.MySqlAdmin).Path
            }
        }
    }
    return $null
}

function Resolve-RedisBinaries {
    $dirs = @()
    $srv = Get-Command -Name 'redis-server.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($srv -and $srv.Source) { $dirs += (Split-Path -Parent ([string]$srv.Source)) }
    $cli = Get-Command -Name 'redis-cli.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cli -and $cli.Source) { $dirs += (Split-Path -Parent ([string]$cli.Source)) }
    $dirs += 'C:\Program Files\Redis'
    foreach ($d in @(Get-ChildItem 'C:\Program Files', 'C:\Program Files (x86)' -Filter 'Redis*' -Directory -ErrorAction SilentlyContinue)) {
        $dirs += $d.FullName
    }
    foreach ($dir in @($dirs | Select-Object -Unique)) {
        if (-not $dir) { continue }
        $s = Join-Path $dir 'redis-server.exe'
        $c = Join-Path $dir 'redis-cli.exe'
        if ((Test-Path -LiteralPath $s) -and (Test-Path -LiteralPath $c)) {
            return [pscustomobject]@{
                Server = (Resolve-Path -LiteralPath $s).Path
                Cli    = (Resolve-Path -LiteralPath $c).Path
            }
        }
    }
    return $null
}

function Get-ToolVersionText {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @('--version'),
        [int]$TimeoutSeconds = 30
    )
    $r = Invoke-QaProcess -FilePath $FilePath -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
    if ($r.ExitCode -ne 0 -and -not $r.Text) { return $null }
    return $r.Text
}

# ---------------- 原生进程调用 ----------------
function ConvertTo-WinArgString {
    param([string[]]$Arguments = @())
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($a in @($Arguments)) {
        if ($null -eq $a) { $parts.Add('""'); continue }
        $s = [string]$a
        if ($s.Length -eq 0) { $parts.Add('""'); continue }
        if ($s -notmatch '[\s"]') { $parts.Add($s); continue }
        $escaped = $s -replace '(\\*)"', '$1$1\"'
        $escaped = $escaped -replace '(\\+)$', '$1$1'
        $parts.Add('"' + $escaped + '"')
    }
    return ($parts -join ' ')
}

function Invoke-QaProcess {
    <#
    运行一个原生进程并等待结束，原始 stdout/stderr 字节写入 LogPath（不转码，避免 GBK/UTF-8 混合问题）。
    返回：ExitCode / TimedOut / DurationSec / LogPath / Text / StdOutText / StdErrText / CommandLine。
    #>
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [string]$WorkingDirectory,
        [hashtable]$Environment = @{},
        [string]$LogPath,
        [string]$StandardInputFile,
        [string]$StandardInputText,
        [int]$TimeoutSeconds = 300,
        [switch]$NoLog
    )
    $isCmd = $FilePath -match '\.(cmd|bat)$'
    $argText = ConvertTo-WinArgString -Arguments $Arguments
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    if ($isCmd) {
        $comspec = if ($env:ComSpec) { $env:ComSpec } else { 'cmd.exe' }
        $psi.FileName = $comspec
        $inner = '"' + $FilePath + '"'
        if ($argText) { $inner += ' ' + $argText }
        $psi.Arguments = '/d /s /c "' + $inner + '"'
    } else {
        $psi.FileName = $FilePath
        $psi.Arguments = $argText
    }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $useStdin = [bool]($StandardInputFile -or $StandardInputText)
    $psi.RedirectStandardInput = $useStdin
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    foreach ($k in @($Environment.Keys)) {
        $psi.EnvironmentVariables[[string]$k] = [string]$Environment[$k]
    }
    $cmdDisplay = $psi.FileName + ' ' + $psi.Arguments
    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $psi
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $outBytes = [byte[]]@()
    $errBytes = [byte[]]@()
    $timedOut = $false
    $exitCode = -1
    try {
        [void]$proc.Start()
        $outMs = [System.IO.MemoryStream]::new()
        $errMs = [System.IO.MemoryStream]::new()
        $outTask = $proc.StandardOutput.BaseStream.CopyToAsync($outMs)
        $errTask = $proc.StandardError.BaseStream.CopyToAsync($errMs)
        if ($useStdin) {
            try {
                if ($StandardInputFile) {
                    $inBytes = [System.IO.File]::ReadAllBytes($StandardInputFile)
                } else {
                    $inBytes = [System.Text.UTF8Encoding]::new($false).GetBytes($StandardInputText)
                }
                if ($inBytes.Length -gt 0) {
                    $proc.StandardInput.BaseStream.Write($inBytes, 0, $inBytes.Length)
                    $proc.StandardInput.BaseStream.Flush()
                }
            } catch { } finally {
                try { $proc.StandardInput.Close() } catch { }
            }
        }
        if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
            $timedOut = $true
            try { $proc.Kill($true) } catch { try { $proc.Kill() } catch { } }
            try { [void]$proc.WaitForExit(10000) } catch { }
        }
        try { [void]$outTask.Wait(8000) } catch { }
        try { [void]$errTask.Wait(8000) } catch { }
        $outBytes = $outMs.ToArray()
        $errBytes = $errMs.ToArray()
        if ($proc.HasExited) { $exitCode = $proc.ExitCode }
    } catch {
        $errText = $_.Exception.Message
        $errBytes = [System.Text.Encoding]::UTF8.GetBytes("[Invoke-QaProcess] " + $errText)
        if ($exitCode -eq -1) { $exitCode = 1 }
    } finally {
        $sw.Stop()
        try { $proc.Dispose() } catch { }
    }
    $outText = Convert-BytesToText -Bytes $outBytes
    $errText2 = Convert-BytesToText -Bytes $errBytes
    if ($LogPath -and -not $NoLog) {
        $dir = Split-Path -Parent $LogPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
        $fs = [System.IO.File]::Open($LogPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
        try {
            if ($outBytes.Length -gt 0) { $fs.Write($outBytes, 0, $outBytes.Length) }
            if ($errBytes.Length -gt 0) {
                if ($outBytes.Length -gt 0) { $fs.WriteByte(10) }
                $sep = [System.Text.Encoding]::ASCII.GetBytes("--- stderr ---`n")
                $fs.Write($sep, 0, $sep.Length)
                $fs.Write($errBytes, 0, $errBytes.Length)
            }
        } finally { $fs.Dispose() }
    }
    return [pscustomobject]@{
        ExitCode     = $exitCode
        TimedOut     = $timedOut
        DurationSec  = [Math]::Round($sw.Elapsed.TotalSeconds, 2)
        LogPath      = $LogPath
        CommandLine  = $cmdDisplay
        Text         = ($outText + $(if ($errText2) { "`n" + $errText2 } else { '' }))
        StdOutText   = $outText
        StdErrText   = $errText2
    }
}

function Initialize-QaDetachNative {
    # 编译一次 Win32 CreateProcessW 启动器，用于 P3-04：只把 stdin/stdout/stderr 三个已重定向的日志句柄加入继承列表
    # （PROC_THREAD_ATTRIBUTE_HANDLE_LIST），不继承调用方 shell 的管道句柄，避免 `... start.ps1 | ...` 结束后挂起。
    if ('QaNative.DetachLauncher' -as [type]) { return $true }
    $code = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

namespace QaNative {
    public static class DetachLauncher {
        private const uint CREATE_NO_WINDOW = 0x08000000;
        private const uint CREATE_NEW_PROCESS_GROUP = 0x00000200;
        private const uint EXTENDED_STARTUPINFO_PRESENT = 0x00080000;
        private const int STARTF_USESTDHANDLES = 0x00000100;
        private const int PROC_THREAD_ATTRIBUTE_HANDLE_LIST = 0x00020002;
        private const uint SYNCHRONIZE = 0x00100000;
        private const uint FILE_APPEND_DATA = 0x00000004;
        private const uint GENERIC_READ = 0x80000000;
        private const uint FILE_SHARE_ALL = 0x00000007;
        private const uint OPEN_EXISTING = 3;
        private const uint OPEN_ALWAYS = 4;
        private const uint FILE_ATTRIBUTE_NORMAL = 0x80;
        private static readonly IntPtr INVALID_HANDLE_VALUE = new IntPtr(-1);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct STARTUPINFO {
            public int cb;
            public IntPtr lpReserved;
            public IntPtr lpDesktop;
            public IntPtr lpTitle;
            public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
            public short wShowWindow, cbReserved2;
            public IntPtr lpReserved2;
            public IntPtr hStdInput, hStdOutput, hStdError;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct STARTUPINFOEX { public STARTUPINFO StartupInfo; public IntPtr lpAttributeList; }
        [StructLayout(LayoutKind.Sequential)]
        private struct SECURITY_ATTRIBUTES { public int nLength; public IntPtr lpSecurityDescriptor; public int bInheritHandle; }
        [StructLayout(LayoutKind.Sequential)]
        private struct PROCESS_INFORMATION { public IntPtr hProcess; public IntPtr hThread; public int dwProcessId; public int dwThreadId; }

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern IntPtr CreateFileW(string lpFileName, uint dwDesiredAccess, uint dwShareMode,
            ref SECURITY_ATTRIBUTES lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr hObject);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool InitializeProcThreadAttributeList(IntPtr lpAttributeList, int dwAttributeCount, int dwFlags, ref IntPtr lpSize);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool UpdateProcThreadAttribute(IntPtr lpAttributeList, uint dwFlags, IntPtr Attribute, IntPtr lpValue, IntPtr cbSize, IntPtr lpPreviousValue, IntPtr lpReturnSize);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern void DeleteProcThreadAttributeList(IntPtr lpAttributeList);
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool CreateProcessW(string lpApplicationName, StringBuilder lpCommandLine, IntPtr lpProcessAttributes, IntPtr lpThreadAttributes,
            bool bInheritHandles, uint dwCreationFlags, IntPtr lpEnvironment, string lpCurrentDirectory, ref STARTUPINFOEX lpStartupInfo, out PROCESS_INFORMATION lpProcessInformation);

        public static int Start(string application, string commandLine, string workingDirectory, string stdoutPath, string stderrPath) {
            SECURITY_ATTRIBUTES sa = new SECURITY_ATTRIBUTES();
            sa.nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES));
            sa.bInheritHandle = 1;
            IntPtr hIn = INVALID_HANDLE_VALUE, hOut = INVALID_HANDLE_VALUE, hErr = INVALID_HANDLE_VALUE;
            IntPtr attrList = IntPtr.Zero, handles = IntPtr.Zero;
            bool attrInit = false;
            try {
                hIn = CreateFileW("NUL", GENERIC_READ, FILE_SHARE_ALL, ref sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, IntPtr.Zero);
                if (hIn == INVALID_HANDLE_VALUE) throw new Win32Exception(Marshal.GetLastWin32Error(), "open NUL");
                hOut = CreateFileW(stdoutPath, FILE_APPEND_DATA | SYNCHRONIZE, FILE_SHARE_ALL, ref sa, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, IntPtr.Zero);
                if (hOut == INVALID_HANDLE_VALUE) throw new Win32Exception(Marshal.GetLastWin32Error(), "open stdout log: " + stdoutPath);
                hErr = CreateFileW(stderrPath, FILE_APPEND_DATA | SYNCHRONIZE, FILE_SHARE_ALL, ref sa, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, IntPtr.Zero);
                if (hErr == INVALID_HANDLE_VALUE) throw new Win32Exception(Marshal.GetLastWin32Error(), "open stderr log: " + stderrPath);

                IntPtr size = IntPtr.Zero;
                InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref size);
                attrList = Marshal.AllocHGlobal(size);
                if (!InitializeProcThreadAttributeList(attrList, 1, 0, ref size)) throw new Win32Exception(Marshal.GetLastWin32Error(), "InitializeProcThreadAttributeList");
                attrInit = true;
                handles = Marshal.AllocHGlobal(IntPtr.Size * 3);
                Marshal.WriteIntPtr(handles, 0, hIn);
                Marshal.WriteIntPtr(handles, IntPtr.Size, hOut);
                Marshal.WriteIntPtr(handles, IntPtr.Size * 2, hErr);
                if (!UpdateProcThreadAttribute(attrList, 0, new IntPtr(PROC_THREAD_ATTRIBUTE_HANDLE_LIST), handles, new IntPtr(IntPtr.Size * 3), IntPtr.Zero, IntPtr.Zero))
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "UpdateProcThreadAttribute");

                STARTUPINFOEX si = new STARTUPINFOEX();
                si.StartupInfo.cb = Marshal.SizeOf(typeof(STARTUPINFOEX));
                si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
                si.StartupInfo.hStdInput = hIn;
                si.StartupInfo.hStdOutput = hOut;
                si.StartupInfo.hStdError = hErr;
                si.lpAttributeList = attrList;

                PROCESS_INFORMATION pi;
                StringBuilder cmd = new StringBuilder(commandLine);
                string wd = string.IsNullOrEmpty(workingDirectory) ? null : workingDirectory;
                bool ok = CreateProcessW(application, cmd, IntPtr.Zero, IntPtr.Zero, true,
                    CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP | EXTENDED_STARTUPINFO_PRESENT,
                    IntPtr.Zero, wd, ref si, out pi);
                if (!ok) {
                    int err = Marshal.GetLastWin32Error();
                    throw new Win32Exception(err, "CreateProcessW err=" + err + ": " + application);
                }
                int pid = pi.dwProcessId;
                CloseHandle(pi.hThread);
                CloseHandle(pi.hProcess);
                return pid;
            } finally {
                if (attrInit) DeleteProcThreadAttributeList(attrList);
                if (attrList != IntPtr.Zero) Marshal.FreeHGlobal(attrList);
                if (handles != IntPtr.Zero) Marshal.FreeHGlobal(handles);
                if (hIn != INVALID_HANDLE_VALUE) CloseHandle(hIn);
                if (hOut != INVALID_HANDLE_VALUE) CloseHandle(hOut);
                if (hErr != INVALID_HANDLE_VALUE) CloseHandle(hErr);
            }
        }
    }
}
'@
    Add-Type -TypeDefinition $code -Language CSharp
    return $true
}

function Start-QaDetached {
    <#
    启动后台常驻进程（mysqld/redis/java），不等待结束；PID 立即返回。
    stdout/stderr 分别重定向到两个日志文件；使用 Win32 CreateProcessW + PROC_THREAD_ATTRIBUTE_HANDLE_LIST，
    只继承这三个已重定向的句柄，不继承调用方 shell 的 stdout/stderr 管道句柄（否则 `start.ps1 | ...` 会挂起，见 P3-04）。
    Environment 仅在启动瞬间临时写入当前进程环境，随后恢复原值。
    #>
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [hashtable]$Environment = @{},
        [Parameter(Mandatory)][string]$StdOutLog,
        [Parameter(Mandatory)][string]$StdErrLog,
        [string]$WorkingDirectory
    )
    foreach ($p in @($StdOutLog, $StdErrLog)) {
        $d = Split-Path -Parent $p
        if ($d -and -not (Test-Path -LiteralPath $d)) { [void](New-Item -ItemType Directory -Path $d -Force) }
    }
    $saved = @{}
    foreach ($k in @($Environment.Keys)) {
        $name = [string]$k
        $saved[$name] = [System.Environment]::GetEnvironmentVariable($name, 'Process')
        [System.Environment]::SetEnvironmentVariable($name, [string]$Environment[$k], 'Process')
    }
    try {
        $argText = ConvertTo-WinArgString -Arguments $Arguments
        $cmdLine = '"' + $FilePath + '"' + $(if ($argText) { ' ' + $argText } else { '' })
        $wd = if ($WorkingDirectory) { $WorkingDirectory } else { $null }
        $nativeOk = $false
        try { $nativeOk = Initialize-QaDetachNative } catch { $nativeOk = $false }
        if ($nativeOk) {
            $detachedPid = [QaNative.DetachLauncher]::Start($FilePath, $cmdLine, $wd, $StdOutLog, $StdErrLog)
            return [pscustomobject]@{ Id = [int]$detachedPid; HasExited = $false }
        }
        # 兜底：Win32 启动器不可用时退回 Start-Process（仍可能继承调用方管道句柄，仅作兼容）
        $sp = @{
            FilePath               = $FilePath
            ArgumentList           = $argText
            RedirectStandardOutput = $StdOutLog
            RedirectStandardError  = $StdErrLog
            WindowStyle            = 'Hidden'
            PassThru               = $true
        }
        if ($WorkingDirectory) { $sp.WorkingDirectory = $WorkingDirectory }
        $proc = Start-Process @sp
        return $proc
    } finally {
        foreach ($k in @($Environment.Keys)) {
            $name = [string]$k
            [System.Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process')
        }
    }
}

# ---------------- 进程查询/停止 ----------------
function Get-CimProcess {
    param([Parameter(Mandatory)][int]$ProcessId)
    try {
        return Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction Stop
    } catch { return $null }
}

function Get-ProcessesMatchingCommandLine {
    param([Parameter(Mandatory)][string]$Regex)
    $out = @()
    try {
        foreach ($p in @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) {
            $cmd = [string]$p.CommandLine
            if ($cmd -and ($cmd -match $Regex)) {
                $out += [pscustomobject]@{
                    ProcessId   = [int]$p.ProcessId
                    Name        = [string]$p.Name
                    CommandLine = $cmd
                    CreationDate = $p.CreationDate
                }
            }
        }
    } catch { }
    return $out
}

function Wait-ProcessGone {
    param([Parameter(Mandatory)][int]$ProcessId,[int]$TimeoutSeconds = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep -Milliseconds 250
    }
    return (-not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue))
}

function Stop-QaProcessForce {
    # 仅用于确认归属本实例后的兜底终止：先 Kill 进程树（若可得），再核对消失。
    param([Parameter(Mandatory)][int]$ProcessId,[int]$TimeoutSeconds = 20)
    if (-not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) { return $true }
    try { Stop-Process -Id $ProcessId -Force -ErrorAction Stop } catch { }
    return (Wait-ProcessGone -ProcessId $ProcessId -TimeoutSeconds $TimeoutSeconds)
}

function Wait-PortFree {
    param([Parameter(Mandatory)][int]$Port,[int]$TimeoutSeconds = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $l = @(Get-PortListeners -Port $Port)
        if ($l.Count -eq 0) { return $true }
        Start-Sleep -Milliseconds 300
    }
    return (@(Get-PortListeners -Port $Port).Count -eq 0)
}

function Get-QaToolVersions {
    $v = [ordered]@{}
    $java = Resolve-Java
    if ($java) {
        $t = Get-ToolVersionText -FilePath $java -Arguments @('-version')
        if ($t -match 'version "([^"]+)"') { $v['java'] = "java $($Matches[1])" } else { $v['java'] = 'java (unknown)' }
    }
    $mvn = Resolve-Maven
    if ($mvn) {
        $t = Get-ToolVersionText -FilePath $mvn -Arguments @('-v')
        if ($t -match 'Apache Maven ([0-9][^\s]*)') { $v['maven'] = "maven $($Matches[1])" } else { $v['maven'] = 'maven (unknown)' }
    }
    $node = Resolve-Node
    if ($node) {
        $t = Get-ToolVersionText -FilePath $node -Arguments @('--version')
        if ($t -match 'v?([0-9]+\.[0-9]+\.[0-9]+)') { $v['node'] = "node $($Matches[1])" } else { $v['node'] = 'node (unknown)' }
    }
    $my = Resolve-MySqlBinaries
    if ($my) {
        $t = Get-ToolVersionText -FilePath $my.MySqlD -Arguments @('--version')
        if ($t -match 'Ver ([0-9][^\s]*)') { $v['mysql'] = "mysql $($Matches[1])" } else { $v['mysql'] = 'mysql (unknown)' }
    }
    $rd = Resolve-RedisBinaries
    if ($rd) {
        $t = Get-ToolVersionText -FilePath $rd.Server -Arguments @('--version')
        if ($t -match 'v=([0-9][^\s]*)') { $v['redis'] = "redis $($Matches[1])" } else { $v['redis'] = 'redis (unknown)' }
    }
    return $v
}

function Get-ToolVersionStrings {
    # 轻量版本读取（供 preflight 的逐项检查复用），返回关键字 → 版本号或 $null
    $v = [ordered]@{}
    $java = Resolve-Java
    if ($java) {
        $t = Get-ToolVersionText -FilePath $java -Arguments @('-version')
        if ($t -match 'version "([0-9]+)(?:\.([0-9]+))?(?:\.([0-9]+))?') {
            $v['javaVersion'] = '' + $Matches[1] + '.' + $Matches[2] + '.' + $Matches[3]
            $v['javaRaw'] = $Matches[0]
        }
    }
    $mvn = Resolve-Maven
    if ($mvn) {
        $t = Get-ToolVersionText -FilePath $mvn -Arguments @('-v')
        if ($t -match 'Apache Maven ([0-9]+\.[0-9]+\.[0-9]+[^\s]*)') { $v['mavenVersion'] = $Matches[1] }
    }
    $node = Resolve-Node
    if ($node) {
        $t = Get-ToolVersionText -FilePath $node -Arguments @('--version')
        if ($t -match 'v?([0-9]+\.[0-9]+\.[0-9]+)') { $v['nodeVersion'] = $Matches[1] }
    }
    $my = Resolve-MySqlBinaries
    if ($my) {
        $t = Get-ToolVersionText -FilePath $my.MySqlD -Arguments @('--version')
        if ($t -match 'Ver ([0-9]+\.[0-9]+\.[0-9]+)') { $v['mysqldVersion'] = $Matches[1] }
    }
    $rd = Resolve-RedisBinaries
    if ($rd) {
        $t = Get-ToolVersionText -FilePath $rd.Server -Arguments @('--version')
        if ($t -match 'v=([0-9]+\.[0-9]+\.[0-9]+)') { $v['redisVersion'] = $Matches[1] }
    }
    return $v
}

function Show-QaHelp {
    param([Parameter(Mandatory)][string]$Name,[Parameter(Mandatory)][string[]]$Lines)
    Write-Host ''
    Write-Host "用法：$Name" -ForegroundColor Cyan
    foreach ($l in $Lines) { Write-Host "  $l" }
    Write-Host ''
}
