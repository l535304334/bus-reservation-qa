#requires -Version 7.0
<#
.SYNOPSIS
  启动一个隔离的运行实例（MySQL + Redis + 数据导入 + 上游单测 + 两轮夹具 + 后端 API）。

.DESCRIPTION
  start.ps1 -RunId <id> [-RunsRoot <path>] [-NoBuild]

  步骤（对应 docs/interface.md §2 start.ps1）：
    1. 校验 RunId / 目录 / 端口 / 工具；写 instance.json(status=starting)
    2. 初始化并启动独立 MySQL（13316），创建两库与五个最小权限账号
    3. 启动独立 Redis（16389）
    4. 按顺序导入 8 个 SQL（改写 smart_travel 为目标库），校验 34 张表
    5. 上游单测 mvn -B -ntp -f <upstream>/jiangnan-travel/pom.xml clean verify（-NoBuild 时跳过）；
       日志落盘后立即脱敏（手机号/bcrypt/token/私钥），再做解析与控制台输出（P3-09）
    6. 两轮夹具（readiness.env / readiness2.env）
    7. 启动后端（18088）并轮询 /api/bus-line/list 就绪（<=180s）
    8. 写完整 instance.json(status=running)

  任何一步失败：写 instance.json(status=failed) 并尽力清理本次已启动的进程；不打印、不落盘密码。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RunId,
    [string]$RunsRoot,
    [switch]$NoBuild
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }
try { $OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }

. (Join-Path $PSScriptRoot '_common.ps1')

# ---------------- 常量 ----------------
$timeoutMysqlInit = 180
$timeoutMysqlStart = 90
$timeoutMysqlShutdown = 60
$timeoutRedisStart = 30
$timeoutRedisShutdown = 25
$timeoutSqlFile = 180
$timeoutUnitTests = 1800
$timeoutFixture = 600
$timeoutBackendReady = 180
$timeoutBackendStop = 30

$startedMysqlPid = $null
$startedRedisPid = $null
$startedBackendPid = $null

# ---------------- 参数与前置校验 ----------------
Write-QaBanner "启动运行实例：$RunId"

if (-not (Test-RunIdValid -RunId $RunId)) {
    Write-QaLog "RunId 非法: '$RunId'（要求匹配 ^[a-z0-9][a-z0-9_]{2,31}$，小写且不含连字符；库名为 qa_<runId>_*，须满足上游夹具守卫 ^qa_[a-z0-9_]+$）" 'FAIL'
    exit 2
}
$runsRoot = Resolve-RunsRootPath -RunsRoot $RunsRoot
$runDir = Join-Path $runsRoot $RunId
$instancePath = Join-Path $runDir 'instance.json'

if (-not (Test-AsciiNoSpace -Path $runsRoot)) {
    Write-QaLog "运行根必须为 ASCII 且无空格（MySQL 8 Windows 限制）: $runsRoot" 'FAIL'
    exit 1
}
if ((Test-PathInside -Child $runsRoot -Parent $script:QaRepoRoot) -or (Test-PathInside -Child $runsRoot -Parent $script:QaUpstreamRoot)) {
    Write-QaLog "运行根不能位于仓库或上游快照内: $runsRoot" 'FAIL'
    exit 1
}

if (Test-Path -LiteralPath $runDir) {
    if (Test-Path -LiteralPath $instancePath) {
        Write-QaLog "运行实例已存在（$instancePath），拒绝复用旧实例。请改用新 RunId，或先执行 stop.ps1 -RunId $RunId -Cleanup 清理。" 'FAIL'
        exit 1
    }
    $existing = @(Get-ChildItem -LiteralPath $runDir -Force -ErrorAction SilentlyContinue)
    if ($existing.Count -gt 0) {
        Write-QaLog "运行目录已存在且非空但缺少 instance.json（疑似残留）: $runDir。请换新 RunId 或手工确认后删除。" 'FAIL'
        exit 1
    }
}

# 工具
$java = Resolve-Java
$mvn = Resolve-Maven
$mysqlBin = Resolve-MySqlBinaries
$redisBin = Resolve-RedisBinaries
if (-not $java) { Write-QaLog '未找到 java（需要 Java 17+）' 'FAIL'; exit 1 }
if (-not $mvn) { Write-QaLog '未找到 mvn.cmd' 'FAIL'; exit 1 }
if (-not $mysqlBin) { Write-QaLog '未找到 MySQL 8 二进制（mysqld/mysql/mysqladmin）' 'FAIL'; exit 1 }
if (-not $redisBin) { Write-QaLog '未找到 Redis 二进制（redis-server/redis-cli）' 'FAIL'; exit 1 }

# 上游快照
$upRequired = @($script:QaUpstreamPom, (Join-Path $script:QaUpstreamSqlDir 'init.sql'), (Join-Path $script:QaUpstreamTestsDir 'bus_line_test.mjs'))
foreach ($p in $upRequired) {
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { Write-QaLog "上游快照缺少必需文件: $p" 'FAIL'; exit 1 }
}
foreach ($f in $script:QaSqlOrder) {
    if (-not (Test-Path -LiteralPath (Join-Path $script:QaUpstreamSqlDir $f) -PathType Leaf)) { Write-QaLog "上游 SQL 缺失: $f" 'FAIL'; exit 1 }
}
if ($NoBuild -and -not (Test-Path -LiteralPath $script:QaUpstreamJar -PathType Leaf)) {
    Write-QaLog "-NoBuild 要求上游 jar 已存在: $($script:QaUpstreamJar)" 'FAIL'
    exit 1
}

# 端口（仅固定端口；被占用即拒绝，不触碰占用者）
$ports = [ordered]@{ mysql = $script:QaPortMySql; redis = $script:QaPortRedis; api = $script:QaPortApi; relay = $script:QaPortRelay }
foreach ($k in $ports.Keys) {
    $listeners = @(Get-PortListeners -Port $ports[$k])
    if ($listeners.Count -gt 0) {
        $desc = ($listeners | ForEach-Object { "PID=$($_.ProcessId) $($_.Name)" }) -join '; '
        Write-QaLog "端口 $($ports[$k]) ($k) 被占用: $desc。请先停止占用实例（如 dev01）再启动。" 'FAIL'
        exit 1
    }
}

# ---------------- 路径与派生变量 ----------------
$dbUnit = "qa_${RunId}_unit"
$dbIt = "qa_${RunId}_it"
$migUser = "qa_${RunId}_mig"
$appUser = "qa_${RunId}_app"
$fixUser = "qa_${RunId}_fix"
$roUser = "qa_${RunId}_ro"

$secretsDir = Join-Path $runDir 'secrets'
$logsDir = Join-Path $runDir 'logs'
$mysqlDir = Join-Path $runDir 'mysql'
$mysqlLogsDir = Join-Path $mysqlDir 'logs'
$mysqlDataDir = Join-Path $mysqlDir 'data'
$redisDir = Join-Path $runDir 'redis'
$redisDataDir = Join-Path $redisDir 'data'
$redisLogsDir = Join-Path $redisDir 'logs'
$reportsRunDir = Join-Path $runDir "reports\$RunId"
$reportsUpDir = Join-Path $runDir 'reports\upstream'
$evidenceDir = Join-Path $runDir 'evidence'

