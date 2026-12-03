// bench — 定时基准脚手架（不是测试，不参与 `moon test` 计数）
//
// 目标：给「同一条路径、同一份输入、before/after 墙钟」一个可复现的架子。
//
//   moon run --release --target wasm bench -- <log.jsonl> [reps]
//
// 输出是**机器可读**的制表符行（`BENCH<TAB>...`），因此可以：
//   * 逐后端各跑一遍，比较 wasm / wasm-gc / js；
//   * 把 before / after 两次输出存文件后 `diff`；
//   * 用 `min` 与 `first` 两列分别代表**热**与**冷**：
//       first = 本进程里第一次跑这条路径（含首次分配/页缓存/编译期惰性初始化）
//       best  = 后续 reps-1 次的**最小值**（热路径的稳定值）
//
// 计时用 `@bench.monotonic_clock_start/end`（core/bench，微秒），不读墙钟时间。
// 每条路径都往 `sink` 里累一个值再在最后打印——否则编译器可以把整段优化掉。
//
// ⚠️ 本文件**只做测量**，不含任何被测逻辑的复制品：所有路径都调用 `@lib` /
// CLI 的真实实现，避免「基准测的是另一份代码」这类自欺。

///|
#cfg(not(target="js"))
let argv_prefix : Int32 = 1

///|
#cfg(target="js")
let argv_prefix : Int32 = 2

///|
fn argv_tail(argv : Array[String]) -> Array[String] {
  let rest : Array[String] = []
  let mut i = argv_prefix
  while i < argv.length() {
    rest.push(argv[i])
    i = i + 1
  }
  rest
}

///|
fn read_text_or_abort(path : String) -> String {
  let r = Some(@fs.read_file_to_string(path)) catch { _ => None }
  match r {
    Some(t) => t
    None => abort("bench: 无法读取文件 " + path)
  }
}

///|
fn parse_or_abort(text : String) -> @lib.ReviewLog {
  let r = Some(@lib.ReviewLog::from_jsonl(text)) catch { _ => None }
  match r {
    None => abort("bench: JSONL 解析抛错")
    Some(Ok(log)) => log
    Some(Err(_)) => abort("bench: JSONL 解析失败")
  }
}

///|
fn tstart() -> @cbench.Timestamp {
  @cbench.monotonic_clock_start()
}

///|
fn tms(t : @cbench.Timestamp) -> Double {
  @cbench.monotonic_clock_end(t) / 1000.0
}

///|
/// 累加器：让每条路径的产物逃逸到「最后一次打印」，防止被优化掉。
let sink : Ref[Double] = { val: 0.0, }

///|
fn keep(x : Double) -> Unit {
  sink.val = sink.val + x
}

///|
/// 一条路径的计时结果。
struct Row {
  name : String
  first_ms : Double
  best_ms : Double
}

///|
fn report(rows : Array[Row], events : Int32, reps : Int32) -> Unit {
  for r in rows {
    println(
      "BENCH\t" +
      r.name +
      "\t" +
      events.to_string() +
      "\t" +
      reps.to_string() +
      "\t" +
      fmt(r.first_ms) +
      "\t" +
      fmt(r.best_ms),
    )
  }
  println("BENCH\tsink\t0\t0\t0\t" + fmt(sink.val))
}

///|
/// 极简正整数解析（这里不引 strconv 的 raise 签名，脚手架不值得为它写 try）。
fn parse_reps(s : String) -> Int32 {
  let mut acc : Int64 = 0L
  let mut i = 0
  while i < s.length() {
    let c = s[i]
    if c < '0' || c > '9' {
      return -1
    }
    acc = acc * 10L + (c.to_int() - 48).to_int64()
    if acc > 1000000L {
      return 1000000
    }
    i = i + 1
  }
  acc.to_int()
}

///|
/// 6 位有效数字足够分辨毫秒级的 before/after，又不让输出抖动成噪声。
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

