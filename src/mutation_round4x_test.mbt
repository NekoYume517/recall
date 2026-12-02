// ============================================================================
// 第四轮变异测试（round-4x）：锁定存活变异体暴露的**缺失锁**
//
// 每个用例对应一个"行为已改变、但原测试套件全部通过"的存活变异体。
// 判据来自文件的合同注释 / API.md 明文承诺，不是凭空加断言：
//
//   M04x-01  scheduler.mbt:380  clamp_retrievability 上界 1.0 -> 1.1
//            （合同：retrievability 返回值在 [0,1]）
//   M04x-02  scheduler.mbt:116  with_params(19 项) 被误判成"不足 19 项"
//            （合同：接受 FSRS-5 原生 19 项）
//   M04x-03  scheduler.mbt:179  with_params_and_retention(18 项) 未回退默认
//            （合同：不足 19 项回退官方默认）
//   M04x-04  fsrs.mbt:510      interval_days(NaN, ·) 不再是 1 天
//            （合同：NaN/Infinity 兜底 1 天）
//   M04x-05  fsrs.mbt:293      stability_after_success 负稳定性未落 0.1 下限
//            （R-6/RC-7：非正 S 直接回 0.1）
//   M04x-06  fsrs.mbt:604      stability<=0 但 phase!=New 未按首次复习处理
//   M04x-07  leitner.mbt:20    leitner_default_boxes() 与默认实例不一致
//   M04x-08  leitner.mbt:64    with_intervals(1, [·]) 被误拒
//   M04x-09  leitner.mbt:139   非正间隔表项兜底值不是 1 天
//   M04x-10  leitner.mbt:257   逾期保持率分母错用乘法
//   M04x-11  sm2.mbt:150       SM-2 间隔下限不是 1 天
//   M04x-12  replay.mbt:104    首条事件被计入间隔偏差（无前驱语义丢失）
//   M04x-13  anki.mbt:162      仅含制表符的字段未被引号包裹
//   M04x-14  anki.mbt:163      仅含回车的字段未被引号包裹
//   M04x-15  log.mbt:450       指数写法评分字面量被 2^53 守卫误伤
//   M04x-16  log.mbt:479       17 位纯整数评分字面量逃过 2^53 守卫
// ============================================================================

///|
test "M04x-01 clamp_retrievability 上界恰为 1.0（值域契约 [0,1]）" {
  assert_true(clamp_retrievability(1.5) == 1.0)
  assert_true(clamp_retrievability(2.0) == 1.0)
  assert_true(clamp_retrievability(1.0) == 1.0)
  assert_true(clamp_retrievability(0.25) == 0.25)
}

///|
test "M04x-02 Fsrs::with_params 保留恰好 19 项权重" {
  let w19 : Array[Double] = []
  for i in 0..<19 {
    w19.push(0.5 + i.to_double())
  }
  let f = Fsrs::with_params(w19)
  assert_eq(f.weights().length(), 19)
  assert_true(approx_default(f.weights()[0], 0.5))
  assert_true(approx_default(f.weights()[18], 18.5))
}

///|
test "M04x-03 with_params_and_retention 不足 19 项回退官方默认（21 项）" {
  let w18 : Array[Double] = []
  for i in 0..<18 {
    w18.push(1.0)
  }
  let f = Fsrs::with_params_and_retention(w18, 0.8)
  assert_eq(f.weights().length(), 21)
  assert_true(approx_default(f.desired_retention(), 0.8))
}

///|
test "M04x-04 interval_days 对 NaN 稳定性回 1 天（非有限兜底）" {
  let nan = 0.0 / 0.0
  assert_true(interval_days(nan, 0.9) == 1.0)
  // +Infinity 走 100 年上限，与 NaN 走 1 天是两条不同的兜底
  assert_true(interval_days(1.0 / 0.0, 0.9) == 36500.0)
}

///|
test "M04x-05 stability_after_success 负稳定性回 0.1（整数 w[9] 下亦成立）" {
  // w[9] = 1.0 ⇒ pow(s, -1)；s = -0.5 时是 -2.0（**有限**），
  // 收尾的 !is_finite 守卫拦不住，只有前置守卫能落 0.1。
  let w = fsrs_default_w()
  w[9] = 1.0
  assert_true(stability_after_success(w, 5.0, -0.5, 0.9, 3) == 0.1)
}

///|
test "M04x-06 stability<=0 的已复习卡仍按首次复习处理（phase=Learning）" {
  // `is_first = phase == New || stability <= 0.0`：后半句独立成立。
  // 手工构造（pub(all)）的 Review 卡带 stability=0 时，第一次 Good 应进 Learning。
  let st : CardState = {
    ..CardState::new("c1", 0L),
    stability: 0.0,
    difficulty: 5.0,
    reps: 2,
    phase: Review,
  }
  let out = Fsrs::new().review(st, Good, 86400L)
  assert_eq(out.phase, Learning)
  assert_eq(out.reps, 3)
}