$runEnvPath = Join-Path $secretsDir 'run.env'
$rootCnf = Join-Path $secretsDir 'root.cnf'
$bootCnf = Join-Path $secretsDir 'bootstrap.cnf'
$migCnf = Join-Path $secretsDir 'migrate.cnf'
$appCnf = Join-Path $secretsDir 'app.cnf'
$fixCnf = Join-Path $secretsDir 'fixture.cnf'
$roCnf = Join-Path $secretsDir 'readonly.cnf'
$readiness1 = Join-Path $secretsDir 'readiness.env'
$readiness2 = Join-Path $secretsDir 'readiness2.env'

$myIni = Join-Path $mysqlDir 'my.ini'
$mysqldErr = Join-Path $mysqlLogsDir 'mysqld.err'
$mysqldPidFile = Join-Path $mysqlDir 'mysqld.pid'
$redisConf = Join-Path $redisDir 'redis.conf'
$redisLog = Join-Path $redisLogsDir 'redis.log'

$mysqlInitLog = Join-Path $logsDir 'mysql-init.log'
$mysqlStartOutLog = Join-Path $logsDir 'mysql-start-stdout.log'
$mysqlStartErrLog = Join-Path $logsDir 'mysql-start-stderr.log'
$mysqlBootstrapLog = Join-Path $logsDir 'mysql-bootstrap.log'
$redisOutLog = Join-Path $logsDir 'redis-stdout.log'
$redisErrLog = Join-Path $logsDir 'redis-stderr.log'
$unitLog = Join-Path $logsDir 'mvn-unit.log'
$unitExit = Join-Path $logsDir 'mvn-unit.exit'
$fixtureLog = Join-Path $logsDir 'fixtures.log'
$fixtureExit = Join-Path $logsDir 'fixtures.exit'
$fixture2Log = Join-Path $logsDir 'fixtures2.log'
$fixture2Exit = Join-Path $logsDir 'fixtures2.exit'
$backendOut = Join-Path $logsDir 'backend.log'
$backendErr = Join-Path $logsDir 'backend-stderr.log'
$startLog = Join-Path $logsDir 'start.log'

function ConvertTo-SlashPath { param([string]$Path) return ($Path -replace '\\', '/') }

# ---------------- 状态与持久化 ----------------
$inst = [ordered]@{
    schemaVersion = 1
    runId         = $RunId
    status        = 'starting'
    createdAt     = (Get-Date).ToString('o')
    updatedAt     = (Get-Date).ToString('o')
    startedAt     = (Get-Date).ToString('o')
    readyAt       = $null
    stoppedAt     = $null
    failedAt      = $null
    error         = $null
    projectRoot   = $script:QaProjectRoot
    repoRoot      = $script:QaRepoRoot
    upstreamRoot  = $script:QaUpstreamRoot
    upstreamJar   = $script:QaUpstreamJar
    runsRoot      = $runsRoot
    runDir        = $runDir
    ports         = [ordered]@{ mysql = $script:QaPortMySql; redis = $script:QaPortRedis; api = $script:QaPortApi; relay = $script:QaPortRelay }
    databases     = [ordered]@{ unit = $dbUnit; it = $dbIt }
    accounts      = [ordered]@{ migrate = $migUser; app = $appUser; fixture = $fixUser; readonly = $roUser; root = 'root' }
    mysql         = [ordered]@{ host = '127.0.0.1'; port = $script:QaPortMySql; myIni = $myIni; datadir = $mysqlDataDir; pidFile = $mysqldPidFile; errorLog = $mysqldErr; pid = $null; version = $null }
    redis         = [ordered]@{ host = '127.0.0.1'; port = $script:QaPortRedis; conf = $redisConf; dir = $redisDataDir; log = $redisLog; pid = $null; version = $null }
    backend       = [ordered]@{ host = '127.0.0.1'; port = $script:QaPortApi; pid = $null; jar = $script:QaUpstreamJar; stdoutLog = $backendOut; stderrLog = $backendErr; startedAt = $null; readyAt = $null }
    secrets       = [ordered]@{ runEnv = $runEnvPath; readiness1 = $readiness1; readiness2 = $readiness2 }
    reports       = [ordered]@{ harness = $reportsRunDir; upstream = $reportsUpDir }
    evidenceDir   = $evidenceDir
    build         = [ordered]@{ noBuild = [bool]$NoBuild; jarExists = $false; jarSha256 = $null }
    steps         = [ordered]@{}
    cleanup       = @()
}

function Save-Instance {
    $inst['updatedAt'] = (Get-Date).ToString('o')
    Write-JsonFile -Path $instancePath -Object $inst -Depth 14
}

function Set-StartStep {
    param([string]$Name, [string]$Status, [string]$Detail = '')
    $now = (Get-Date).ToString('o')
    if ($inst.steps.Contains($Name)) {
        $s = $inst.steps[$Name]
        $s['status'] = $Status
        $s['detail'] = $Detail
        if ($Status -eq 'running') { $s['startedAt'] = $now; $s['finishedAt'] = $null } else { $s['finishedAt'] = $now }
        $inst.steps[$Name] = $s
    } else {
        $inst.steps[$Name] = [ordered]@{
            status     = $Status
            startedAt  = $now
            finishedAt = $(if ($Status -eq 'running') { $null } else { $now })
            detail     = $Detail
        }
    }
    Save-Instance
}

# ---------------- MySQL 客户端封装 ----------------
function Invoke-MySqlQuery {
    param(
        [Parameter(Mandatory)][string]$Cnf,
        [string]$Database = '',
        [Parameter(Mandatory)][string]$Sql,
        [string]$LogPath = '',
        [int]$TimeoutSeconds = 60,
        [switch]$NoColumnNames
    )
    $a = @("--defaults-extra-file=$Cnf", '--default-character-set=utf8mb4', '--batch', '--raw')
    if ($NoColumnNames) { $a += '--skip-column-names' }
    if ($Database) { $a += "--database=$Database" }
    $a += @('-e', $Sql)
    return Invoke-QaProcess -FilePath $mysqlBin.MySql -Arguments $a -LogPath $LogPath -TimeoutSeconds $TimeoutSeconds
}

function Invoke-MySqlStdin {
    param(
        [Parameter(Mandatory)][string]$Cnf,
        [string]$Database = '',
        [Parameter(Mandatory)][AllowEmptyString()][string]$SqlText,
        [string]$LogPath = '',
        [int]$TimeoutSeconds = 120
    )
    $a = @("--defaults-extra-file=$Cnf", '--default-character-set=utf8mb4', '--batch', '--raw')
    if ($Database) { $a += "--database=$Database" }
    return Invoke-QaProcess -FilePath $mysqlBin.MySql -Arguments $a -StandardInputText $SqlText -LogPath $LogPath -TimeoutSeconds $TimeoutSeconds
}

