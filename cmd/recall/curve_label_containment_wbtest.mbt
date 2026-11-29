// RC-33：标签的**上界**被截断，样本落在打印区间之外（2026-11-30 第三十六轮）
//
// 复现（修复前，native release）：
//
//   # 一个桶：[0.00091, 0.00104]，桶里唯一的样本是 0.00104
//   $ recall curve --log hi-trunc.jsonl --buckets 8
//   [0.0009, 0.0010]    100.00%  ##############################
//
// 打印出来的上界 0.0010 **比桶里最大的样本 0.00104 还小**——区间不空，却也
// 不含自己的样本。上一轮（RC-31）的判据只要求「两端打印得不一样」，
// `[0.0009, 0.0010]` 满足它：两个端点确实不同，只是**都朝里收**。
//
// 根因不是位数，是**取整方向**：`hi` 用了最近取整（截断）。修法是两端朝外取整
// （下界 floor、上界 ceil），于是「打印区间 ⊇ 真区间」由构造保证；位数仍按
// 「不退化 / 不放大 / 非邻不重叠」抬，但那是第二位的事。
//
// 判据（这次锁性质，不锁长相）：
//   1. 包含性：每个非空桶 printed_lo <= true_lo 且 printed_hi >= true_hi；
//   2. 样本落点：桶里**每一个**样本都落在打印区间内（特别是逼近上界的）；
//   3. 端点可区分：lo 与 hi 打印成不同的串（必要条件，不是充分条件）；
//   4. 非邻不重叠：相隔一桶以上的打印区间不得相交（相邻允许在桶沿叠一格，
//      那是「同一桶沿 + 朝外取整」的必然结果，见 `curve_labels_degraded`）；
//   5. 零间隔桶：仍走 `zero_interval_label`，且不参与抬精度。
//
// 证伪：把 `scaled_ceil` 改回 `scaled_floor`（= 修复前的截断方向），第 1、2 条
// 立刻红，并报出具体桶、样本、真上界与打印上界。

///|
/// 复现用日志：一个桶 `[0.00091, 0.00104]`，样本恰在上界。
fn rc33_hi_sample_log() -> @lib.ReviewLog {
  let log = @lib.ReviewLog::new()
  log.push(@lib.ReviewEvent::new("a", 1700000000L, 1699999509L, Good, 0.0))
  log.push(@lib.ReviewEvent::new("a", 1700000090L, 1700000000L, Good, 0.00104))
  log
}

///|
/// 与 `cmd_curve` 同一套口径：基数位数 → `curve_label_digits`。
fn rc33_digits(curve : Array[(Double, Double, Double)]) -> Int32 {
  let width0 = curve[0].1 - curve[0].0
  let base : Int32 = if width0 >= 1.0 {
    1
  } else if width0 >= 0.1 {
    2
  } else if width0 >= 0.01 {
    3
  } else {
    4
  }
  curve_label_digits(curve, base)
}

///|
/// 老写法（RC-31 那版，上界用最近取整）——只用来做「它必然违反包含性」的
/// 反向自证，不参与生产路径。
fn rc33_legacy_label(
  lo : Double,
  hi : Double,
  digits : Int32,
  is_last : Bool,
) -> String {
  let close = if is_last { "]" } else { ")" }
  "[" + fmt_float(lo, digits) + ", " + fmt_float(hi, digits) + close
}

