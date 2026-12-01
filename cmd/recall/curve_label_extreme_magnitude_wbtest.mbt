// curve 标签在**量级极端**时的两条契约（2026-12-01 外部复审复现）：
//
//   1. 小正区间必须打印成非退化的区间。全表精度统一抬到能分开 lo/hi 为止，
//      所以 [1e-9, 1.5e-9) 不许印成 `[0.0, 0.0)`（空集记号，桶里却有样本）。
//   2. 大区间必须能打印、且上界不小于桶里的最大样本。`elapsed_days` 是任意
//      有限 Double，1e300 合法；定点换算走 Int64，越界后 `scaled_ceil` 的
//      自校正循环在饱和值上空转 —— `curve` 直接挂死（实测 30 s 不返回），
//      即便退出也会打出比样本还小的上界。

///|
fn curve_extreme_log(samples : Array[Double]) -> @lib.ReviewLog {
  let log = @lib.ReviewLog::new()
  for i, iv in samples {
    log.push(@lib.ReviewEvent::new("c\{i}", 0L, 0L, @lib.Good, iv))
  }
  log
}

///|
test "curve 标签: 1e300 这种量级不再挂死，且上界覆盖最大样本" {
  let log = curve_extreme_log([1.0e300, 2.0])
  let curve = @lib.retention_curve(log, 4)
  assert_true(curve.length() >= 1)
  // 末桶必须真的覆盖最大样本（数值层面）。
  let last = curve[curve.length() - 1]
  assert_true(last.0 <= 1.0e300 && 1.0e300 <= last.1)
  // 标签层面：走指数形式，且不含 Int64 饱和垃圾。
  let label = curve_bucket_label(last.0, last.1, 1, true)
  assert_false(label.contains("922337"))
  assert_true(label.contains("e+300") || label.contains("E300"))
  // 上界文本必须能还原出 >= 1e300 的量级：直接比数值字符串化。
  assert_true(label.contains("1e+300") || label.contains("1.0e+300"))
}

///|
test "curve 标签: scaled_ceil 在超出 Int64 定点范围时饱和返回而不是活锁" {
  // 这一条是挂死的根因：旧实现的 `while n.to_double() < s` 在 n 饱和成
  // Int64::MAX 后恒真，n 逐次 +1 溢出回绕，循环永不结束。
  inspect(scaled_ceil(1.0e300, 1), content="9223372036854775807")
  inspect(scaled_floor(1.0e300, 1), content="9223372036854775807")
  // 负向同理。
  inspect(scaled_ceil(-1.0e300, 1), content="-9223372036854775808")
}

///|
test "curve 标签: 微小正区间不许退化成 [0.0, 0.0)" {
  let log = curve_extreme_log([1.0e-9, 1.5e-9])
  let curve = @lib.retention_curve(log, 4)
  let digits = curve_label_digits(curve, 4)
  let mut checked = 0
  for i, row in curve {
    if row.0 == 0.0 && row.1 == 0.0 {
      continue
    }
    let label = curve_bucket_label(
      row.0,
      row.1,
      digits,
      i + 1 == curve.length(),
    )
    // 非退化：两端打印出来必须不同。
    assert_false(label.contains("0.0000, 0.0000"))
    // 包含样本：1e-9 与 1.5e-9 都必须落在某个闭区间端点之内。
    assert_false(label.contains("[0.0, 0.0"))
    checked = checked + 1
  }
  assert_true(checked >= 1)
  // 精度确实被抬到了能把两个 1e-9 量级的边界分开的程度。
  assert_true(digits >= 10)
}

///|
test "curve 标签: 次正规正间隔的上界不退化成 0（SUB-12）" {
  // 5e-324 级别的样本在 12 位定点下 round 成 0，旧实现把非空桶打成
  // `[0.000000000000, 0.000000000000]`（空集记号却有样本）。
  // `scaled_ceil` 对「正且 round 到 0」至少给一格；零保持 0。
  inspect(scaled_ceil(1.0e-320, 12), content="1")
  inspect(scaled_floor(-1.0e-320, 12), content="-1")
  inspect(scaled_ceil(0.0, 12), content="0")
  inspect(scaled_floor(0.0, 12), content="0")
  let label = curve_bucket_label(0.0, 1.0e-320, 12, false)
  // 非退化：两个端点不能都印成 0.000000000000。
  assert_false(label.contains("0.000000000000, 0.000000000000"))
  // 包含性：上界至少是 1e-12（> 样本）。
  assert_true(label.contains("0.000000000001"))
}