///|
test "M04x-07 leitner_default_boxes() 与默认实例的盒数一致" {
  assert_eq(leitner_default_boxes(), 5)
  assert_eq(Leitner::new().boxes, leitner_default_boxes())
  assert_eq(leitner_default_intervals().length(), leitner_default_boxes())
}

///|
test "M04x-08 Leitner::with_intervals 接受 boxes==1（下界是 1 不是 2）" {
  match Leitner::with_intervals(1, [4.0]) {
    Ok(l) => assert_eq(l.boxes, 1)
    Err(_) => fail("boxes==1 应被接受")
  }
}

///|
test "M04x-09 Leitner 非正间隔表项兜底 1 天" {
  let l : Leitner = { boxes: 1, intervals: [-5.0], }
  let st = l.init("c1", 0L)
  assert_true(st.interval_days == 1.0)
}

///|
test "M04x-10 Leitner 逾期保持率 = 1 - 逾期天数/间隔" {
  // 间隔 4 天、逾期 2 天 ⇒ R = 1 - 2/4 = 0.5
  let st : CardState = {
    ..CardState::new("c1", 0L),
    stability: 4.0,
    difficulty: 2.0,
    reps: 1,
    interval_days: 4.0,
    phase: Review,
  }
  let r = Leitner::new().retrievability(st, 2L * 86400L)
  assert_true(approx_default(r, 0.5))
}

///|
test "M04x-11 sm2_next_interval 间隔下限恰为 1 天" {
  // prev=0.1、EF=2.5 ⇒ round(0.25)=0 ⇒ 落 1 天下限（不是 1.1）
  assert_true(sm2_next_interval(0.1, 2.5, 2, Good) == 1.0)
  assert_true(sm2_next_interval(0.1, 2.5, 5, Good) == 1.0)
}

///|
test "M04x-12 replay 首条事件不计入间隔偏差（无前驱语义）" {
  let log = ReviewLog::new()
  // due_at 比 reviewed_at 晚 4 天：若首条事件被当作有前驱，会凭空多出一个 −4 天的样本
  log.push(ReviewEvent::new("c1", 0L, 4L * 86400L, Good, 0.0))
  let res = replay(log, AnyScheduler::by_name("fsrs"))
  assert_eq(res.total_reviews, 1)
  assert_true(res.interval_error_days == 0.0)
  assert_true(res.late_review_ratio == 0.0)
}

///|
test "M04x-13 Anki 导出对仅含制表符的字段加引号" {
  let out = export_anki_tsv([CardState::new("A\tB", 0L)], "fsrs")
  assert_true(out.contains("\"A\tB\""))
}

///|
test "M04x-14 Anki 导出对仅含回车的字段加引号" {
  let out = export_anki_tsv([CardState::new("A\rB", 0L)], "fsrs")
  assert_true(out.contains("\"A\rB\""))
}

///|
test "M04x-15 指数写法评分字面量不受 2^53 整数守卫影响" {
  // API 明文：带小数/指数的写法走 round 归一化，不按原文判 2^53。
  // 1e11 = 100000000000，应被接受并归一到 Easy。
  let line = "{\"card_id\":\"c1\",\"reviewed_at\":1,\"due_at\":0,\"grade\":1e11,\"elapsed_days\":0}\n"
  match ReviewLog::from_jsonl(line) {
    Ok(log) => assert_eq(log.length(), 1)
    Err(_) => fail("指数写法 1e11 应被接受")
  }
}

///|
test "M04x-16 17 位纯整数评分字面量被 2^53 守卫拒收" {
  // 1e16 = 10000000000000000，17 位十进制，> 2^53，必须报数据错误。
  let line = "{\"card_id\":\"c1\",\"reviewed_at\":1,\"due_at\":0,\"grade\":10000000000000000,\"elapsed_days\":0}\n"
  match ReviewLog::from_jsonl(line) {
    Ok(_) => fail("1e16（17 位整数）应被拒绝")
    Err(_) => ()
  }
}

///|
test "M04x-16b 恰好 2^53 的纯整数字面量仍被接受（守卫边界）" {
  // 9007199254740992 = 2^53，16 位，恰好可精确表示 ⇒ 接受。
  let line = "{\"card_id\":\"c1\",\"reviewed_at\":1,\"due_at\":0,\"grade\":9007199254740992,\"elapsed_days\":0}\n"
  match ReviewLog::from_jsonl(line) {
    Ok(log) => assert_eq(log.length(), 1)
    Err(_) => fail("2^53 本身应被接受")
  }
}