///|
test "RC-33: 打印区间必须包含桶的真实区间（上界朝外取整）" {
  let curve = @lib.retention_curve(rc33_hi_sample_log(), 8)
  let digits = rc33_digits(curve)
  let scale = curve_scale(digits)
  assert_eq(curve.length(), 1)
  let row = curve[0]
  // 反向自证：**修复前**用的是 4 位（旧判据只看「两端不同」，0.0009 vs 0.0010
  // 就算通过了），那一版把上界截到真上界下面 —— 这正是 RC-33 报的现象。
  let legacy_digits = 4
  let legacy_hi = fmt_float(row.1, legacy_digits)
  let legacy_val = match parse_double_loose(legacy_hi) {
    Some(v) => v
    None => -1.0
  }
  assert_true(legacy_val < row.1)
  assert_true(!rc33_interval_contains(legacy_hi, row.1))
  // 正判据：每个非空桶两端都朝外。
  //
  // 容差只用来吸收**浮点噪声**：桶沿是 `width*k` 算出来的，`0.00091` 的真值
  // 可能是 `0.0009099999999999999`（差 1e-16 天 = 1e-11 格）。`scaled_floor`
  // 的噪声吸附阈值是 1e-6 格，这里用同一个阈值，两边自洽；RC-33 那个缺陷是
  // **40 格**的截断，照样红。
  let tol = 1.0e-6 / scale
  for i, r in curve {
    if r.0 == 0.0 && r.1 == 0.0 {
      continue
    }
    let lo_p = scaled_floor(r.0, digits).to_double() / scale
    let hi_p = scaled_ceil(r.1, digits).to_double() / scale
    if lo_p > r.0 + tol {
      fail("桶 \{i} 的打印下界 \{lo_p} 大于真实下界 \{r.0}")
    }
    if hi_p < r.1 - tol {
      fail("桶 \{i} 的打印上界 \{hi_p} 小于真实上界 \{r.1}")
    }
  }
}

///|
/// 一个按 `digits` 位打印出来的数，是否仍然 `>= x`（即没有被向下截断）。
///
/// 这里**不留容差**：RC-33 报的就是「差 4e-5 也算出界」——`0.0010 < 0.00104`
/// 是实打实的截断，给它留一格容差等于把缺陷豁免掉。
fn rc33_interval_contains(printed : String, x : Double) -> Bool {
  match parse_double_loose(printed) {
    None => false
    Some(v) => v >= x
  }
}

///|
test "RC-33b: 桶里的每一个样本都必须落在打印区间内（含逼近上界的样本）" {
  // 两份 fixture：一份样本恰在上界（0.00104），一份是 60 s / 86.4 s。
  let cases : Array[(@lib.ReviewLog, Int32, Array[Double])] = [
    (rc33_hi_sample_log(), 8, [0.00104]),
    (rc33_sixty_log(), 100, [0.0006944444, 0.001]),
  ]
  for case in cases {
    let (log, buckets, samples) = case
    let curve = @lib.retention_curve(log, buckets)
    let digits = rc33_digits(curve)
    let scale = curve_scale(digits)
    for s in samples {
      // 找到真正包含 s 的桶（末桶闭区间）。
      let mut found = false
      for i, r in curve {
        if r.0 == 0.0 && r.1 == 0.0 {
          continue
        }
        let is_last = i + 1 == curve.length()
        let inside = if is_last {
          s >= r.0 && s <= r.1
        } else {
          s >= r.0 && s < r.1
        }
        if inside {
          found = true
          let lo_p = scaled_floor(r.0, digits).to_double() / scale
          let hi_p = scaled_ceil(r.1, digits).to_double() / scale
          if s < lo_p || s > hi_p {
            fail(
              "桶 \{i} 的真实区间 [\{r.0}, \{r.1}] 里有样本 \{s}，而打印区间 [\{lo_p}, \{hi_p}] 不含它",
            )
          }
          let label = curve_bucket_label(r.0, r.1, digits, is_last)
          let want = "[" +
            fmt_scaled(scaled_floor(r.0, digits), digits) +
            ", " +
            fmt_scaled(scaled_ceil(r.1, digits), digits) +
            (if is_last { "]" } else { ")" })
          if label != want {
            fail("标签 \{label} 与两端朝外的构造 \{want} 不一致")
          }
        }
      }
      if !found {
        fail("样本 \{s} 不在任何桶里——分桶本身错了")
      }
    }
  }
}

