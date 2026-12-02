// RC-43-1：**机读闸吞掉了致命诊断**（2026-12-03 审计，wasm-gc 后端）
//
// ## 现象
//
// `should_emit_diag(has_stderr, machine_output) = has_stderr || !machine_output`
// 这一道闸的注释写得很清楚，目的是「宁可丢掉**提示**也不让正文变形」——
// 针对的是 `replay --json` 里混进一行同刻事件告警，让 out.json 不再是
// 一个 JSON 文档。但它被当成**总闸**接在 `diag()` 上，于是同一道闸也
// 吞掉了**致命**诊断：
//
//   wasm-gc 上 `recall replay --log 不存在的文件 --json`
//     → 退出码 1，stdout 0 字节，stderr 0 字节（实测）
//   wasm-gc 上同一条命令去掉 `--json`
//     → 退出码 1，`数据错误: 无法读取文件 …`
//
// 用户拿到的是「一个字节都没有的失败」。脚本无法区分「文件不存在」
// 「JSON 坏了」「参数写错了」，只能靠猜——而这正是 `load_log` 五条
// 分支各自写了一句原因想避免的事。
//
// ## 为什么这不是「设计决定」
//
// 闸的收益是「正文不变形」，代价是「失败无原因」。但在致命路径上这个
// 权衡**不成立**：致命诊断一定发生在任何数据正文之前（`load_log` 在
// 解析前、守卫在 `emit` 前、用法错误在分发前），此时 stdout 上**没有**
// 正文可变形。闸保护的是一个不存在的正文，代价是抹掉唯一的失败原因。
//
// ## 判据
//
// 三个后端都要满足：失败时**必须**留下原因（在 stderr，或 wasm-gc 上
// 落回 stdout 的那条流）。这台测试直接驱动 `run_cli`，因此在 wasm-gc
// 上红、在 wasm / js 上绿——缺陷本来就只在那一个后端上成立
// （`backend_has_stderr()` 是 `#cfg` 分派的）。

///|
/// 跑一次 `run_cli`，把两条流分开收集。
fn rc43_run(args : Array[String]) -> (Int32, Array[String], Array[String]) {
  let saved_out = stdout_sink.val
  let saved_err = stderr_sink.val
  // ⚠️ `diag_enabled` 是**进程级全局**，`run_cli` 每次都会按
  // `should_emit_diag` 重写它。不恢复它，本文件最后一个用例留下的
  // `false`（机读 + 无 stderr 的后端）就会污染后续用例——
  // `cli_stream_split_wbtest.mbt` 的 `--json` 用例实测因此变红。
  // 这与 `demo_run` 的做法一致（它恢复三样：两个 sink + 闸）。
  let saved_gate = diag_enabled.val
  let out : Array[String] = []
  let err : Array[String] = []
  stdout_sink.val = fn(m) { out.push(m) }
  stderr_sink.val = fn(m) { err.push(m) }
  let code = run_cli(args)
  stdout_sink.val = saved_out
  stderr_sink.val = saved_err
  diag_enabled.val = saved_gate
  (code, out, err)
}

///|
/// 两条流合起来看：wasm-gc 没有独立 stderr，诊断落回 stdout。
fn rc43_all(out : Array[String], err : Array[String]) -> String {
  let sb = StringBuilder()
  for m in out {
    sb.write_string(m)
    sb.write_string("\n")
  }
  for m in err {
    sb.write_string(m)
    sb.write_string("\n")
  }
  sb.to_string()
}

///|
test "RC-43-1a: replay --json 的数据错误必须留下原因（三个后端都算）" {
  let (code, out, err) = rc43_run([
    "replay", "--log", "_build/recall_rc43_missing.jsonl", "--json",
  ])
  assert_eq(code, 1)
  let joined = rc43_all(out, err)
  assert_true(joined.contains("数据错误"))
  assert_true(joined.contains("无法读取文件"))
}

///|
test "RC-43-1b: replay --anki 的数据错误必须留下原因" {
  let (code, out, err) = rc43_run([
    "replay", "--log", "_build/recall_rc43_missing.jsonl", "--anki",
  ])
  assert_eq(code, 1)
  let joined = rc43_all(out, err)
  assert_true(joined.contains("数据错误"))
}

///|
test "RC-43-1c: 机读模式下坏 JSONL 的解析原因必须留下" {
  let path = test_tmp_path("rc43_badline.jsonl")
  let _ = @fs.write_string_to_file(path, "{not json}\n") catch { _ => () }
  let (code, out, err) = rc43_run(["replay", "--log", path, "--json"])
  assert_eq(code, 1)
  let joined = rc43_all(out, err)
  assert_true(joined.contains("数据错误"))
  assert_true(joined.contains("第 1 行"))
}

///|
test "RC-43-1d: 机读模式下的用法错误必须留下原因" {
  let (code, out, err) = rc43_run(["replay", "--log", "x", "--json", "--bogus"])
  assert_eq(code, 2)
  let joined = rc43_all(out, err)
  assert_true(joined.contains("用法错误"))
  assert_true(joined.contains("bogus"))
}

///|
test "RC-43-1e: 机读模式下的未知子命令必须留下原因" {
  let (code, out, err) = rc43_run(["zzzz", "--json"])
  assert_eq(code, 2)
  let joined = rc43_all(out, err)
  assert_true(joined.contains("未知子命令"))
}

///|
test "RC-43-1f: 闸的既有契约不变——机读模式仍然抑制**提示**" {
  // 这条锁的是修法的边界：只放开致命诊断，同刻事件告警这类提示在
  // 「后端无独立 stderr + 写机读正文」时仍然静默（否则 out.json 会被
  // 一行中文告警写脏，退出码却是 0 —— 那是 2026-12-01 复现过的缺陷）。
  assert_false(should_emit_diag(false, true))
  // 有独立 stderr 时提示照常出
  assert_true(should_emit_diag(true, true))
  assert_true(should_emit_diag(true, false))
  assert_true(should_emit_diag(false, false))
}
