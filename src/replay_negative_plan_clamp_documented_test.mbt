// ============================================================================
// RC-22-4：`due_at` 不晚于上次复习时，样本被整段丢弃（第二十二轮发现，
// 2026-11-29 §33.5 第 1 条收口：机制查清、文档改正、语义裁决落笔）
//
// 现象（第二十二轮实测，日志只有一行 `due_at` 不同）：
//
//   5 条间隔均为 1 天的复习，第 2..6 条的 due_at = 上次复习 − 3 天 ⇒
//   replay 三个偏差读数全 0，与「准时」逐字节相同。
//   也就是说：一个用户每次都提前 3 天复习，与每次都准时复习，在本工具的
//   三个指标上完全不可区分。
//
// 机制（本轮查清，此前两份注释都写错了）：
//
//   replay.mbt:  planned = days_between(prev_reviewed, ev.due_at)
//                scheduled = if planned > 0 { planned } else { 0 }
//   采样门槛:    if has_prev && scheduled > 0.0 { ...才计样本... }
//
//   planned <= 0 ⇒ scheduled = 0 ⇒ **不满足 `scheduled > 0`** ⇒ 该样本整个
//   不计。所以「提前 N 天」不是被记成 0，而是**没有进样本**；读数里的 0 是
//   「无意见」，不是「偏差为 0」。它与「计划值正好等于上次复习」（§4.1 第 3 条）
//   走的是同一条路。
//
// 两处此前写错的、本轮改正的说法：
//   * 本文件旧头注释 + replay.mbt 旧注释：说 `ReviewEvent::new` 把 due_at
//     夹到 reviewed_at —— 错。它只夹 elapsed_days，due_at 原样进出（log.mbt）。
//   * API.md §4.1 第 2 条：说负计划值「记成整段逾期，signed = +3、late = 1.0」
//     —— 错。实测 due_at = 上次复习 − 3 天、elapsed = 4 ⇒ 全 0、样本数 0。
//     那条描述的行为在代码里从未发生过。
//   旧 RC-22-4c 的 +3 是真的，但它量的不是负计划值：它的 fixture 是
//   `reviewed = t0+4d, due = t0+1d`，due_at **晚于**上次复习，planned = +1 > 0，
//   样本计入，diff = 4 − 1 = +3 —— 这是一次正当的「逾期 3 天」，与夹取无关。
//
// 语义裁决（§33.5 第 1 条要的那句话）：
//   **`due_at <= 上一条 reviewed_at` 是合法输入，语义是「该样本对间隔偏差
//   无意见」。** 不改成「提前 N 天」：due_at 是调度器上一次给的到期时刻，
//   它早于本次复习只说明用户在到期前就复习了，但日志里没有「原计划多久」
//   这个量（首条事件同理），任何把它折成负偏差的公式都是在造数据。
//   要区分「提前」与「准时」，消费方拿原始日志自己算
//   `days_between(prev.reviewed_at, ev.due_at)` —— 这一条写进 API.md。
//   这与当前行为完全一致，所以**不改任何历史日志的读数**。
// ============================================================================

///|
/// 造一份「同间隔、不同 due 偏移」的日志：`n` 条事件，相邻间隔 `gap` 天，
/// 第 i 条（i>=1）的 `due_at = 上一条 reviewed_at + (gap + offset) 天`。
/// 于是 planned = gap + offset（常数），actual = elapsed = gap。
fn rc22_due_offset_log(n : Int32, gap : Int64, offset : Int64) -> ReviewLog {
  let log = ReviewLog::new()
  let t0 : Timestamp = 1700000000L
  log.push(ReviewEvent::new("a", t0, t0, Good, 0.0))
  let mut i = 1
  while i < n {
    let at = t0 + 86400L * gap * i.to_int64()
    let prev = t0 + 86400L * gap * (i - 1).to_int64()
    log.push(
      ReviewEvent::new(
        "a",
        at,
        prev + 86400L * (gap + offset),
        Good,
        gap.to_double(),
      ),
    )
    i = i + 1
  }
  log
}

///|
test "RC-22-4a: 计划值晚于上次复习时，读数对 due_at 敏感（RC-19-2 守卫）" {
  let base = replay(
    rc22_due_offset_log(6, 1L, 0L),
    AnyScheduler::Fsrs(Fsrs::new()),
  )
  let late = replay(
    rc22_due_offset_log(6, 1L, 4L),
    AnyScheduler::Fsrs(Fsrs::new()),
  )
  // 计划 5 天、实际 1 天 ⇒ 用户提前 4 天，带符号偏差为 −4
  assert_true((late.signed_interval_error_days + 4.0).abs() < 0.000001)
  assert_true((base.signed_interval_error_days - 0.0).abs() < 0.000001)
  assert_true(late.interval_error_days > 3.9)
}

