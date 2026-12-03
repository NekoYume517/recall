# bench/ab_simulate.ps1 — simulate 的 before/after 逐配置墙钟（同一台机器、同一份输入）
#
# 用法：
#   pwsh -File bench/ab_simulate.ps1 -Reps 3
#
# 做法：把 src/simulate.mbt 换成 HEAD 版本跑一遍、换回工作区版本跑一遍。
# 每一轮都重建 SimConfig（`grade_fn` 是有状态 LCG），所以两次测的是同一份模拟。
# 输出：bench/results/AB-simulate.md（表格，可直接贴进报告）。

param([int]$Reps = 3, [string]$Target = "wasm-gc")

$ErrorActionPreference = "Stop"
$env:MOON_HOME = "D:\code\moonbit\audit\toolchain\1.0.0-rc1"
$env:Path = "$env:MOON_HOME\bin;" + $env:Path
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root
New-Item -ItemType Directory -Force -Path bench/results | Out-Null

function RunSim([string]$tag) {
  $out = moon run --release --target $Target bench/sim -- $Reps 2>&1 | Where-Object { $_ -match '^SIM\t' }
  Set-Content -Path "bench/results/_sim_$tag.txt" -Value $out -Encoding utf8
  return $out
}

$bak = "bench/results/_simulate_wt.mbt"
Copy-Item src/simulate.mbt $bak -Force
try {
  git show "HEAD:src/simulate.mbt" | Set-Content src/simulate.mbt -Encoding utf8
  $old = RunSim "old"
}
finally {
  Copy-Item $bak src/simulate.mbt -Force
}
$new = RunSim "new"

# 解析
function Parse($lines) {
  $h = [ordered]@{}
  foreach ($l in $lines) {
    $p = $l -split "`t"
    if ($p.Count -ge 6) { $h[$p[1]] = [double]$p[3] }   # best_ms
  }
  return $h
}
$ho = Parse $old
$hn = Parse $new

$sb = @()
$sb += "| 配置 (days / new-per-day / review-limit) | 优化前 (ms) | 优化后 (ms) | 加速 |"
$sb += "|---|---:|---:|---:|"
foreach ($k in $ho.Keys) {
  $o = $ho[$k]; $n = $hn[$k]
  $ratio = if ($n -gt 0) { $o / $n } else { 0 }
  $sb += ("| {0} | {1:F1} | {2:F1} | **{3:F1}x** |" -f $k, $o, $n, $ratio)
}
$sb | Set-Content bench/results/AB-simulate.md -Encoding utf8
$sb | Write-Host
