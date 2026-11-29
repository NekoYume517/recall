// RC-31：`curve --buckets 100` 把**非空**桶打印成 `[0.0007, 0.0007)`
// （2026-11-29 第二十三轮，外部复审报的第 1 条）
//
// 复现（修复前，native release）：
//
//   $ cat sixty-vs-86s.jsonl        # a: 间隔 60 s；b: 间隔 86.4 s
//   $ recall curve --log sixty-vs-86s.jsonl --buckets 100
//   [0.0007, 0.0007)    100.00%  ##############################
//   [0.0010, 0.0010]    100.00%  ##############################
//
// **两条都是坏的**：`[x, x)` 在集合语义上是空集，桶里却有元素；末桶 `[x, x]`
// 退化成单点。真实边界是 `[0.00069, 0.00070)` 与 `[0.00099, 0.00100)`
// （= [59.6 s, 60.5 s) 与 [85.5 s, 86.4 s)）。
//
// 定性：这是**显示层**缺陷，不是分桶边界算错——桶宽 0.00001 天（0.86 s），
// 4 位小数把上界与下界舍成了同一串。判据必须能把这两件事分开：
//   A. 标签不许退化（`lo` 与 `hi` 打印成同一串）——只管显示；
//   B. 标签区间必须**真的包含**落在这个桶里的样本，且与未格式化的真实边界
//      一致（差不超过半个显示单位）——这条若红就是边界算错。
//
// 修法：标签精度不再只看桶宽（基数 1/2/3/4 位），而是继续往上抬到「没有桶
// 退化」为止（上限 12 位），见 `curve_label_digits`。
//
// RC-33 追加（2026-11-30）：只「不退化」还不够——两端都朝里收也能满足它
// （真桶 `[0.00091, 0.00104]` 印成 `[0.0009, 0.0010]`，上界比样本还小）。
// 现在两端**朝外**取整（下界 floor / 上界 ceil），包含性由
// `curve_label_containment_wbtest.mbt` 单独锁；本文件的三条只保证
// 「不退化 / 样本可读 / 格点上档位不变」。
//
// 证伪：把 `curve_label_digits` 换回「只看桶宽」的 4 位上限，A 与 B 同时红
// （B 会报样本 0.0006944444 不在 `[0.0007, 0.0007)` 里）。

///|
/// 复现用的最小日志：一张卡 60 秒间隔、另一张 86.4 秒间隔（0.0006944444 /
/// 0.001 天）。两点都带一次零间隔首条，与 `examples/reviews.jsonl` 的形状一致。
fn rc31_log() -> @lib.ReviewLog {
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
/// 与 `cmd_curve` 同一套口径：桶宽决定基数位数，再按「不许退化」抬精度。
fn rc31_labels() -> Array[String] {
  let curve = @lib.retention_curve(rc31_log(), 100)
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
  let digits = curve_label_digits(curve, base)
  let labels : Array[String] = []
  for i, row in curve {
    if row.0 == 0.0 && row.1 == 0.0 {
      labels.push(zero_interval_label(row, false))
    } else {
      labels.push(
        curve_bucket_label(row.0, row.1, digits, i + 1 == curve.length()),
      )
    }
  }
  labels
}

///|
test "RC-31: 非空桶的标签不许退化成 [x, x)（上下界必须打印得不同）" {
  let curve = @lib.retention_curve(rc31_log(), 100)
  let labels = rc31_labels()
  assert_eq(labels.length(), curve.length())
  // 哨兵：这份日志恰好造出两个非空正间隔桶，且 4 位小数不够用。
  assert_eq(curve.length(), 2)
  assert_true(curve[0].1 - curve[0].0 < 0.0001)
  for i, row in curve {
    if !(row.0 == 0.0 && row.1 == 0.0) {
      // RC-33 起两端朝外取整（下界 floor / 上界 ceil），不再用最近取整。
      let digits = curve_label_digits(curve, 4)
      let lo = fmt_scaled(scaled_floor(row.0, digits), digits)
      let hi = fmt_scaled(scaled_ceil(row.1, digits), digits)
      if lo == hi {
        fail(
          "桶 \{i} 的标签退化了：\{labels[i]}（真实边界 \{row.0} / \{row.1}）",
        )
      }
    }
  }
}

///|
test "RC-31b: 标签区间必须真的包含桶里的样本（区分「显示舍入」与「边界算错」）" {
  let curve = @lib.retention_curve(rc31_log(), 100)
  let digits = curve_label_digits(curve, 4)
  // 两个样本值（天）：60 s 与 86.4 s。
  let samples = [0.0006944444, 0.001]
  for s in samples {
    let mut hits = 0
    for i, row in curve {
      let is_last = i + 1 == curve.length()
      let inside = if is_last {
        s >= row.0 && s <= row.1
      } else {
        s >= row.0 && s < row.1
      }
      if inside {
        hits = hits + 1
        // 标签里的两个数必须是**真实边界**按当前精度、按 RC-33 的取整方向
        // （下界 floor / 上界 ceil）打印出来的串——不是另一套边界。
        let label = curve_bucket_label(row.0, row.1, digits, is_last)
        let want = "[" +
          fmt_scaled(scaled_floor(row.0, digits), digits) +
          ", " +
          fmt_scaled(scaled_ceil(row.1, digits), digits) +
          (if is_last { "]" } else { ")" })
        if label != want {
          fail("标签 \{label} 与真实边界 \{want} 不一致")
        }
        // 样本落在区间内 ⇒ 标签的上下界必须能区分，否则读起来样本不在其中。
        if fmt_scaled(scaled_floor(row.0, digits), digits) ==
          fmt_scaled(scaled_ceil(row.1, digits), digits) {
          fail(
            "样本 \{s} 落在桶 \{i}，但它的标签看起来是空区间：\{label}",
          )
        }
      }
    }
    if hits != 1 {
      fail("样本 \{s} 落在 \{hits} 个桶里（应恰好 1 个）")
    }
  }
  // 末桶闭区间：最大样本必须落在带 `]` 的最后一桶。
  let last = curve[curve.length() - 1]
  assert_true(samples[1] <= last.1)
  assert_true(curve_bucket_label(last.0, last.1, digits, true).has_suffix("]"))
}

///|
test "RC-31c: 桶宽 ≥ 1e-4 天且桶沿落在格点上时，标签逐字不变" {
  // 10 天间隔 / 10 桶 ⇒ 桶宽 1 天、桶沿 9.0/10.0 都在 1 位小数的格点上
  // ⇒ 位数 1，floor/ceil（RC-33）与最近取整给出同一个串。
  let log = @lib.ReviewLog::new()
  log.push(@lib.ReviewEvent::new("c", 1700000000L, 1699999509L, Good, 0.0))
  log.push(@lib.ReviewEvent::new("c", 1700864000L, 1700000000L, Good, 10.0))
  let curve = @lib.retention_curve(log, 10)
  // 只有一个正间隔样本 10.0 ⇒ 只有末桶 `[9.0, 10.0]`（闭区间）。
  assert_eq(curve.length(), 1)
  assert_eq(curve_label_digits(curve, 1), 1)
  assert_eq(curve_bucket_label(curve[0].0, curve[0].1, 1, true), "[9.0, 10.0]")
}
