#requires -Version 7.0
<#
netwatch.ps1 — 出站连接抽样观察（verify.ps1 在 full/probe 套件期间后台启动，用于 R-01 的补强证据）。

每 -IntervalSec 秒读取 <RunDir>/instance.json 中 mysql/redis/backend 的 PID，统计这些进程当前
ESTABLISHED 的 TCP 连接，记录远端地址；远端不是 127.0.0.0/8、::1、0.0.0.0 的连接计为 external。
结果：<OutFile>（JSON 摘要）与 <OutFile>.jsonl（逐样本明细）；收到 -StopFile 或达到 -MaxSeconds 后退出。

边界：这是周期性抽样（Get-NetTCPConnection，默认 2 秒一次），不是抓包、不是强制禁出站；短于采样间隔的
连接可能漏检。本机无管理员权限（admin=False），无法下发防火墙规则或使用独立网络命名空间。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RunDir,
    [Parameter(Mandatory = $true)][string]$OutFile,
    [Parameter(Mandatory = $true)][string]$StopFile,
    [int]$IntervalSec = 2,
    [int]$MaxSeconds = 3600
)
$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }

$instancePath = Join-Path $RunDir 'instance.json'
$jsonlPath = $OutFile + '.jsonl'
$deadline = (Get-Date).AddSeconds($MaxSeconds)
$samples = 0
$externalTotal = 0
$externalAll = [System.Collections.Generic.List[object]]::new()
$maxEstablished = 0
$pidSet = @()
$lastPids = @()
$startedAt = Get-Date
$sawStop = $false

if (Test-Path -LiteralPath $jsonlPath) { Remove-Item -LiteralPath $jsonlPath -Force }

while ((Get-Date) -lt $deadline) {
    if (Test-Path -LiteralPath $StopFile) { $sawStop = $true; break }
    $pids = @()
    try {
        $inst = Get-Content -LiteralPath $instancePath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($cand in @($inst.mysql.pid, $inst.redis.pid, $inst.backend.pid)) {
            if ($null -ne $cand -and [int]$cand -gt 0) { $pids += [int]$cand }
        }
    } catch { }
    $pids = @($pids | Sort-Object -Unique)
    if ($pids.Count -gt 0) { $lastPids = $pids }
    $est = @()
    $external = @()
    if ($pids.Count -gt 0) {
        try {
            $conns = @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue |
                Where-Object { $pids -contains [int]$_.OwningProcess })
            foreach ($c in $conns) {
                $remote = [string]$c.RemoteAddress
                $entry = [ordered]@{
                    pid    = [int]$c.OwningProcess
                    local  = "$($c.LocalAddress):$($c.LocalPort)"
                    remote = "$remote`:$($c.RemotePort)"
                }
                $est += $entry
                $isLoop = $remote -in @('127.0.0.1', '::1', '0.0.0.0', '::') -or $remote -like '127.*'
                if (-not $isLoop) { $external += $entry }
            }
        } catch { }
    }
    $samples++
    if ($est.Count -gt $maxEstablished) { $maxEstablished = $est.Count }
    if ($external.Count -gt 0) {
        $externalTotal += $external.Count
        foreach ($e in $external) { $externalAll.Add($e) }
    }
    $line = [ordered]@{
        ts               = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')
        pids             = $pids
        establishedCount = $est.Count
        externalCount    = $external.Count
        external         = $external
        established      = $est
    } | ConvertTo-Json -Depth 6 -Compress
    [System.IO.File]::AppendAllText($jsonlPath, $line + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
    Start-Sleep -Seconds $IntervalSec
}

$summary = [ordered]@{
    tool          = 'netwatch.ps1'
    runDir        = $RunDir
    startedAt     = $startedAt.ToString('yyyy-MM-dd HH:mm:ss')
    finishedAt    = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    intervalSec   = $IntervalSec
    samples       = $samples
    pids          = $lastPids
    maxEstablished = $maxEstablished
    externalTotal = $externalTotal
    external      = @($externalAll)
    stoppedByFile = $sawStop
    boundary      = '2s Get-NetTCPConnection 抽样；非抓包/非强制禁出站；短于采样间隔的连接可能漏检'
    jsonl         = $jsonlPath
}
[System.IO.File]::WriteAllText($OutFile, (($summary | ConvertTo-Json -Depth 8) + [Environment]::NewLine), [System.Text.UTF8Encoding]::new($false))
