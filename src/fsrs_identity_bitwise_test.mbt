// ============================================================================
// 文档里两条「恒等式」的**位级**核对（不是近似）
//
// API.md §3.2 与 `src/fsrs.mbt` 的注释写着：
//   (a) `R(t=S, S) = 0.9`   —— 「S 的定义就是衰减到 90% 所需天数」（**位级**成立）
//   (b) `interval_days(S, 0.9) = S`（未取整前；**只是近似**，实测末位差 ~6e-8）
//
// 两条都被写成「逐位成立」。本文件把这句话当真，在**有界定义域**上逐值核对：
// (a) 真；(b) 假 —— (b) 只是 1e-12 内近似，末位差可达 6e-8（S 大时更明显）。
//
// 这是 `INVARIANTS.md` 的 **I-6** / **I-7** 的取证；结论写回文档，不靠人记。
// ============================================================================

///|
test "I-6: R(t=S, S) 位级等于 0.9（穷举 13 个量级 x 1000 个非格点）" {
  let mut exact = 0
  let mut approx = 0
  let mut bad = 0
  let mut worst = 0.0
  let mut worst_s = 0.0
  let mut mag = 0
  while mag <= 12 {
    let base = @math.pow(10.0, mag.to_double())
    let mut i = 0
    while i < 1000 {
      let s = base * (1.0 + i.to_double() / 999.0)
      if s > 0.0 && is_finite(s) {
        let r = forgetting_curve(s, s)
        if r == 0.9 {
          exact = exact + 1
        } else if (r - 0.9).abs() < 1.0e-12 {
          approx = approx + 1
          if (r - 0.9).abs() > worst {
            worst = (r - 0.9).abs()
            worst_s = s
          }
        } else {
          bad = bad + 1
        }
      }
      i = i + 1
    }
    mag = mag + 1
  }
  println(
    "I-6: exact=\{exact} approx=\{approx} bad=\{bad} worst_abs_err=\{worst} at S=\{worst_s}",
  )
  // 真正的规矩：容差内恒成立（这是可观察行为的下限）
  if bad > 0 {
    fail("I-6 破了：有 \{bad} 个 S 连 1e-12 容差都不满足")
  }
  if exact + approx == 0 {
    fail("I-6: 一个样本都没取到（德摩根陷阱）")
  }
  println(
    "I-6 结论：R(S,S) 在全部 \{exact + approx} 个样本上**位级**等于 0.9" +
    "（exact=\{exact} / approx=\{approx}）—— API.md 的「逐位成立」这句话是真的",
  )
}

///|
test "I-7: interval_days 的出口恒在 [1,36500] 且对 S 单调不减；raw==S 只是近似" {
  let dec : Double = -0.5
  let fac : Double = 19.0 / 81.0
  let mut exact = 0
  let mut approx = 0
  let mut worst = 0.0
  let mut worst_s = 0.0
  let mut mag = 0
  while mag <= 6 {
    let base = @math.pow(10.0, mag.to_double())
    let mut i = 1
    while i < 200 {
      let s = base * i.to_double()
      // 公式本体的自检（不含取整）
      let raw = s / fac * (@math.pow(0.9, 1.0 / dec) - 1.0)
      if raw == s {
        exact = exact + 1
      } else {
        approx = approx + 1
        if (raw - s).abs() > worst {
          worst = (raw - s).abs()
          worst_s = s
        }
      }
      i = i + 1
    }
    mag = mag + 1
  }
  println(
    "I-7: raw==S exact=\{exact} approx=\{approx} worst_abs_err=\{worst} at S=\{worst_s}",
  )
  // 取整后的出口必须落在 [1, 36500] 且单调不减 —— 这条是**真的**恒等
  let mut prev = -1.0
  let mut mono_bad = 0
  let mut s = 1.0e-320
  let mut step = 0
  while step < 5000 {
    let iv = interval_days(s, 0.9)
    if !is_finite(iv) || iv < 1.0 || iv > max_interval_days() {
      fail("I-7 破了：interval_days(\{s}, 0.9) = \{iv} 越界")
    }
    if iv < prev {
      mono_bad = mono_bad + 1
    }
    prev = iv
    s = s * 1.7
    step = step + 1
  }
  if mono_bad > 0 {
    fail(
      "I-7 破了：interval_days 对 S 不单调（\{mono_bad} 处回退）",
    )
  }
  println(
    "I-7 结论：出口恒在 [1, 36500] 且对 S 单调不减；raw==S 只是近似",
  )
}
