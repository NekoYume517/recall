# bench/ab_small.ps1 — 小配置的**交错** A/B（ABAB），抵消机器漂移
#
#   pwsh -File bench/ab_small.ps1 -Rounds 8
#
# 为什么交错而不是「先全跑 old 再全跑 new」：小配置单次只有几毫秒，机器的
# 频率/GC/后台进程漂移比信号大。每轮都 old→new 各跑一次同一个配置，只在
# 同一轮内比较，取所有轮的中位数。

param([int]$Rounds = 8)

$ErrorActionPreference = "Stop"
$env:MOON_HOME = "D:\code\moonbit\audit\toolchain\1.0.0-rc1"
$env:Path = "$env:MOON_HOME\bin;" + $env:Path
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$base = "D:\code\moonbit\_bench\base\recall\_build\wasm-gc\release\build\cmd\recall\recall.wasm"
$new = "$root\_build\wasm-gc\release\build\cmd\recall\recall.wasm"

$cases = @(
  @{ name = "d90-n20-rl200"; args = @("simulate", "--scheduler", "fsrs", "--days", "90", "--new-per-day", "20", "--review-limit", "200") },
  @{ name = "d90-n20-rl50"; args = @("simulate", "--scheduler", "fsrs", "--days", "90", "--new-per-day", "20", "--review-limit", "50") },
  @{ name = "d500-n20-rl200"; args = @("simulate", "--scheduler", "fsrs", "--days", "500", "--new-per-day", "20", "--review-limit", "200") },
  @{ name = "d2000-n20-rl20"; args = @("simulate", "--scheduler", "fsrs", "--days", "2000", "--new-per-day", "20", "--review-limit", "20") }
)

function Med($xs) {
  $s = $xs | Sort-Object
  $n = $s.Count
  if ($n % 2 -eq 1) { return $s[[int](($n - 1) / 2)] }
  return ($s[$n / 2 - 1] + $s[$n / 2]) / 2
}

function Time-One([string]$artifact, [string[]]$cliArgs) {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  & moonrun $artifact @cliArgs *> $null
  $sw.Stop()
  return $sw.Elapsed.TotalMilliseconds
}

$sb = @()
$sb += "| 小配置 (wasm-gc, 真实 CLI, $Rounds 轮交错, 中位数) | 优化前 (ms) | 优化后 (ms) | 比值 |"
$sb += "|---|---:|---:|---:|"
foreach ($cs in $cases) {
  $o = @()
  $n = @()
  for ($r = 0; $r -lt $Rounds; $r++) {
    $o += Time-One $base $cs.args
    $n += Time-One $new $cs.args
  }
  $mo = Med $o
  $mn = Med $n
  $line = "| {0} | {1:F1} | {2:F1} | **{3:F2}x** |" -f $cs.name, $mo, $mn, ($mo / $mn)
  $sb += $line
  Write-Host $line
}
$sb | Set-Content bench/results/AB-small.md -Encoding utf8