///|
test "RC-33c: 端点可区分（必要条件，不是充分条件）" {
  let curve = @lib.retention_curve(rc33_hi_sample_log(), 8)
  let digits = rc33_digits(curve)
  for i, r in curve {
    if r.0 == 0.0 && r.1 == 0.0 {
      continue
    }
    let lo_s = fmt_scaled(scaled_floor(r.0, digits), digits)
    let hi_s = fmt_scaled(scaled_ceil(r.1, digits), digits)
    if lo_s == hi_s {
      fail("桶 \{i} 的标签退化：[\{lo_s}, \{hi_s})")
    }
  }
}

///|
test "RC-33d: 非邻桶的打印区间不许重叠（相邻允许在桶沿叠一格）" {
  let curve = @lib.retention_curve(rc33_examples_log(), 10)
  let digits = rc33_digits(curve)
  // 全部用定点整数比较：浮点上 `18.0 - 17.9` 是 0.10000000000000142，
  // 拿它跟「一格」比会误判成「超过一格」。
  let los : Array[Int64] = []
  let his : Array[Int64] = []
  for r in curve {
    if !(r.0 == 0.0 && r.1 == 0.0) {
      los.push(scaled_floor(r.0, digits))
      his.push(scaled_ceil(r.1, digits))
    }
  }
  assert_true(los.length() >= 5)
  for i in 0..<los.length() {
    for j in (i + 2)..<los.length() {
      if los[j] < his[i] {
        fail(
          "非邻桶 \{i} 与 \{j} 的打印区间重叠：上界 \{his[i]} 越过了下界 \{los[j]}（格 \{digits}）",
        )
      }
    }
    // 相邻桶只许在桶沿处相接：重叠不得超过一格。
    if i + 1 < los.length() && his[i] - los[i + 1] > 1L {
      fail(
        "相邻桶 \{i}/\{i + 1} 重叠超过一格：\{his[i]} vs \{los[i + 1]}（格 \{digits}）",
      )
    }
  }
}

///|
test "RC-33e: 零间隔桶标签不变，且不参与抬精度" {
  // 直接造两组同形曲线，只差有没有 `(0, 0)` 那一行：位数必须相同。
  let nonzero : Array[(Double, Double, Double)] = [
    (0.0, 0.00104, 1.0),
    (0.00104, 0.00208, 0.5),
  ]
  let with_zero : Array[(Double, Double, Double)] = [
    (0.0, 0.0, 1.0),
    (0.0, 0.00104, 1.0),
    (0.00104, 0.00208, 0.5),
  ]
  assert_eq(curve_label_digits(with_zero, 4), curve_label_digits(nonzero, 4))
  // 零间隔桶的标签仍然是那条独立文案，不参与 `[lo, hi)` 渲染。
  let label = zero_interval_label(with_zero[0], false)
  assert_true(label.contains("零间隔"))
  assert_false(label.contains("00104"))
}

///|
/// 60 s / 86.4 s 那份 fixture（与 RC-31 的同名用例同源）。
fn rc33_sixty_log() -> @lib.ReviewLog {
  let log = @lib.ReviewLog::new()
  log.push(@lib.ReviewEvent::new("a", 1700000000L, 1699999509L, Good, 0.0))
  log.push(
    @lib.ReviewEvent::new("a", 1700000060L, 1700000000L, Good, 0.0006944444),
  )
  log.push(@lib.ReviewEvent::new("b", 1700000000L, 1699999509L, Good, 0.0))
  log.push(@lib.ReviewEvent::new("b", 1700000087L, 1700000000L, Good, 0.001))
  log
}

///|
/// `examples/reviews.jsonl`（10 桶时 10 个非空桶）。
fn rc33_examples_log() -> @lib.ReviewLog {
  try {
    let text = @fs.read_file_to_string("examples/reviews.jsonl")
    match @lib.ReviewLog::from_jsonl(text) {
      Ok(log) => log
      Err(_) => @lib.ReviewLog::new()
    }
  } catch {
    _ => @lib.ReviewLog::new()
  }
}
