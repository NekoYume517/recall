# bench/ab_cli_sim.ps1 — CLI 级 before/after（真实路径：含进程启动 + 守卫 + 输出）
#
#   pwsh -File bench/ab_cli_sim.ps1 -Reps 3 -Target wasm-gc
#
# 与 ab_simulate.ps1 的区别：这里跑的是**用户真正敲的命令**，包含
#   - 进程启动（moonrun / node）
#   - 四道量级守卫（含运行时工作预算；撞预算的配置会 exit 2）
#   - 表格输出
# 所以「大 days + 小 review-limit」这类会被预算中止的配置，这里测到的是
# **中止那一刻**的墙钟，那才是用户实际等的时长。

param([int]$Reps = 3, [string]$Target = "wasm-gc")

$ErrorActionPreference = "Stop"
$env:MOON_HOME = "D:\code\moonbit\audit\toolchain\1.0.0-rc1"
$env:Path = "$env:MOON_HOME\bin;" + $env:Path
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$artifact = switch ($Target) {
  "wasm" { "_build/wasm/release/build/cmd/recall/recall.wasm" }
  "wasm-gc" { "_build/wasm-gc/release/build/cmd/recall/recall.wasm" }
  "js" { "_build/js/release/build/cmd/recall/recall.js" }
}

$cases = @(
  @{ name = "simulate d90 n20 rl200";          args = @("simulate", "--scheduler", "fsrs", "--days", "90", "--new-per-day", "20", "--review-limit", "200") },
  @{ name = "simulate d90 n20 rl50";           args = @("simulate", "--scheduler", "fsrs", "--days", "90", "--new-per-day", "20", "--review-limit", "50") },
  @{ name = "simulate d2000 n20 rl200";        args = @("simulate", "--scheduler", "fsrs", "--days", "2000", "--new-per-day", "20", "--review-limit", "200") },
  @{ name = "simulate d5000 n20 rl200 (abort)"; args = @("simulate", "--scheduler", "fsrs", "--days", "5000", "--new-per-day", "20", "--review-limit", "200") },
  @{ name = "advice d90 rl200";                args = @("advice", "--scheduler", "fsrs", "--days", "90", "--review-limit", "200") }
)

function Invoke-Once([string[]]$cliArgs) {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  if ($Target -eq "js") { & node $artifact @cliArgs *> $null }
  else { & moonrun $artifact @cliArgs *> $null }
  $sw.Stop()
  return $sw.Elapsed.TotalMilliseconds
}

function RunAll([string]$tag) {
  $h = [ordered]@{}
  foreach ($cs in $cases) {
    $first = Invoke-Once $cs.args
    $best = $first
    for ($i = 1; $i -lt $Reps; $i++) {
      $t = Invoke-Once $cs.args
      if ($t -lt $best) { $best = $t }
    }
    $h[$cs.name] = $best
  }
  $h | ConvertTo-Json | Set-Content "bench/results/_cli_$tag.json" -Encoding utf8
  return $h
}

# 先把两个版本都构建好
$bak = "bench/results/_simulate_wt.mbt"
Copy-Item src/simulate.mbt $bak -Force
moon build --release --target $Target 2>&1 | Out-Null
$new = RunAll "new"
try {
  git show "HEAD:src/simulate.mbt" | Set-Content src/simulate.mbt -Encoding utf8
  moon build --release --target $Target 2>&1 | Out-Null
  $old = RunAll "old"
}
finally {
  Copy-Item $bak src/simulate.mbt -Force
  moon build --release --target $Target 2>&1 | Out-Null
}

$sb = @()
$sb += "| 真实 CLI 路径 | 优化前 (ms) | 优化后 (ms) | 加速 |"
$sb += "|---|---:|---:|---:|"
foreach ($k in $old.Keys) {
  $o = $old[$k]; $n = $new[$k]
  $r = if ($n -gt 0) { $o / $n } else { 0 }
  $sb += ("| {0} | {1:F0} | {2:F0} | **{3:F2}x** |" -f $k, $o, $n, $r)
}
$sb | Set-Content "bench/results/AB-cli-$Target.md" -Encoding utf8
$sb | Write-Host