///|
fn main {
  let rest = argv_tail(@env.args())
  if rest.length() == 0 {
    println("用法: bench <log.jsonl> [reps=3]")
    return
  }
  let path = rest[0]
  let reps : Int32 = if rest.length() > 1 {
    let n = parse_reps(rest[1])
    if n < 1 {
      1
    } else {
      n
    }
  } else {
    3
  }
  let rows : Array[Row] = []
  // ── io：整文件读入 ──────────────────────────────────────────────
  let mut io_first = 0.0
  let mut io_best = 1.0e18
  let mut text = ""
  let mut k = 0
  while k < reps {
    let t = tstart()
    let tx = read_text_or_abort(path)
    let ms = tms(t)
    keep(tx.length().to_double())
    text = tx
    if k == 0 {
      io_first = ms
    }
    if ms < io_best {
      io_best = ms
    }
    k = k + 1
  }
  // ── parse：JSONL → ReviewLog ─────────────────────────────────────
  let mut parse_first = 0.0
  let mut parse_best = 1.0e18
  let mut log : @lib.ReviewLog = @lib.ReviewLog::new()
  let mut i = 0
  while i < reps {
    let t = tstart()
    let l = parse_or_abort(text)
    let ms = tms(t)
    keep(l.length().to_double())
    log = l
    if i == 0 {
      parse_first = ms
    }
    if ms < parse_best {
      parse_best = ms
    }
    i = i + 1
  }
  rows.push({ name: "io", first_ms: io_first, best_ms: io_best, })
  rows.push({ name: "parse", first_ms: parse_first, best_ms: parse_best, })
  let events = log.length()
  // ── group：ReviewLog::by_card（replay/stats/curve 的共同前置） ───
  let mut group_first = 0.0
  let mut group_best = 1.0e18
  i = 0
  while i < reps {
    let t = tstart()
    let g = log.by_card()
    let ms = tms(t)
    keep(g.length().to_double())
    if i == 0 {
      group_first = ms
    }
    if ms < group_best {
      group_best = ms
    }
    i = i + 1
  }
  rows.push({ name: "group", first_ms: group_first, best_ms: group_best, })
  // ── replay × 3 调度器 ────────────────────────────────────────────
  for sched in ["fsrs", "sm2", "leitner"] {
    let s = @lib.AnyScheduler::by_name(sched)
    let mut first = 0.0
    let mut best = 1.0e18
    i = 0
    while i < reps {
      let t = tstart()
      let res = @lib.replay(log, s)
      let ms = tms(t)
      keep(res.snapshots.length().to_double() + res.interval_error_days)
      if i == 0 {
        first = ms
      }
      if ms < best {
        best = ms
      }
      i = i + 1
    }
    rows.push({ name: "replay:" + sched, first_ms: first, best_ms: best, })
  }
  // ── stats / curve ────────────────────────────────────────────────
  {
    let mut first = 0.0
    let mut best = 1.0e18
    i = 0
    while i < reps {
      let t = tstart()
      let s = @lib.overall_stats(@lib.compute_stats(log))
      let ms = tms(t)
      keep(s.mean_interval)
      if i == 0 {
        first = ms
      }
      if ms < best {
        best = ms
      }
      i = i + 1
    }
    rows.push({ name: "stats", first_ms: first, best_ms: best, })
  }
  for buckets in [10, 1000, 10000] {
    let mut first = 0.0
    let mut best = 1.0e18
    i = 0
    while i < reps {
      let t = tstart()
      let c = @lib.retention_curve(log, buckets)
      let ms = tms(t)
      keep(c.length().to_double())
      if i == 0 {
        first = ms
      }
      if ms < best {
        best = ms
      }
      i = i + 1
    }
    rows.push({
      name: "curve:" + buckets.to_string(),
      first_ms: first,
      best_ms: best,
    })
  }
  // ── anki：replay + TSV 导出；再单独测「已有状态 → TSV」 ──────────
  {
    let s = @lib.AnyScheduler::by_name("fsrs")
    let mut first = 0.0
    let mut best = 1.0e18
    i = 0
    while i < reps {
      let t = tstart()
      let out = @lib.export_anki_from_log(log, s)
      let ms = tms(t)
      keep(out.length().to_double())
      if i == 0 {
        first = ms
      }
      if ms < best {
        best = ms
      }
      i = i + 1
    }
    rows.push({ name: "anki:from_log", first_ms: first, best_ms: best, })
  }
  {
    let res = @lib.replay(log, @lib.AnyScheduler::by_name("fsrs"))
    let states : Array[@lib.CardState] = []
    for cid in res.final_states.keys() {
      match res.final_states.get(cid) {
        Some(st) => states.push(st)
        None => ()
      }
    }
    let mut first = 0.0
    let mut best = 1.0e18
    i = 0
    while i < reps {
      let t = tstart()
      let out = @lib.export_anki_tsv(states, "fsrs")
      let ms = tms(t)
      keep(out.length().to_double())
      if i == 0 {
        first = ms
      }
      if ms < best {
        best = ms
      }
      i = i + 1
    }
    rows.push({ name: "anki:tsv_only", first_ms: first, best_ms: best, })
    keep(states.length().to_double())
  }
  // ── compare：两次 replay + 逐卡对照 ──────────────────────────────
  {
    let a = @lib.AnyScheduler::by_name("sm2")
    let b = @lib.AnyScheduler::by_name("fsrs")
    let mut first = 0.0
    let mut best = 1.0e18
    i = 0
    while i < reps {
      let t = tstart()
      let c = @lib.compare(log, a, b)
      let ms = tms(t)
      keep(c.per_card.length().to_double() + c.a_total_interval)
      if i == 0 {
        first = ms
      }
      if ms < best {
        best = ms
      }
      i = i + 1
    }
    rows.push({ name: "compare", first_ms: first, best_ms: best, })
  }
  // ── to_jsonl：日志回写（无损序列化出口） ─────────────────────────
  {
    let mut first = 0.0
    let mut best = 1.0e18
    i = 0
    while i < reps {
      let t = tstart()
      let out = log.to_jsonl()
      let ms = tms(t)
      keep(out.length().to_double())
      if i == 0 {
        first = ms
      }
      if ms < best {
        best = ms
      }
      i = i + 1
    }
    rows.push({ name: "to_jsonl", first_ms: first, best_ms: best, })
  }
  // ── simulate：与日志无关（按参数跑），单列一条 ───────────────────
  {
    let cfg : @lib.SimConfig = {
      days: 90,
      new_per_day: 20,
      review_limit: 200,
      desired_retention: 0.9,
      grade_fn: @lib.grade_policy_with_seed("realistic", 20240101L),
      seed: 20240101L,
    }
    let s = @lib.AnyScheduler::by_name("fsrs")
    let mut first = 0.0
    let mut best = 1.0e18
    i = 0
    while i < reps {
      let t = tstart()
      let r = @lib.simulate(s, cfg)
      let ms = tms(t)
      keep(r.total_reviews.to_double())
      if i == 0 {
        first = ms
      }
      if ms < best {
        best = ms
      }
      i = i + 1
    }
    rows.push({ name: "simulate", first_ms: first, best_ms: best, })
  }
  report(rows, events, reps)
}
