// ============================================================================
// 第四轮变异测试（round-4x）：CLI 侧的缺失锁
//
// 对应存活变异体（均为"行为已改变、原测试套件全绿"）：
//   M04x-17 main.mbt:61   diag() 不看 diag_enabled 闸
//   M04x-18 main.mbt:140  arg_flag_on 把任何非目标 token 都当成"开"
//   M04x-19 main.mbt:125  should_emit_diag 真值表（机读正文 + 无 stderr ⇒ 静默）
//   M04x-20 main.mbt:154  machine_output_from_args 只认 --json / --anki
//   M04x-21 main.mbt:3449/3451 argv_tail 的循环边界与步进
//   M04x-22 main.mbt:1160 effective_retention 对 (0, 0.1] 的夹取
//   M04x-23 main.mbt:1352 fmt_decimal_percent 的整十分支
//   M04x-24 main.mbt:556  parse_double_loose 拒绝尾部残留字符
//   M04x-25 main.mbt:3341 `--help` / `-h` / `help` 三个别名
// ============================================================================

///|
/// 跑一次 `run_cli`，把两条流分开收集，并恢复三个进程级全局
/// （`stdout_sink` / `stderr_sink` / `diag_enabled`）。
fn mt4x_run(args : Array[String]) -> (Int32, Array[String], Array[String]) {
  let saved_out = stdout_sink.val
  let saved_err = stderr_sink.val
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
test "M04x-17 diag() 只在 diag_enabled 为真时写出" {
  let saved_err = stderr_sink.val
  let saved_gate = diag_enabled.val
  let msgs : Array[String] = []
  stderr_sink.val = fn(m) { msgs.push(m) }
  diag_enabled.val = true
  diag("hint-1")
  assert_eq(msgs.length(), 1)
  diag_enabled.val = false
  diag("hint-2")
  assert_eq(msgs.length(), 1)
  stderr_sink.val = saved_err
  diag_enabled.val = saved_gate
}

///|
test "M04x-18 arg_flag_on 只认 --name / --name=value" {
  assert_eq(arg_flag_on(["--json"], "json"), true)
  assert_eq(arg_flag_on(["--json=false"], "json"), false)
  assert_eq(arg_flag_on(["--json=0"], "json"), false)
  assert_eq(arg_flag_on(["--json=true"], "json"), true)
  assert_eq(arg_flag_on(["--anki"], "json"), false)
  assert_eq(arg_flag_on(["--other"], "json"), false)
  assert_eq(arg_flag_on([], "json"), false)
}

///|
test "M04x-19 should_emit_diag 真值表" {
  assert_eq(should_emit_diag(true, true), true)
  assert_eq(should_emit_diag(true, false), true)
  assert_eq(should_emit_diag(false, true), false)
  assert_eq(should_emit_diag(false, false), true)
}

///|
test "M04x-20 machine_output_from_args 只认 --json / --anki" {
  assert_eq(machine_output_from_args(["--json"]), true)
  assert_eq(machine_output_from_args(["--anki"]), true)
  assert_eq(machine_output_from_args(["--days", "5"]), false)
  assert_eq(machine_output_from_args([]), false)
}

///|
test "M04x-21 argv_tail 从 argv_prefix 起逐个搬运、不重不漏" {
  let argv = ["p0", "p1", "p2", "p3", "p4"]
  let got = argv_tail(argv)
  assert_eq(got.length(), argv.length() - argv_prefix.to_int())
  assert_eq(got[0], argv[argv_prefix.to_int()])
  assert_eq(got[got.length() - 1], "p4")
}

///|
test "M04x-22 effective_retention 对 fsrs 把 (0, 0.5) 夹到 0.5、无效值回退 0.9" {
  assert_true(effective_retention("fsrs", 0.05) == 0.5)
  assert_true(effective_retention("fsrs", 0.4) == 0.5)
  assert_true(effective_retention("fsrs", 0.995) == 0.99)
  assert_true(effective_retention("fsrs", 0.0) == 0.9)
  assert_true(effective_retention("fsrs", 0.0 / 0.0) == 0.9)
  assert_true(effective_retention("sm2", 0.7) == 0.7)
}

///|
test "M04x-23 fmt_decimal_percent 整十/非整十两条分支" {
  assert_eq(fmt_decimal_percent(10), "0.1")
  assert_eq(fmt_decimal_percent(50), "0.5")
  assert_eq(fmt_decimal_percent(90), "0.9")
  assert_eq(fmt_decimal_percent(99), "0.99")
}

///|
test "M04x-24 parse_double_loose 拒绝尾部残留字符" {
  assert_true(parse_double_loose("1.5") == Some(1.5))
  match parse_double_loose("1.5x") {
    None => ()
    Some(_) => fail("\"1.5x\" 应被拒绝")
  }
  match parse_double_loose("1.5.2") {
    None => ()
    Some(_) => fail("\"1.5.2\" 应被拒绝")
  }
  match parse_double_loose("") {
    None => ()
    Some(_) => fail("空串应被拒绝")
  }
}

///|
test "M04x-25 --help / -h / help 三个别名都走帮助（exit 0）" {
  for alias in ["--help", "-h", "help"] {
    let (code, _out, _err) = mt4x_run([alias])
    assert_eq(code, 0)
  }
}
