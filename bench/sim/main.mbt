// bench/sim/main.mbt — `simulate` 的定点基准（不同 days / new_per_day / review_limit）
//
// 为什么单独一个包：`simulate` 的成本由 (days, new_per_day, review_limit) 三者
// 决定，而不是由日志大小决定。主 bench 只能测一组固定参数，看不到「大 days」
// 这一维——而它正是旧实现 O(days × cards) 全表扫描最吃亏的地方。
//
//   moon run --release --target wasm-gc bench/sim -- [reps]

///|
#cfg(not(target="js"))
let argv_prefix : Int32 = 1

///|
#cfg(target="js")
let argv_prefix : Int32 = 2

///|
fn main {
  let argv = @env.args()
  let rest : Array[String] = []
  let mut i = argv_prefix
  while i < argv.length() {
    rest.push(argv[i])
    i = i + 1
  }
  let reps : Int32 = if rest.length() > 0 { parse_int(rest[0]) } else { 2 }
  // 与 CLI 的量级守卫一致的几档（都在 cli_* 上限内）
  let configs : Array[(String, Int32, Int32, Int32)] = [
    ("d90-n20-rl200", 90, 20, 200),
    ("d90-n20-rl50", 90, 20, 50),
    ("d500-n20-rl200", 500, 20, 200),
    ("d2000-n20-rl200", 2000, 20, 200),
    ("d2000-n20-rl20", 2000, 20, 20),
    ("d5000-n20-rl200", 5000, 20, 200),
    ("d20000-n1-rl200", 20000, 1, 200),
    ("d2000-n50-rl500", 2000, 50, 500),
  ]
  let s = @lib.AnyScheduler::by_name("fsrs")
  for cfg in configs {
    let (name, days, per_day, rl) = cfg
    let mut first = 0.0
    let mut best = 1.0e18
    let mut tail = 0
    let mut trev = 0
    let mut k = 0
    while k < reps {
      // 每轮重建 config：grade_fn 是有状态 LCG 闭包，复用会让第 2 轮起
      // 跑在另一条随机流上（数值都变了），before/after 就不可比。
      let c : @lib.SimConfig = {
        days,
        new_per_day: per_day,
        review_limit: rl,
        desired_retention: 0.9,
        grade_fn: @lib.grade_policy_with_seed("realistic", 20240101L),
        seed: 20240101L,
      }
      let t = @cbench.monotonic_clock_start()
      let r = @lib.simulate(s, c)
      let ms = @cbench.monotonic_clock_end(t) / 1000.0
      tail = r.final_backlog
      trev = r.total_reviews
      if k == 0 {
        first = ms
      }
      if ms < best {
        best = ms
      }
      k = k + 1
    }
    println(
      "SIM\t" +
      name +
      "\t" +
      fmt(first) +
      "\t" +
      fmt(best) +
      "\tfinal_backlog=" +
      tail.to_string() +
      "\ttotal_reviews=" +
      trev.to_string(),
    )
  }
}

///|
fn parse_int(s : String) -> Int32 {
  let mut acc = 0
  let mut i = 0
  while i < s.length() {
    let c = s[i]
    if c < '0' || c > '9' {
      return 1
    }
    acc = acc * 10 + (c.to_int() - 48)
    i = i + 1
  }
  if acc < 1 {
    1
  } else {
    acc
  }
}

///|
fn fmt(x : Double) -> String {
  let scaled = @math.round(x * 1000.0).to_int64()
  (scaled / 1000L).to_string() + "." + pad3(scaled % 1000L)
}

///|
fn pad3(v : Int64) -> String {
  let s = v.to_string()
  if s.length() == 1 {
    "00" + s
  } else if s.length() == 2 {
    "0" + s
  } else {
    s
  }
}