# ---------------- 清理（失败时尽力而为；只处理本次启动的进程） ----------------
function Invoke-StartCleanup {
    $notes = @()
    # 1) 后端
    try {
        if ($startedBackendPid) {
            $p = Get-Process -Id $startedBackendPid -ErrorAction SilentlyContinue
            if ($p) {
                $cmd = [string](Get-CimProcess -ProcessId $startedBackendPid).CommandLine
                if ($cmd -match [regex]::Escape('jiangnan-travel-1.0.0-SNAPSHOT.jar')) {
                    $ok = Stop-QaProcessForce -ProcessId $startedBackendPid -TimeoutSeconds 20
                    [void](Wait-PortFree -Port $script:QaPortApi -TimeoutSeconds 20)
                    $notes += "后端 PID $startedBackendPid 已终止(ok=$ok)"
                } else {
                    $notes += "后端 PID $startedBackendPid 命令行不符，未终止"
                }
            } else { $notes += '后端进程已退出' }
        }
    } catch { $notes += "后端清理异常: $($_.Exception.Message)" }

    # 2) Redis
    try {
        if ($startedRedisPid) {
            if (Get-Process -Id $startedRedisPid -ErrorAction SilentlyContinue) {
                [void](Invoke-QaProcess -FilePath $redisBin.Cli -Arguments @('-h', '127.0.0.1', '-p', "$script:QaPortRedis", 'shutdown', 'nosave') -TimeoutSeconds 15)
                if (-not (Wait-PortFree -Port $script:QaPortRedis -TimeoutSeconds $timeoutRedisShutdown)) {
                    $p = Get-Process -Id $startedRedisPid -ErrorAction SilentlyContinue
                    if ($p) {
                        $cmd = [string](Get-CimProcess -ProcessId $startedRedisPid).CommandLine
                        if ($cmd -match [regex]::Escape($runDir)) {
                            [void](Stop-QaProcessForce -ProcessId $startedRedisPid -TimeoutSeconds 15)
                            [void](Wait-PortFree -Port $script:QaPortRedis -TimeoutSeconds 15)
                            $notes += "Redis PID $startedRedisPid 优雅停止超时，已强制终止"
                        } else { $notes += "Redis PID $startedRedisPid 命令行不符，未终止" }
                    }
                } else { $notes += 'Redis 已优雅停止' }
            } else { $notes += 'Redis 进程已退出' }
        }
    } catch { $notes += "Redis 清理异常: $($_.Exception.Message)" }

    # 3) MySQL
    try {
        if ($startedMysqlPid) {
            $cnf = if (Test-Path -LiteralPath $rootCnf) { $rootCnf } elseif (Test-Path -LiteralPath $bootCnf) { $bootCnf } else { $null }
            if (Get-Process -Id $startedMysqlPid -ErrorAction SilentlyContinue) {
                if ($cnf) {
                    [void](Invoke-QaProcess -FilePath $mysqlBin.MySqlAdmin -Arguments @("--defaults-extra-file=$cnf", '--protocol=TCP', 'shutdown') -TimeoutSeconds 30)
                }
                if (-not (Wait-PortFree -Port $script:QaPortMySql -TimeoutSeconds $timeoutMysqlShutdown)) {
                    $p = Get-Process -Id $startedMysqlPid -ErrorAction SilentlyContinue
                    if ($p) {
                        $cmd = [string](Get-CimProcess -ProcessId $startedMysqlPid).CommandLine
                        if ($cmd -match [regex]::Escape($myIni)) {
                            [void](Stop-QaProcessForce -ProcessId $startedMysqlPid -TimeoutSeconds 20)
                            [void](Wait-PortFree -Port $script:QaPortMySql -TimeoutSeconds 20)
                            $notes += "MySQL PID $startedMysqlPid 优雅停止超时，已强制终止"
                        } else { $notes += "MySQL PID $startedMysqlPid 命令行不符，未终止" }
                    }
                } else { $notes += 'MySQL 已优雅停止' }
            } else { $notes += 'MySQL 进程已退出' }
        }
    } catch { $notes += "MySQL 清理异常: $($_.Exception.Message)" }

    return $notes
}

