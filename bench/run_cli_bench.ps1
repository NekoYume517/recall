# bench/run_cli_bench.ps1 — 用**已构建的产物**直接跑 CLI 路径，逐路径计时。
#
# 为什么不用 `moon run`：它每次都做一次 manifest 检查 + 进程启动，实测固定
# 开销 250 ms 上下，会把 10 ms 级的路径完全淹没。这里直接调 moonrun（wasm /
# wasm-gc）或 node（js），只测「进程启动 + 目标路径」。
#
# 用法：
#   pwsh -File bench/run_cli_bench.ps1 -Tag BASE
# 输出：
#   bench/results/<Tag>-cli-<target>.tsv   （可 diff）
#
# 每条路径跑 REPS 次，取**最小**值（热）与**第一次**值（冷）。

param(
  [string]$Tag = "BASE",
  [int]$Reps = 3
)

$ErrorActionPreference = "Stop"
$env:MOON_HOME = "D:\code\moonbit\audit\toolchain\1.0.0-rc1"
$env:Path = "$env:MOON_HOME\bin;" + $env:Path
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$results = Join-Path $root "bench/results"
New-Item -ItemType Directory -Force -Path $results | Out-Null

$artifacts = @{
  "wasm"    = "_build/wasm/release/build/cmd/recall/recall.wasm"
  "wasm-gc" = "_build/wasm-gc/release/build/cmd/recall/recall.wasm"
  "js"      = "_build/js/release/build/cmd/recall/recall.js"
}

function Invoke-Once {
  param([string]$Target, [string[]]$CliArgs)
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  if ($Target -eq "js") {
    & node $artifacts[$Target] @CliArgs *> $null
  }
  else {
    & moonrun $artifacts[$Target] @CliArgs *> $null
  }
  $sw.Stop()
  return $sw.Elapsed.TotalMilliseconds
}

# 路径表：名字 → 参数
$paths = [ordered]@{}
$paths["help"] = @("--help")
foreach ($log in @("10k", "100k")) {
  $p = "bench/data/log-$log.jsonl"
  foreach ($s in @("fsrs", "sm2", "leitner")) {
    $paths["replay:${log}:${s}"] = @("replay", "--log", $p, "--scheduler", $s)
  }
  $paths["replay-json:${log}"] = @("replay", "--log", $p, "--scheduler", "fsrs", "--json")
  $paths["replay-anki:${log}"] = @("replay", "--log", $p, "--scheduler", "fsrs", "--anki")
  $paths["compare:${log}"] = @("compare", "--log", $p, "--a", "sm2", "--b", "fsrs")
  $paths["stats:${log}"] = @("stats", "--log", $p)
  foreach ($b in @(10, 1000, 10000)) {
    $paths["curve:${log}:${b}"] = @("curve", "--log", $p, "--buckets", "$b")
  }
}
foreach ($log in @("frac-10k", "frac-100k")) {
  $p = "bench/data/$log.jsonl"
  foreach ($b in @(10, 1000, 10000)) {
    $paths["curvefrac:${log}:${b}"] = @("curve", "--log", $p, "--buckets", "$b")
  }
}
$paths["simulate:90d"] = @("simulate", "--scheduler", "fsrs", "--days", "90", "--new-per-day", "20", "--review-limit", "200")
$paths["advice:90d"] = @("advice", "--scheduler", "fsrs", "--days", "90", "--review-limit", "200")

foreach ($target in @("wasm", "wasm-gc", "js")) {
  if (-not (Test-Path $artifacts[$target])) {
    Write-Host "skip $target (no artifact)"
    continue
  }
  $out = Join-Path $results "$Tag-cli-$target.tsv"
  $lines = @()
  foreach ($name in $paths.Keys) {
    $args = $paths[$name]
    $first = Invoke-Once -Target $target -CliArgs $args
    $best = $first
    for ($i = 1; $i -lt $Reps; $i++) {
      $t = Invoke-Once -Target $target -CliArgs $args
      if ($t -lt $best) { $best = $t }
    }
    $line = "CLI`t$target`t$name`t{0:F3}`t{1:F3}" -f $first, $best
    $lines += $line
    Write-Host $line
  }
  Set-Content -Path $out -Value $lines -Encoding utf8
}
