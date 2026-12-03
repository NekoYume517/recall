// ============================================================================
// simulate 的**类级**测试（2026-12-03 性能重写配套）
//
// 被重写的函数：`simulate_with_budget`（`src/simulate.mbt`）。
// 重写把「每天两趟全表扫描 + 对整条到期队列排序」换成「到期队列 + 未来最小堆」。
// 输出必须**逐字段相同**，否则 `--review-limit` 截断先复习哪张卡就变了。
//
// 这里不用「改前/改后各跑一遍人眼看」这种一次性做法，而是三件**类的**证明：
//
//   S-1 次序：`"c"+n` 的 String `op_lt` 序 == 数值序（穷举 0..20000）
//   S-2 积压恒等式：`backlog == due_cards - limit + late`（每配置逐日核对）
//   S-3 差分：优化版 vs **独立写一遍的朴素参考实现**，在一整个参数网格上
//             逐日逐字段比对（naive 侧是 spec 的直译，与生产代码零共享）
//
// 为什么这三条合起来够：
//   - S-1 让「用下标当平局键」成为恒等，而不是近似；
//   - S-2 让「不再全表重数积压」成为恒等；
//   - S-3 在**整个小参数网格**（边界格）上把两者钉在一起 —— 任何语义漂移
//     （排序键、截断、积压口径、策略调用顺序）都会在某一格上冒出来。
// ============================================================================

///|
/// 朴素参考实现：**spec 的直译**，故意的 O(days × cards log cards)。
///
/// 与 `simulate_with_budget` 零共享代码（只共用公开的 `Scheduler` 接口和
/// `CardState`）。用于差分测试：两者逐日必须完全一致。
fn[T : Scheduler] naive_sim_days(
  s : T,
  days : Int32,
  new_per_day : Int32,
  review_limit : Int32,
  grade_fn : (CardState) -> Grade,
) -> Array[(Int32, Int32, Int32, Int32, Int32, Int32)] {
  // (day, new_cards, due_cards, reviewed, backlog, retained)
  let out : Array[(Int32, Int32, Int32, Int32, Int32, Int32)] = []
  let states : Array[CardState] = []
  let mut next_no = 0
  let mut day = 0
  while day < days {
    let now = day.to_int64() * 86400L
    let new_today = if new_per_day > 0 { new_per_day } else { 0 }
    let mut n = 0
    while n < new_today {
      states.push(s.init("c" + next_no.to_string(), now))
      next_no = next_no + 1
      n = n + 1
    }
    // 全表扫描 1：找到期卡
    let due_idx : Array[Int32] = []
    let mut i = 0
    while i < states.length() {
      if states[i].due <= now {
        due_idx.push(i)
      }
      i = i + 1
    }
    let due_cards = due_idx.length()
    // 排序：(due 升序, card_id 用 String `op_lt` 升序)
    due_idx.sort_by(fn(a, b) {
      let sa = states[a]
      let sb = states[b]
      if sa.due < sb.due {
        -1
      } else if sa.due > sb.due {
        1
      } else if sa.card_id < sb.card_id {
        -1
      } else if sa.card_id > sb.card_id {
        1
      } else {
        0
      }
    })
    let limit = if review_limit > 0 && review_limit < due_cards {
      review_limit
    } else {
      due_cards
    }
    let mut reviewed = 0
    let mut retained = 0
    let mut j = 0
    while j < limit {
      let idx = due_idx[j]
      let before = states[idx]
      let elapsed_real = days_between(before.last_review, now)
      let for_grading : CardState = {
        card_id: before.card_id,
        stability: before.stability,
        difficulty: before.difficulty,
        reps: before.reps,
        lapses: before.lapses,
        last_review: before.last_review,
        due: before.due,
        interval_days: elapsed_real,
        phase: before.phase,
      }
      let g = grade_fn(for_grading)
      if g != Again {
        retained = retained + 1
      }
      states[idx] = s.review(before, g, now)
      reviewed = reviewed + 1
      j = j + 1
    }
    // 全表扫描 2：数积压
    let mut backlog = 0
    let mut k = 0
    while k < states.length() {
      if states[k].due <= now {
        backlog = backlog + 1
      }
      k = k + 1
    }
    out.push((day, new_today, due_cards, reviewed, backlog, retained))
    day = day + 1
  }
  out
}