# ================= 正式启动流程 =================
$exitCode = 1
try {
    # ---------- 目录与初始 instance.json ----------
    [void](New-Item -ItemType Directory -Path $runDir -Force)
    $secretsDirCreated = -not (Test-Path -LiteralPath $secretsDir)
    [void](New-Item -ItemType Directory -Path $secretsDir -Force)
    if ($secretsDirCreated) { Set-PrivateAcl -Path $secretsDir -Directory }
    foreach ($d in @($logsDir, $mysqlDir, $mysqlLogsDir, $redisDir, $redisDataDir, $redisLogsDir, $reportsRunDir, $reportsUpDir, $evidenceDir)) {
        [void](New-Item -ItemType Directory -Path $d -Force)
    }
    Set-QaLogFile -Path $startLog
    Save-Instance
    Write-QaLog "运行实例目录: $runDir"

    # ---------- 生成密钥（不打印） ----------
    $rootPass = New-RandomHex -Bytes 24
    $migPass = New-RandomHex -Bytes 20
    $appPass = New-RandomHex -Bytes 20
    $fixPass = New-RandomHex -Bytes 20
    $roPass = New-RandomHex -Bytes 20
    $jwtSecret = New-RandomHex -Bytes 32

    $runEnvMap = [ordered]@{
        QA_RUN_ID          = $RunId
        QA_RUN_DIR         = $runDir
        QA_DB_UNIT         = $dbUnit
        QA_DB_IT           = $dbIt
        QA_DB_HOST         = '127.0.0.1'
        QA_DB_PORT         = "$script:QaPortMySql"
        QA_REDIS_HOST      = '127.0.0.1'
        QA_REDIS_PORT      = "$script:QaPortRedis"
        QA_API_PORT        = "$script:QaPortApi"
        QA_RELAY_PORT      = "$script:QaPortRelay"
        MYSQL_ROOT_USER    = 'root'
        MYSQL_ROOT_PASS    = $rootPass
        MYSQL_MIGRATE_USER = $migUser
        MYSQL_MIGRATE_PASS = $migPass
        MYSQL_APP_USER     = $appUser
        MYSQL_APP_PASS     = $appPass
        MYSQL_FIXTURE_USER = $fixUser
        MYSQL_FIXTURE_PASS = $fixPass
        MYSQL_READONLY_USER = $roUser
        MYSQL_READONLY_PASS = $roPass
        JWT_SECRET         = $jwtSecret
    }
    Write-EnvFile -Path $runEnvPath -Map $runEnvMap
    Write-QaLog '已生成 secrets/run.env 与五个 *.cnf（仅当前用户可读；密码不打印）'

    function Write-MySqlCnf {
        param([string]$Path, [string]$User, [string]$Pass, [switch]$NoPassword)
        $lines = @('[client]', 'host=127.0.0.1', "port=$script:QaPortMySql", "user=$User")
        if (-not $NoPassword) { $lines += "password=$Pass" }
        $lines += 'protocol=TCP'
        Write-PrivateFile -Path $Path -Content (($lines -join "`n") + "`n")
    }
    Write-MySqlCnf -Path $migCnf -User $migUser -Pass $migPass
    Write-MySqlCnf -Path $appCnf -User $appUser -Pass $appPass
    Write-MySqlCnf -Path $fixCnf -User $fixUser -Pass $fixPass
    Write-MySqlCnf -Path $roCnf -User $roUser -Pass $roPass
    Write-MySqlCnf -Path $bootCnf -User 'root' -NoPassword

    # ---------- my.ini / redis.conf ----------
    $myIniText = @(
        '[mysqld]'
        "basedir=$(ConvertTo-SlashPath $mysqlBin.Basedir)"
        "datadir=$(ConvertTo-SlashPath $mysqlDataDir)"
        "port=$script:QaPortMySql"
        'bind-address=127.0.0.1'
        'mysqlx=0'
        'character-set-server=utf8mb4'
        'collation-server=utf8mb4_general_ci'
        "log-error=$(ConvertTo-SlashPath $mysqldErr)"
        "pid-file=$(ConvertTo-SlashPath $mysqldPidFile)"
        'sql-mode=STRICT_TRANS_TABLES,NO_ENGINE_SUBSTITUTION'
        'default-time-zone=+08:00'
    ) -join "`n"
    [System.IO.File]::WriteAllText($myIni, $myIniText + "`n", [System.Text.UTF8Encoding]::new($false))

    $redisConfText = @(
        'bind 127.0.0.1'
        "port $script:QaPortRedis"
        "dir $(ConvertTo-SlashPath $redisDataDir)"
        'dbfilename dump.rdb'
        "logfile $(ConvertTo-SlashPath $redisLog)"
        'save 900 1'
        'appendonly no'
    ) -join "`n"
    [System.IO.File]::WriteAllText($redisConf, $redisConfText + "`n", [System.Text.UTF8Encoding]::new($false))

    # ---------- 2. MySQL ----------
    Write-QaStep '2/8 初始化并启动独立 MySQL (13316)'
    Set-StartStep 'mysql-init' 'running'

    $initArg = "--defaults-file=$(ConvertTo-SlashPath $myIni)"
    $r = Invoke-QaProcess -FilePath $mysqlBin.MySqlD -Arguments @($initArg, '--initialize-insecure') -LogPath $mysqlInitLog -TimeoutSeconds $timeoutMysqlInit
    if ($r.TimedOut) { throw "mysqld --initialize-insecure 超时（${timeoutMysqlInit}s），见 $mysqlInitLog 与 $mysqldErr" }
    if ($r.ExitCode -ne 0) {
        Show-LogTail -Path $mysqldErr -Lines 30 -Title 'mysqld.err'
        throw "mysqld --initialize-insecure 失败 (exit=$($r.ExitCode))，见 $mysqlInitLog 与 $mysqldErr"
    }
    if (-not (Test-Path -LiteralPath (Join-Path $mysqlDataDir 'mysql') -PathType Container)) {
        throw "MySQL 数据目录初始化后缺少 mysql 系统库: $mysqlDataDir"
    }
    Set-StartStep 'mysql-init' 'done' 'initialize-insecure 完成'

    Set-StartStep 'mysql-start' 'running'
    # 显式指定 ASCII 运行目录作为工作目录：避免从含非 ASCII 字符的调用方 cwd 启动 mysqld 时
    # CreateProcess 失败（错误 267）。mysqld/redis/java 均不依赖调用方当前目录。
    $mysqlProc = Start-QaDetached -FilePath $mysqlBin.MySqlD -Arguments @($initArg) -StdOutLog $mysqlStartOutLog -StdErrLog $mysqlStartErrLog -WorkingDirectory $runDir
    $startedMysqlPid = [int]$mysqlProc.Id
    $inst.mysql.pid = $startedMysqlPid
    Save-Instance

    $mysqlReady = $false
    $deadline = (Get-Date).AddSeconds($timeoutMysqlStart)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-Process -Id $startedMysqlPid -ErrorAction SilentlyContinue)) {
            Show-LogTail -Path $mysqldErr -Lines 30 -Title 'mysqld.err'
            throw "mysqld 提前退出（PID=$startedMysqlPid）"
        }
        $q = Invoke-MySqlQuery -Cnf $bootCnf -Sql 'SELECT 1' -TimeoutSeconds 10 -NoColumnNames
        if ($q.ExitCode -eq 0 -and $q.Text.Trim() -match '^1$') { $mysqlReady = $true; break }
        Start-Sleep -Milliseconds 800
    }
    if (-not $mysqlReady) {
        Show-LogTail -Path $mysqldErr -Lines 30 -Title 'mysqld.err'
        throw "MySQL 未在 ${timeoutMysqlStart}s 内就绪（PID=$startedMysqlPid）"
    }
    Write-QaLog "MySQL 已启动: PID=$startedMysqlPid, 端口 $script:QaPortMySql" 'OK'

    # 设置 root 密码（SQL 只经 stdin，不落日志）
    Set-StartStep 'mysql-root' 'running'
    $alterSql = "ALTER USER 'root'@'localhost' IDENTIFIED BY '$rootPass';`nFLUSH PRIVILEGES;`n"
    $r = Invoke-MySqlStdin -Cnf $bootCnf -SqlText $alterSql -LogPath $mysqlBootstrapLog -TimeoutSeconds 30
    if ($r.ExitCode -ne 0) {
        Show-LogTail -Path $mysqlBootstrapLog -Lines 20 -Title 'mysql-bootstrap.log'
        throw "设置 root 密码失败 (exit=$($r.ExitCode))"
    }
    Write-MySqlCnf -Path $rootCnf -User 'root' -Pass $rootPass
    Remove-Item -LiteralPath $bootCnf -Force -ErrorAction SilentlyContinue
    $q = Invoke-MySqlQuery -Cnf $rootCnf -Sql 'SELECT 1' -TimeoutSeconds 15 -NoColumnNames
    if ($q.ExitCode -ne 0 -or $q.Text.Trim() -notmatch '^1$') { throw 'root 密码设置后无法用 root.cnf 连接' }
    Set-StartStep 'mysql-root' 'done' 'root 密码已设置（bootstrap cnf 已删除）'

    # 创建两库与五个最小权限账号
    Set-StartStep 'mysql-accounts' 'running'
    $grantTpl = @'
