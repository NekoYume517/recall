# bench/verify_simulate_equiv.ps1 — 逐字节对照「优化前 / 优化后」的 simulate 输出
#
# 用法（在仓库根目录）：
#   pwsh -File bench/verify_simulate_equiv.ps1 -OldRev HEAD
#
# 做法：把 src/simulate.mbt 暂时换成 `-OldRev` 里的版本，跑一整套 CLI 组合，
# 记下输出；再换回工作区版本跑同一套，逐字节 diff。任何一处不同都会打印出来。
# 结束前一定会把工作区版本放回（finally）。

param([string]$OldRev = "HEAD")

$ErrorActionPreference = "Stop"
$env:MOON_HOME = "D:\code\moonbit\audit\toolchain\1.0.0-rc1"
$env:Path = "$env:MOON_HOME\bin;" + $env:Path
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$work = "bench/results/_equiv"
New-Item -ItemType Directory -Force -Path $work | Out-Null
$targets = @("wasm-gc", "js")

# 覆盖：三调度器 × 三策略 × 多个 (days, per-day, review-limit)
$matrix = @()
foreach ($sched in @("fsrs", "sm2", "leitner")) {
  foreach ($policy in @("optimistic", "realistic", "pessimistic")) {
    foreach ($cfg in @(@(20, 20, 50), @(90, 20, 200), @(90, 20, 50), @(200, 7, 30), @(365, 3, 0))) {
      $matrix += , @($sched, $policy, $cfg[0], $cfg[1], $cfg[2])
    }
  }
}

function Run-Matrix([string]$tag) {
  foreach ($target in $targets) {
    $out = @()
    foreach ($row in $matrix) {
      $sched, $policy, $days, $per, $rl = $row
      $args = @("simulate", "--scheduler", $sched, "--policy", $policy,
        "--days", "$days", "--new-per-day", "$per", "--review-limit", "$rl")
      $text = (moon run --release --target $target cmd/recall -- @args 2>&1) |
        Where-Object { $_ -notmatch '^Warning|^\s*│|^\s*╭|^\s*╰|^\s*┆|^\s*─|^\s*[0-9]+ │|^Warning: \[' }
      $out += "### $target $sched $policy d=$days n=$per rl=$rl"
      $out += $text
    }
    Set-Content -Path "$work/$tag-$target.txt" -Value $out -Encoding utf8
  }
}

# 1) 旧版
$bak = "bench/results/_simulate_worktree.mbt"
Copy-Item src/simulate.mbt $bak -Force
try {
  git show "${OldRev}:src/simulate.mbt" | Set-Content src/simulate.mbt -Encoding utf8
  Run-Matrix "old"
}
finally {
  Copy-Item $bak src/simulate.mbt -Force
}
# 2) 新版（工作区）
Run-Matrix "new"

# 3) 比
$bad = 0
foreach ($target in $targets) {
  $a = Get-Content "$work/old-$target.txt"
  $b = Get-Content "$work/new-$target.txt"
  $d = Compare-Object $a $b
  if ($d) {
    $bad++
    Write-Host "DIFF on $target :"
    $d | Select-Object -First 20 | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
  }
  else {
    Write-Host "IDENTICAL on $target ($($matrix.Count) configs)"
  }
}
if ($bad -eq 0) { Write-Host "ALL IDENTICAL" } else { Write-Host "MISMATCHES: $bad backend(s)"; exit 1 }