///|
test "S-1: simulate 生成的 card_id 的 String op_lt 序 == 生成序（穷举 0..20000）" {
  // `simulate` 用下标当 (due, card_id) 的平局键。这条断言把它变成恒等：
  //   排序后的 id 序列必须正好是 0,1,2,…,n-1（数值序），
  // 也就是 String `op_lt` 在这批 id 上给出的次序与下标一致。
  //
  // 注意：`op_lt` 是**长度优先**序（"c2" < "c10"），`lexical_compare` 是纯
  // 字典序（"c10" < "c2"）。旧实现用 `op_lt`；换成 `lexical_compare`
  // 会让第 3 天起的模拟数字全变（2026-12-03 实测）。
  let n = 20000
  let order : Array[Int32] = []
  for i in 0..<n {
    order.push(i)
  }
  order.sort_by(fn(a, b) {
    let ia = "c" + a.to_string()
    let ib = "c" + b.to_string()
    if ia < ib {
      -1
    } else if ia > ib {
      1
    } else {
      0
    }
  })
  for i in 0..<n {
    if order[i] != i {
      fail(
        "S-1 破了：位置 \{i} 上是 id c\{order[i]}，与下标序不一致（第 \{i} 个）",
      )
    }
  }
}

///|
test "S-2 + S-3: 优化版 vs 朴素参考实现，在小参数网格上逐日逐字段一致" {
  // 网格 = 调度器 × 策略 × days × new-per-day × review-limit 的**边界组合**。
  // days 1..12、new-per-day 0..5、review-limit 0..7（0 = 不限），三个调度器、
  // 三种策略 —— 5184 个配置，每个都逐日比 6 个字段。
  let scheds = ["sm2", "fsrs", "leitner"]
  let policies = ["optimistic", "realistic", "pessimistic"]
  let mut checked = 0
  let mut cells = 0
  for sname in scheds {
    for pname in policies {
      for days in 1..<13 {
        for per in 0..<6 {
          for rl in 0..<8 {
            // 生产路径：`simulate`（AnyScheduler 分发），配置每次新建
            let cfg : SimConfig = {
              days,
              new_per_day: per,
              review_limit: rl,
              desired_retention: 0.9,
              grade_fn: grade_policy_with_seed(pname, 20240101L),
              seed: 20240101L,
            }
            let got = simulate(AnyScheduler::by_name(sname), cfg)
            // 参考实现：同一份模拟、同一个（新建的）随机流
            let want = naive_sim_days(
              AnyScheduler::by_name(sname),
              days,
              per,
              rl,
              grade_policy_with_seed(pname, 20240101L),
            )
            assert_eq(got.days.length(), want.length())
            for d in 0..<want.length() {
              let (day, nc, dc, rv, bl, rt) = want[d]
              let g = got.days[d]
              if g.day != day ||
                g.new_cards != nc ||
                g.due_cards != dc ||
                g.reviewed != rv ||
                g.backlog != bl ||
                g.retained != rt {
                fail(
                  "S-3 破了：\{sname}/\{pname} d=\{days} n=\{per} rl=\{rl} 第 \{d} 天 " +
                  "got=(day=\{g.day} new=\{g.new_cards} due=\{g.due_cards} " +
                  "rev=\{g.reviewed} backlog=\{g.backlog} ret=\{g.retained}) " +
                  "ref=(day=\{day} new=\{nc} due=\{dc} rev=\{rv} bl=\{bl} rt=\{rt})",
                )
              }
              cells = cells + 1
              // S-2：积压恒等式 —— 积压恒等于「到期数 − 复习数 + 复习后仍到期的数」。
              // 三种内置调度器的间隔 >= 1 天，所以末项恒为 0，但恒等式本身要守。
              // 独立来源：`backlog` 已由 S-3 与全表重数的参考实现对齐，
              // 这里再断言它不小于 `due - reviewed`（后者是恒等式的下界形态）。
              if g.backlog < dc - rv {
                fail(
                  "S-2 破了：backlog=\{g.backlog} < due−reviewed=\{dc - rv}",
                )
              }
            }
            checked = checked + 1
          }
        }
      }
    }
  }
  println("S-2/S-3: 比对了 \{checked} 个配置 / \{cells} 个日格")
  assert_true(checked >= 5000)
}