CREATE DATABASE IF NOT EXISTS `__UNIT__` DEFAULT CHARACTER SET utf8mb4 DEFAULT COLLATE utf8mb4_general_ci;
CREATE DATABASE IF NOT EXISTS `__IT__` DEFAULT CHARACTER SET utf8mb4 DEFAULT COLLATE utf8mb4_general_ci;
CREATE USER '__MIG__'@'%' IDENTIFIED BY '__MIGPASS__';
CREATE USER '__APP__'@'%' IDENTIFIED BY '__APPPASS__';
CREATE USER '__FIX__'@'%' IDENTIFIED BY '__FIXPASS__';
CREATE USER '__RO__'@'%' IDENTIFIED BY '__ROPASS__';
GRANT ALL PRIVILEGES ON `__UNIT__`.* TO '__MIG__'@'%';
GRANT ALL PRIVILEGES ON `__IT__`.* TO '__MIG__'@'%';
GRANT SELECT, INSERT, UPDATE, DELETE ON `__IT__`.* TO '__APP__'@'%';
GRANT SELECT, INSERT, UPDATE, DELETE ON `__IT__`.* TO '__FIX__'@'%';
GRANT SELECT ON `__IT__`.* TO '__RO__'@'%';
FLUSH PRIVILEGES;
'@
    $grantSql = $grantTpl.Replace('__UNIT__', $dbUnit).Replace('__IT__', $dbIt).Replace('__MIGPASS__', $migPass).Replace('__APPPASS__', $appPass).Replace('__FIXPASS__', $fixPass).Replace('__ROPASS__', $roPass).Replace('__MIG__', $migUser).Replace('__APP__', $appUser).Replace('__FIX__', $fixUser).Replace('__RO__', $roUser)
    $r = Invoke-MySqlStdin -Cnf $rootCnf -SqlText $grantSql -LogPath $mysqlBootstrapLog -TimeoutSeconds 60
    if ($r.ExitCode -ne 0) {
        Show-LogTail -Path $mysqlBootstrapLog -Lines 20 -Title 'mysql-bootstrap.log'
        throw "创建库/账号失败 (exit=$($r.ExitCode))"
    }

    # 账号连接校验
    $acctChecks = @(
        @{ Name = 'migrate'; Cnf = $migCnf; Db = $dbUnit; Sql = "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$dbUnit'" },
        @{ Name = 'app'; Cnf = $appCnf; Db = $dbIt; Sql = 'SELECT 1' },
        @{ Name = 'fixture'; Cnf = $fixCnf; Db = $dbIt; Sql = 'SELECT 1' },
        @{ Name = 'readonly'; Cnf = $roCnf; Db = $dbIt; Sql = 'SELECT 1' }
    )
    foreach ($c in $acctChecks) {
        $q = Invoke-MySqlQuery -Cnf $c.Cnf -Database $c.Db -Sql $c.Sql -TimeoutSeconds 15 -NoColumnNames
        if ($q.ExitCode -ne 0) { throw "账号 $($c.Name) 连接校验失败: $($q.StdErrText.Trim())" }
    }
    $grantDump = @()
    foreach ($u in @($migUser, $appUser, $fixUser, $roUser)) {
        $q = Invoke-MySqlQuery -Cnf $rootCnf -Sql "SHOW GRANTS FOR '$u'@'%'" -TimeoutSeconds 15
        if ($q.ExitCode -eq 0) { $grantDump += $q.Text.Trim() }
    }
    [System.IO.File]::WriteAllText((Join-Path $logsDir 'mysql-grants.txt'), ($grantDump -join "`n") + "`n", [System.Text.UTF8Encoding]::new($false))
    Write-QaLog "已创建库 $dbUnit / $dbIt 与账号 mig/app/fix/ro（授权见 logs/mysql-grants.txt）；4 个账号连接校验通过" 'OK'
    Set-StartStep 'mysql-accounts' 'done' "库: $dbUnit, $dbIt; 账号: $migUser, $appUser, $fixUser, $roUser"

    Set-StartStep 'mysql-start' 'done' "PID=$startedMysqlPid"
    $mysqlVerRaw = Get-ToolVersionText -FilePath $mysqlBin.MySqlD -Arguments @('--version')
    if ($mysqlVerRaw -match 'Ver ([0-9]+\.[0-9]+\.[0-9]+)') { $inst.mysql.version = $Matches[1] }

    # ---------- 3. Redis ----------
    Write-QaStep "3/8 启动独立 Redis ($script:QaPortRedis)"
    Set-StartStep 'redis-start' 'running'
    $redisProc = Start-QaDetached -FilePath $redisBin.Server -Arguments @((ConvertTo-SlashPath $redisConf)) -StdOutLog $redisOutLog -StdErrLog $redisErrLog -WorkingDirectory $redisDir
    $startedRedisPid = [int]$redisProc.Id
    $inst.redis.pid = $startedRedisPid
    Save-Instance

    $redisReady = $false
    $deadline = (Get-Date).AddSeconds($timeoutRedisStart)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-Process -Id $startedRedisPid -ErrorAction SilentlyContinue)) {
            Show-LogTail -Path $redisLog -Lines 20 -Title 'redis.log'
            Show-LogTail -Path $redisErrLog -Lines 20 -Title 'redis-stderr.log'
            throw "redis-server 提前退出（PID=$startedRedisPid）"
        }
        $q = Invoke-QaProcess -FilePath $redisBin.Cli -Arguments @('-h', '127.0.0.1', '-p', "$script:QaPortRedis", 'ping') -TimeoutSeconds 10
        if ($q.ExitCode -eq 0 -and $q.Text.Trim() -eq 'PONG') { $redisReady = $true; break }
        Start-Sleep -Milliseconds 500
    }
    if (-not $redisReady) {
        Show-LogTail -Path $redisLog -Lines 20 -Title 'redis.log'
        throw "Redis 未在 ${timeoutRedisStart}s 内就绪（PID=$startedRedisPid）"
    }
    $redisVerRaw = Get-ToolVersionText -FilePath $redisBin.Server -Arguments @('--version')
    if ($redisVerRaw -match 'v=([0-9]+\.[0-9]+\.[0-9]+)') { $inst.redis.version = $Matches[1] }
    Write-QaLog "Redis 已启动: PID=$startedRedisPid, 端口 $script:QaPortRedis (PONG)" 'OK'
    Set-StartStep 'redis-start' 'done' "PID=$startedRedisPid"

    # ---------- 4. 导入 SQL ----------
    Write-QaStep '4/8 导入 8 个 SQL 到 unit / it 库'
    $sqlRunLogDir = Join-Path $logsDir 'sql'
    [void](New-Item -ItemType Directory -Path $sqlRunLogDir -Force)
    foreach ($db in @($dbUnit, $dbIt)) {
        Set-StartStep "sql-$db" 'running'
        $n = 0
        foreach ($file in $script:QaSqlOrder) {
            $n++
            $src = Join-Path $script:QaUpstreamSqlDir $file
            $sqlText = Convert-BytesToText -Bytes ([System.IO.File]::ReadAllBytes($src))
            $rewritten = [regex]::Replace($sqlText, '\bsmart_travel\b', $db)
            if ($rewritten -match 'smart_travel') { throw "SQL 改写后仍残留 smart_travel: $file -> $db" }
            if ($file -eq 'init.sql') {
                if ($rewritten -notmatch "CREATE DATABASE IF NOT EXISTS $([regex]::Escape($db))\b") { throw "init.sql 改写后 CREATE DATABASE 目标不是 $db" }
                if ($rewritten -notmatch "USE $([regex]::Escape($db));") { throw "init.sql 改写后 USE 目标不是 $db" }
            }
            if ($file -eq 'migration_optimize.sql') {
                if ($rewritten -notmatch "USE $([regex]::Escape($db));") { throw "migration_optimize.sql 改写后 USE 目标不是 $db" }
            }
            $logPath = Join-Path $sqlRunLogDir ("{0}-{1:D2}-{2}.log" -f $db, $n, $file)
            $r = Invoke-MySqlStdin -Cnf $migCnf -Database $db -SqlText $rewritten -LogPath $logPath -TimeoutSeconds $timeoutSqlFile
            if ($r.TimedOut) { throw "导入 $file 到 $db 超时（${timeoutSqlFile}s），见 $logPath" }
            if ($r.ExitCode -ne 0) {
                Show-LogTail -Path $logPath -Lines 25 -Title "SQL 导入失败: $file -> $db"
                throw "导入 $file 到 $db 失败 (exit=$($r.ExitCode))，见 $logPath"
            }
        }

        # 校验：34 张表、无 smart_travel、USE/CREATE 目标正确（改写已在上面校验）
        $q = Invoke-MySqlQuery -Cnf $migCnf -Database $db -Sql "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$db' AND table_type='BASE TABLE'" -TimeoutSeconds 30 -NoColumnNames
        if ($q.ExitCode -ne 0) { throw "统计 $db 表数量失败: $($q.StdErrText.Trim())" }
        $tableCount = [int]($q.Text.Trim())
        if ($tableCount -ne $script:QaExpectedTableCount) {
            $q2 = Invoke-MySqlQuery -Cnf $migCnf -Database $db -Sql "SELECT table_name FROM information_schema.tables WHERE table_schema='$db' AND table_type='BASE TABLE' ORDER BY table_name" -TimeoutSeconds 30 -NoColumnNames
            throw "$db 表数量为 $tableCount，期望 $($script:QaExpectedTableCount)。实际表: $(($q2.Text -split "`r?`n" | Where-Object { $_.Trim() }) -join ', ')"
        }
        $q = Invoke-MySqlQuery -Cnf $migCnf -Sql "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='smart_travel'" -TimeoutSeconds 30 -NoColumnNames
        if ($q.ExitCode -ne 0) { throw "检查 smart_travel 库失败: $($q.StdErrText.Trim())" }
        if ([int]($q.Text.Trim()) -ne 0) { throw "实例中出现 smart_travel 库（可能改写遗漏）" }
        $q = Invoke-MySqlQuery -Cnf $migCnf -Sql "SELECT schema_name FROM information_schema.schemata WHERE schema_name LIKE 'qa_${RunId}_%' ORDER BY schema_name" -TimeoutSeconds 30 -NoColumnNames
        $foundDbs = @(($q.Text -split "`r?`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $expectedDbs = @($dbUnit, $dbIt) | Sort-Object
        if ((@($foundDbs | Sort-Object) -join ',') -ne (@($expectedDbs) -join ',')) {
            throw "实例中的 qa_* 库与预期不符: 实际=[$($foundDbs -join ', ')] 期望=[$($expectedDbs -join ', ')]"
        }
        $q = Invoke-MySqlQuery -Cnf $migCnf -Database $db -Sql "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$db' AND table_type='BASE TABLE' AND (table_name LIKE '%smart_travel%' OR table_name LIKE '%qa_%')" -TimeoutSeconds 30 -NoColumnNames
        if ($q.ExitCode -eq 0 -and [int]($q.Text.Trim()) -ne 0) { throw "$db 中存在可疑表名（smart_travel/qa_ 前缀）" }

        $inst.steps["sql-$db"] = [ordered]@{
            status     = 'done'
            startedAt  = $inst.steps["sql-$db"].startedAt
            finishedAt = (Get-Date).ToString('o')
            detail     = "8 文件按序导入；BASE TABLE=$tableCount；无 smart_travel"
        }
        Save-Instance
        Write-QaLog "$db：8 个 SQL 导入成功，34 表校验通过，无 smart_travel 残留" 'OK'
    }
    $inst.databases['unitTables'] = $script:QaExpectedTableCount
    $inst.databases['itTables'] = $script:QaExpectedTableCount
    Save-Instance

    # ---------- 5. 上游单测 ----------
    Write-QaStep '5/8 上游单测（unit 库 + 独立 Redis）'
    $unitEnv = @{
        DB_HOST                  = '127.0.0.1'
        DB_PORT                  = "$script:QaPortMySql"
        DB_NAME                  = $dbUnit
        DB_USER                  = $migUser
        DB_PASS                  = $migPass
        SPRING_DATA_REDIS_HOST   = '127.0.0.1'
        SPRING_DATA_REDIS_PORT   = "$script:QaPortRedis"
        JWT_SECRET               = $jwtSecret
        # 本机系统 ANSI 代码页为 MS932（非 UTF-8）：上游 pom 未声明 sourceEncoding，
        # Maven 编译状态文件会按 file.encoding 写入中文路径而抛 UnmappableCharacterException。
        # 仅在 Maven 进程上强制 UTF-8，不改系统环境。
        MAVEN_OPTS               = '-Dfile.encoding=UTF-8'
    }
    if ($NoBuild) {
        Write-QaLog '-NoBuild：跳过上游 clean verify，复用现有 jar' 'WARN'
        $inst.steps['mvn-unit'] = [ordered]@{ status = 'skipped'; startedAt = $null; finishedAt = (Get-Date).ToString('o'); detail = '-NoBuild' }
        Save-Instance
    } else {
        Set-StartStep 'mvn-unit' 'running'
        # 环境坑：mvn.cmd 经 cmd 传递含非 ASCII 的绝对 -f 路径会被系统代码页破坏，
        # 故固定在内层工程目录用相对 -f pom.xml（工作目录为 UTF-16 传参，不受影响）。
        $mvnArgs = @('-B', '-ntp', '-f', 'pom.xml', 'clean', 'verify')
        $r = Invoke-QaProcess -FilePath $mvn -Arguments $mvnArgs -WorkingDirectory $script:QaUpstreamInner -Environment $unitEnv -LogPath $unitLog -TimeoutSeconds $timeoutUnitTests
        [System.IO.File]::WriteAllText($unitExit, [string]$r.ExitCode + "`n", [System.Text.UTF8Encoding]::new($false))
        # P3-09：mvn 日志可能打印合成手机号与 bcrypt 哈希；在解析/打印/失败尾部展示之前先脱敏（幂等）。
        $logProtect = Protect-QaLogFile -Path $unitLog
        if ($logProtect.Changed) {
            Write-QaLog "mvn-unit.log 敏感信息已脱敏：phone=$($logProtect.Phone) bcrypt=$($logProtect.Bcrypt) token=$($logProtect.Token) jwt=$($logProtect.Jwt) privkey=$($logProtect.PrivateKey)（已写回日志）" 'OK'
        }
        if ($r.TimedOut) {
            Show-LogTail -Path $unitLog -Lines 40 -Title 'mvn-unit.log'
            throw "上游单测超时（${timeoutUnitTests}s），见 $unitLog"
        }
        $logText = Read-LogText -Path $unitLog
        if ($r.ExitCode -ne 0) {
            if ($logText -notmatch 'BUILD FAILURE') { Show-LogTail -Path $unitLog -Lines 40 -Title 'mvn-unit.log' }
            throw "上游单测失败 (exit=$($r.ExitCode))，见 $unitLog"
        }
        $testsLine = ''
        $m = [regex]::Matches($logText, 'Tests run: \d+, Failures: \d+, Errors: \d+, Skipped: \d+')
        if ($m.Count -gt 0) { $testsLine = $m[$m.Count - 1].Value }
        if ($logText -notmatch 'BUILD SUCCESS') { throw "上游单测未出现 BUILD SUCCESS，见 $unitLog" }
        if ($testsLine) { Write-QaLog "上游单测通过：$testsLine" 'OK' } else { Write-QaLog '上游单测通过：BUILD SUCCESS' 'OK' }
        $inst.steps['mvn-unit'] = [ordered]@{
            status     = 'done'
            startedAt  = $inst.steps['mvn-unit'].startedAt
            finishedAt = (Get-Date).ToString('o')
            detail     = $(if ($testsLine) { "$testsLine; BUILD SUCCESS" } else { 'BUILD SUCCESS' })
        }
        Save-Instance
    }

    # 清空 Redis，避免上游单测残留键影响后续联调（仅在夹具/后端启动前执行）
    $flush = Invoke-QaProcess -FilePath $redisBin.Cli -Arguments @('-h', '127.0.0.1', '-p', "$script:QaPortRedis", 'flushdb') -TimeoutSeconds 15
    if ($flush.ExitCode -eq 0) { Write-QaLog 'Redis FLUSHDB 完成' } else { Write-QaLog "Redis FLUSHDB 失败 (exit=$($flush.ExitCode))，继续" 'WARN' }

    if (-not (Test-Path -LiteralPath $script:QaUpstreamJar -PathType Leaf)) {
        throw "上游 jar 不存在（clean verify 未产出）: $($script:QaUpstreamJar)"
    }
    $inst.build.jarExists = $true
    $inst.build.jarSha256 = Get-FileSha256 -Path $script:QaUpstreamJar
    Save-Instance

    # ---------- 6. 两轮夹具 ----------
    Write-QaStep '6/8 夹具（readiness.env / readiness2.env）'
    $fixtureRequired = @(
        'JIANGNAN_TEST_PASSENGER', 'JIANGNAN_TEST_OTHER_PASSENGER', 'JIANGNAN_TEST_PASSWORD',
        'JIANGNAN_TEST_ADMIN', 'JIANGNAN_TEST_ADMIN_PASSWORD',
        'JIANGNAN_TEST_ORDER_PASSENGER', 'JIANGNAN_TEST_CANCEL_FLOW', 'JIANGNAN_TEST_CANCEL_PASSENGER',
        'JIANGNAN_TEST_RISK_R1', 'JIANGNAN_TEST_RISK_R2', 'JIANGNAN_TEST_RISK_R3', 'JIANGNAN_TEST_DRIVER',
        'JIANGNAN_TEST_LIMITED_COUPON', 'JIANGNAN_TEST_EXPIRED_COUPON',
        'JIANGNAN_TEST_COUPON_CAMPAIGN', 'JIANGNAN_TEST_CAMPAIGN_COUPON',
        'JIANGNAN_TEST_BUS_LINE', 'JIANGNAN_TEST_BUS_SCHEDULE'
    )
    $fixtureRuns = @(
        @{ N = 1; EnvFile = $readiness1; Log = $fixtureLog; Exit = $fixtureExit; Step = 'fixture1' },
        @{ N = 2; EnvFile = $readiness2; Log = $fixture2Log; Exit = $fixture2Exit; Step = 'fixture2' }
    )
    foreach ($fr in $fixtureRuns) {
        Set-StartStep $fr.Step 'running'
        if (Test-Path -LiteralPath $fr.EnvFile) { throw "夹具产物已存在（应为新实例）: $($fr.EnvFile)" }
        $fixEnv = @{
            DB_HOST                 = '127.0.0.1'
            DB_PORT                 = "$script:QaPortMySql"
            DB_NAME                 = $dbIt
            DB_USER                 = $fixUser
            DB_PASS                 = $fixPass
            SPRING_DATA_REDIS_HOST  = '127.0.0.1'
            SPRING_DATA_REDIS_PORT  = "$script:QaPortRedis"
            JWT_SECRET              = $jwtSecret
            JIANGNAN_FIXTURE_ENV_FILE = $fr.EnvFile
            MAVEN_OPTS              = '-Dfile.encoding=UTF-8'
        }
        $mvnArgs = @('-B', '-ntp', '-f', 'pom.xml', 'test', '-Dtest=ReadinessFixturesTest', '-DfailIfNoTests=false')
        $r = Invoke-QaProcess -FilePath $mvn -Arguments $mvnArgs -WorkingDirectory $script:QaUpstreamInner -Environment $fixEnv -LogPath $fr.Log -TimeoutSeconds $timeoutFixture
        [System.IO.File]::WriteAllText($fr.Exit, [string]$r.ExitCode + "`n", [System.Text.UTF8Encoding]::new($false))
        $logText = Read-LogText -Path $fr.Log
        if ($r.TimedOut) {
            Show-LogTail -Path $fr.Log -Lines 35 -Title "fixtures$($fr.N).log"
            throw "夹具 #$($fr.N) 超时（${timeoutFixture}s），见 $($fr.Log)"
        }
        if ($r.ExitCode -ne 0) {
            Show-LogTail -Path $fr.Log -Lines 35 -Title "fixtures$($fr.N).log"
            throw "夹具 #$($fr.N) 失败 (exit=$($r.ExitCode))，见 $($fr.Log)"
        }
        if ($logText -notmatch 'Tests run: [1-9]') {
            Show-LogTail -Path $fr.Log -Lines 25 -Title "fixtures$($fr.N).log"
            throw "夹具 #$($fr.N) 未实际运行 ReadinessFixturesTest（日志无 Tests run），见 $($fr.Log)"
        }
        if (-not (Test-Path -LiteralPath $fr.EnvFile -PathType Leaf)) { throw "夹具 #$($fr.N) 未产出 $($fr.EnvFile)" }
        $envMap = Read-EnvFile -Path $fr.EnvFile
        $missingVars = @($fixtureRequired | Where-Object { -not $envMap.Contains($_) -or [string]::IsNullOrWhiteSpace([string]$envMap[$_]) })
        if ($missingVars.Count -gt 0) { throw "夹具 #$($fr.N) 产物缺少变量: $($missingVars -join ', ')" }
        if ([System.IO.FileInfo]::new($fr.EnvFile).Length -le 0) { throw "夹具 #$($fr.N) 产物为空: $($fr.EnvFile)" }
        Set-PrivateAcl -Path $fr.EnvFile
        $testLine = ''
        $m = [regex]::Matches($logText, 'Tests run: \d+, Failures: \d+, Errors: \d+, Skipped: \d+')
        if ($m.Count -gt 0) { $testLine = $m[$m.Count - 1].Value }
        $keyCount = @($envMap.Keys | Where-Object { $_ -like 'JIANGNAN_TEST_*' }).Count
        $inst.steps[$fr.Step] = [ordered]@{
            status     = 'done'
            startedAt  = $inst.steps[$fr.Step].startedAt
            finishedAt = (Get-Date).ToString('o')
            detail     = "$testLine; 产物 $($fr.EnvFile)；JIANGNAN_TEST_* 键 $keyCount 个；不含密码输出"
        }
        Save-Instance
        Write-QaLog "夹具 #$($fr.N) 成功：$testLine；产物 $($fr.EnvFile)（$keyCount 个 JIANGNAN_TEST_* 变量）" 'OK'
    }

    # ---------- 7. 后端 ----------
    Write-QaStep '7/8 启动后端 API (18088)'
    Set-StartStep 'backend-start' 'running'
    $backendEnv = @{
        DB_HOST                 = '127.0.0.1'
        DB_PORT                 = "$script:QaPortMySql"
        DB_NAME                 = $dbIt
        DB_USER                 = $appUser
        DB_PASS                 = $appPass
        SPRING_DATA_REDIS_HOST  = '127.0.0.1'
        SPRING_DATA_REDIS_PORT  = "$script:QaPortRedis"
        JWT_SECRET              = $jwtSecret
    }
    # 环境坑：本机系统 ANSI 代码页为 MS932 时，java.exe 启动器会把命令行中的非 ASCII 路径按错误编码解析
    # （Error: Unable to access jarfile ...），故以工作目录（UTF-16 传递）为上游内层工程、-jar 用相对 ASCII 路径。
    $backendArgs = @(
        '-jar', 'target\jiangnan-travel-1.0.0-SNAPSHOT.jar',
        '--server.address=127.0.0.1',
        "--server.port=$script:QaPortApi",
        '--jiangnan-security.requests-per-minute=600',
        '--mybatis-plus.configuration.log-impl=org.apache.ibatis.logging.nologging.NoLoggingImpl'
    )
    $backendProc = Start-QaDetached -FilePath $java -Arguments $backendArgs -Environment $backendEnv -StdOutLog $backendOut -StdErrLog $backendErr -WorkingDirectory $script:QaUpstreamInner
    $startedBackendPid = [int]$backendProc.Id
    $inst.backend.pid = $startedBackendPid
    $inst.backend.startedAt = (Get-Date).ToString('o')
    Save-Instance
    Write-QaLog "后端进程已拉起: PID=$startedBackendPid，日志 logs/backend.log，等待 /api/bus-line/list 就绪（<=${timeoutBackendReady}s）..."

    $backendReady = $false
    $deadline = (Get-Date).AddSeconds($timeoutBackendReady)
    $lastProbe = $null
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-Process -Id $startedBackendPid -ErrorAction SilentlyContinue)) {
            Show-LogTail -Path $backendOut -Lines 40 -Title 'backend.log'
            Show-LogTail -Path $backendErr -Lines 20 -Title 'backend-stderr.log'
            throw "后端进程提前退出（PID=$startedBackendPid）"
        }
        $probe = Get-HttpProbe -Url "http://127.0.0.1:$script:QaPortApi/api/bus-line/list" -TimeoutSec 3
        $lastProbe = $probe
        if ($probe.Ok) {
            try {
                $null = $probe.Body | ConvertFrom-Json
                $backendReady = $true
                break
            } catch { }
        }
        Start-Sleep -Milliseconds 1000
    }
    if (-not $backendReady) {
        Show-LogTail -Path $backendOut -Lines 40 -Title 'backend.log'
        Show-LogTail -Path $backendErr -Lines 30 -Title 'backend-stderr.log'
        $d = if ($lastProbe) { "HTTP=$($lastProbe.StatusCode) err=$($lastProbe.Error)" } else { '无探测结果' }
        throw "后端未在 ${timeoutBackendReady}s 内就绪（$d，PID=$startedBackendPid）"
    }
    $listeners = @(Get-PortListeners -Port $script:QaPortApi)
    if (@($listeners | Where-Object { $_.ProcessId -eq $startedBackendPid }).Count -eq 0) {
        $desc = ($listeners | ForEach-Object { "PID=$($_.ProcessId) $($_.Name)" }) -join '; '
        throw "端口 $script:QaPortApi 的监听者不是后端进程 PID=$startedBackendPid（实际: $desc）"
    }
    $inst.backend.readyAt = (Get-Date).ToString('o')
    $inst.backend['readyBodyBytes'] = $lastProbe.Body.Length
    $inst.steps['backend-start'] = [ordered]@{
        status     = 'done'
        startedAt  = $inst.steps['backend-start'].startedAt
        finishedAt = (Get-Date).ToString('o')
        detail     = "GET /api/bus-line/list -> HTTP 200 JSON（$($lastProbe.Body.Length) 字节）；PID=$startedBackendPid"
    }
    Save-Instance
    Write-QaLog "后端就绪：GET http://127.0.0.1:$script:QaPortApi/api/bus-line/list -> HTTP 200 JSON（$($lastProbe.Body.Length) 字节），PID=$startedBackendPid" 'OK'

    # ---------- 8. 完成 ----------
    $inst.status = 'running'
    $inst.readyAt = (Get-Date).ToString('o')
    $inst.error = $null
    Save-Instance

    Write-QaStep '8/8 启动完成'
    Write-QaLog "运行实例 $RunId 已就绪 (status=running)" 'OK'
    Write-Host ''
    Write-Host '--------------- 运行实例摘要（不含密码） ---------------' -ForegroundColor Cyan
    Write-Host "RunId        : $RunId"
    Write-Host "运行目录     : $runDir"
    Write-Host "instance.json: $instancePath"
    Write-Host "MySQL        : 127.0.0.1:$script:QaPortMySql  (库: $dbUnit / $dbIt; 账号: $migUser, $appUser, $fixUser, $roUser, root)"
    Write-Host "Redis        : 127.0.0.1:$script:QaPortRedis"
    Write-Host "后端 API     : http://127.0.0.1:$script:QaPortApi  (PID=$startedBackendPid)"
    Write-Host "转发器端口   : $script:QaPortRelay（由 harness 的负向用例按需启动）"
    Write-Host "凭据文件     : $runEnvPath 与 secrets/*.cnf（仅当前用户/SYSTEM/Administrators 可读；请勿外传）"
    Write-Host "夹具产物     : $readiness1 ; $readiness2"
    Write-Host "报告目录     : $reportsRunDir ; $reportsUpDir"
    Write-Host '后续命令     :'
    Write-Host "  powershell -File `"$(Join-Path $PSScriptRoot 'verify.ps1')`" -RunId $RunId -Suite smoke"
    Write-Host "  powershell -File `"$(Join-Path $PSScriptRoot 'stop.ps1')`" -RunId $RunId"
    Write-Host "  powershell -File `"$(Join-Path $PSScriptRoot 'stop.ps1')`" -RunId $RunId -Cleanup"
    Write-Host '--------------------------------------------------------' -ForegroundColor Cyan
    $exitCode = 0
}
catch {
    $errMsg = $_.Exception.Message
    Write-QaLog "启动失败：$errMsg" 'FAIL'
    try {
        $inst.status = 'failed'
        $inst.error = $errMsg
        $inst.failedAt = (Get-Date).ToString('o')
        Save-Instance
    } catch { }
    Write-QaLog '正在清理本次已启动的进程（仅处理本脚本拉起的 PID）...' 'WARN'
    $cleanupNotes = @()
    try { $cleanupNotes = Invoke-StartCleanup } catch { $cleanupNotes = @("清理异常: $($_.Exception.Message)") }
    try {
        $inst.cleanup = @($cleanupNotes)
        $inst.steps['cleanup'] = [ordered]@{
            status     = 'done'
            startedAt  = (Get-Date).ToString('o')
            finishedAt = (Get-Date).ToString('o')
            detail     = ($cleanupNotes -join '; ')
        }
        Save-Instance
    } catch { }
    foreach ($n in $cleanupNotes) { Write-QaLog "清理: $n" 'WARN' }
    Write-QaLog "实例 $RunId 标记为 failed（目录保留以便排查；可用 stop.ps1 -RunId $RunId -Cleanup 清理）" 'FAIL'
    $exitCode = 1
}
exit $exitCode