///|
test "RC-22-4b: 计划值早于上次复习时三个读数全 0（已签字：样本不计入）" {
  // planned = 1 − 4 = −3 ≤ 0 ⇒ scheduled 夹成 0 ⇒ 不进样本。
  let early = replay(
    rc22_due_offset_log(6, 1L, 0L - 4L),
    AnyScheduler::Fsrs(Fsrs::new()),
  )
  let ontime = replay(
    rc22_due_offset_log(6, 1L, 0L),
    AnyScheduler::Fsrs(Fsrs::new()),
  )
  // 「准时」：planned = 1 > 0，样本计入，diff = 1 − 1 = 0
  assert_eq(ontime.signed_interval_error_days, 0.0)
  assert_eq(early.interval_error_days, 0.0)
  assert_eq(early.signed_interval_error_days, 0.0)
  assert_eq(early.late_review_ratio, 0.0)
  // 与「准时」逐字段相同 —— 这正是要写进文档的那条限制：
  // 「提前」与「准时」在重放读数里不可区分。
  assert_eq(early.interval_error_days, ontime.interval_error_days)
  assert_eq(early.signed_interval_error_days, ontime.signed_interval_error_days)
  assert_eq(early.late_review_ratio, ontime.late_review_ratio)
}

///|
test "RC-22-4c: 真·负计划值不进样本，而不是记成整段逾期" {
  // 这是 API.md §4.1 第 2 条此前写错的那条。单条事件：
  //   planned = due_at − 上次复习 = −3 天，actual = elapsed = 4 天。
  // 若按「夹成 0 再记整段逾期」会得 signed = +4 − 0 = +4、late = 1.0。
  // 实测（2026-11-29）：全 0。因为采样门槛是 `scheduled > 0`，夹成 0 之后
  // 样本被整个丢掉 —— 是「无意见」，不是「逾期」。
  let log = ReviewLog::new()
  let t0 : Timestamp = 1700000000L
  log.push(ReviewEvent::new("a", t0, t0, Good, 1.0))
  log.push(ReviewEvent::new("a", t0 + 86400L * 4L, t0 - 86400L * 3L, Good, 4.0))
  let r = replay(log, AnyScheduler::Fsrs(Fsrs::new()))
  assert_eq(r.signed_interval_error_days, 0.0)
  assert_eq(r.interval_error_days, 0.0)
  assert_eq(r.late_review_ratio, 0.0)
  // 与「计划值正好等于上次复习」对照：读数相同。两者走的是同一个门槛。
  let log2 = ReviewLog::new()
  log2.push(ReviewEvent::new("a", t0, t0, Good, 1.0))
  log2.push(ReviewEvent::new("a", t0 + 86400L * 4L, t0, Good, 4.0))
  let r2 = replay(log2, AnyScheduler::Fsrs(Fsrs::new()))
  assert_eq(r2.signed_interval_error_days, r.signed_interval_error_days)
}

///|
test "RC-22-4d: 对照 —— due_at 晚于上次复习时，同样的 elapsed 记成逾期" {
  // 与 4c 成对，证明 4c 的 0 不是「elapsed 没读到」。只把 due_at 从
  // t0 − 3d 挪到 t0 + 1d（planned = +1 > 0，进样本），其余逐字相同：
  // diff = 4 − 1 = +3，late = 1.0。旧 4c 测到的就是这个数，只是把 planned
  // 写成了 −3。
  let log = ReviewLog::new()
  let t0 : Timestamp = 1700000000L
  log.push(ReviewEvent::new("a", t0, t0, Good, 1.0))
  log.push(ReviewEvent::new("a", t0 + 86400L * 4L, t0 + 86400L * 1L, Good, 4.0))
  let r = replay(log, AnyScheduler::Fsrs(Fsrs::new()))
  assert_eq(r.signed_interval_error_days.to_string(), "3")
  assert_eq(r.late_review_ratio, 1.0)
}

///|
test "RC-22-4e: 样本数证明「不计入」而非「记成 0」" {
  // 4b/4c 的三个读数都是 0，光看读数分不清「样本进去了、偏差恰好 0」和
  // 「样本根本没进去」。把一个正当样本（planned=+4，diff=−3）与一个负计划
  // 样本混在同一份日志里：若负计划样本被计成 diff=+N，均值会被拉偏；
  // 若被丢弃，均值恰好等于那一个正当样本的 −3。
  let log = ReviewLog::new()
  let t0 : Timestamp = 1700000000L
  log.push(ReviewEvent::new("a", t0, t0, Good, 1.0))
  // 正当样本：reviewed = t0+1d，due = t0+4d ⇒ planned 4，actual 1，diff −3
  log.push(ReviewEvent::new("a", t0 + 86400L, t0 + 86400L * 4L, Good, 1.0))
  // 负计划样本：due_at 必须早于**它的**上一条 reviewed_at（t0+1d）才会被丢弃。
  // 第一版这里写 due = t0+4d，那比 t0+1d 晚 ⇒ planned = +3，样本照常计入
  // （diff = +1），均值成了 −1 —— fixture 没造出想测的东西。现在 due = t0。
  log.push(ReviewEvent::new("a", t0 + 86400L * 5L, t0, Good, 4.0))
  let r = replay(log, AnyScheduler::Fsrs(Fsrs::new()))
  assert_eq(r.signed_interval_error_days.to_string(), "-3")
  assert_eq(r.late_review_ratio, 0.0)
}