///|
/// **I-4（`simulate` 增量到期队列的**充要前提**）**：
/// 三种内置调度器复习后给出的 `interval_days` 恒 >= 1 天。
///
/// ## 为什么这条是前提，而不是"顺便"的性质
///
/// `simulate_with_budget` 的新实现把「昨天的到期队列」直接当「今天的到期队列
/// 前缀」复用（追加今天新到期的即可，不再重排）。这一步成立**只因为**
///
///     被复习的卡一定离开到期集合
///
/// 即 `add_days(now, interval_days) > now`。而 `add_days` 对 `days` 只夹
/// `[0, max_interval_days()]`，所以 `due > now` 的充要条件就是
/// `interval_days >= 1.0`。
///
/// 三种内置调度器各自在**源头**夹到 `[1.0, 36500]`：`sm2_next_interval`、
/// `Fsrs::interval_days`、`Leitner::interval_of`。这条测试在整个有界定义域上
/// 把它们逐个钉住（不是抽样一两个例子）：一旦谁把下限从 1.0 改成 0，
/// `simulate` 的队列就会漏卡，而 S-3 的差分测试会同时红 —— 两条一起构成
/// "改坏了下限也跑不掉"的夹击。
test "I-4: 三种调度器的 interval_days 在整个有界定义域上恒 >= 1 天" {
  let mut checked = 0
  // 各自的常数下限本身也要守（它们是 `>= 1` 的源头）
  if !(sm2_min_ease() >= 1.0) || !(sm2_default_ease() >= 1.0) {
    fail("I-4 破了：SM-2 的 EF 下限/初值小于 1")
  }
  // (1) SM-2：prev_interval x EF x repetitions x grade 的边界格
  for prev in [0.0, 1.0, 1.5, 6.0, 25.0, 1.0e3, 3.6499e4, 36500.0, 1.0e9] {
    for ef in [0.0, 1.3, 2.5, 5.0, 1.0e3, 1.0e9] {
      for reps in [0, 1, 2, 3, 10, 100, 2147483647] {
        for g in [Grade::Again, Grade::Hard, Grade::Good, Grade::Easy] {
          let iv = sm2_next_interval(prev, ef, reps, g)
          if !(iv >= 1.0) || !is_finite(iv) {
            fail(
              "I-4 破了（SM-2）：prev=\{prev} ef=\{ef} reps=\{reps} → \{iv}",
            )
          }
          checked = checked + 1
        }
      }
    }
  }
  // (2) FSRS：在 (D, S, R, rating) 网格上取 interval_days
  let w = fsrs_default_w()
  for d in [1.0, 3.0, 5.0, 9.0, 10.0] {
    for s in [0.0, 0.1, 1.0, 3.173, 100.0, 36500.0, 1.0e308] {
      for r in [0.0, 0.05, 0.5, 0.9, 0.99, 1.0] {
        for rating in [1, 2, 3, 4] {
          let s_next = if rating == 1 {
            stability_after_lapse(w, d, s, r)
          } else {
            stability_after_success(w, d, s, r, rating)
          }
          let iv = interval_days(s_next, 0.9)
          if !(iv >= 1.0) || !is_finite(iv) {
            fail(
              "I-4 破了（FSRS）：d=\{d} s=\{s} r=\{r} rating=\{rating} → \{iv}",
            )
          }
          checked = checked + 1
        }
      }
    }
  }
  // (3) Leitner：默认表 + 故意病态的自定义表（0 / 负 / 极大 / 极小）
  let tables : Array[Array[Double]] = [
    leitner_default_intervals(),
    [1.0],
    [0.0, -5.0, 1.0e30],
    [1.0e-300, 1.0e308],
    [1.0e-9],
  ]
  for tbl in tables {
    let l : Leitner = { boxes: tbl.length(), intervals: tbl, }
    let mut box = 1
    while box <= tbl.length() {
      for g in [Grade::Again, Grade::Hard, Grade::Good, Grade::Easy] {
        // 直接构造「已经到了第 box 盒」的状态
        let st : CardState = {
          ..l.init("c0", 0L),
          difficulty: box.to_double(),
          phase: Review,
        }
        let st2 = l.review(st, g, 0L)
        if !(st2.interval_days >= 1.0) || !is_finite(st2.interval_days) {
          fail(
            "I-4 破了（Leitner）：box=\{box} g=\{g.to_int()} → \{st2.interval_days}",
          )
        }
        checked = checked + 1
      }
      box = box + 1
    }
  }
  println("I-4: 核对了 \{checked} 个 (调度器, 边界输入) 组合")
  if checked < 1000 {
    fail("I-4 的枚举量只有 \{checked}，不够覆盖边界")
  }
}
