// DEMO 输出回放锁（DEMO-REPLAY，2026-12-03 审计）
//
// ## 为什么需要它
//
// `docs/DEMO.md` 贴了 7 个 CLI 输出块（`simulate` ×2、`replay`、`compare`、
// `curve`，以及两条 `# → … exit N`），本仓此前**没有任何东西回放过它们**：
// 计数锁只管「文档里的用例总数」，`doc_section_refs_wbtest` 只管「引用的节号
// 存不存在」。于是 DEMO 的每一个字节都可以悄悄变成虚构——改一个间隔总和、
// 把 `1294` 写成 `1293`、把 exit 1 写成 0，782 条测试一条都不会红。
//
// 这是 §35.0-1 点名的失败形态（「文档引用了工具打不出来的输出」），copybook
// 在第三十七轮补上了同形的锁，recall / lincheck / ltcode 一直缺着。
//
// ## 是怎么做到「真的跑」的
//
// 没有起子进程（依赖只有 `moonbitlang/x`，无 `process`）。走的是同一条真的
// 代码路径：`main.mbt` 把 CLI 主体抽成 `run_cli(rest) -> Int32`，`main` 只负责
// 取 argv 与 `@sys.exit`。本判据直接调 `run_cli`，拿到它在**同一个进程里**写出
// 的 stdout 行、诊断行与退出码。凡是 `emit` 出来的（表格/摘要/JSON/TSV）都一模
// 一样，凡是 `diag` 出来的也一样（`diag` 的接收端本来就是可替换的 `Ref`）。
// 与本判据唯一不同的地方是**没有真的退出进程**——而这正是它要的：`@sys.exit`
// 之后没法继续比下一块。
//
// ## 判什么
//
// 1. 每个块**真的跑一遍**，逐行比对 DEMO 声明的那段 stdout（见下面的匹配规则），
//    诊断行按「包含」比对，退出码按相等比对；
// 2. **回放的块数 == `demo_block_count()`**。删块、或把解析器改坏让它一个块都
//    收不到，判据都会以「比对了 0 块」的形式全绿——这是本类判据最容易来的假绿；
// 3. **字节级哨兵**：DEMO 的命令唯一碰到的用户文件是 `examples/reviews.jsonl`。
//    回放前后各读一次全文（不是 stat、不是长度），必须逐字节相同；另在
//    `_build/recall_demo_sandbox/` 放一份副本，喂给 CLI 跑一次，同样要求逐字节
//    不变——证明 CLI 不会改写它的输入；
// 4. `_build/recall_demo_replay/` 回放前后都是空的：本 CLI 没有写文件的选项，
//    这条断言把「哪天加了写选项却没人回头看回放锁」变成红灯。
//
// ## 匹配规则（为什么不是整段字节相等）
//
// DEMO 贴的是**摘录**而不是全量输出（`simulate` 90 天有 90 行），所以规则是：
//
//   - 块内每一行必须与 stdout 的某一行**逐字节相等**；
//   - 块内相邻的行必须在 stdout 里**相邻**；
//   - 块内单独一行 `...` 表示「此处允许跳过任意多行」；
//   - 首行允许出现在 stdout 的任意位置（`compare` 的块从表格头开始，
//     前面还有两行头部）。
//
// 这条规则不给任何一行留自由度：只要 DEMO 里的某个数字/空格变了，那一行就
// 找不到。`...` 只在 `curve` 块里出现一次。

///|
/// 从 `docs/DEMO.md` 里取出的一份回放任务。
struct DemoBlock {
  /// 报错定位用
  label : String
  /// `run_cli` 的实参表（`moon run cmd/recall -- ` 之后那段，已切好词）
  args : Array[String]
  /// 期望的 stdout 行（空数组 = 这一块不声明 stdout）
  out_expect : Array[String]
  /// 期望的诊断**子串**（空串 = 这一块不声明诊断）
  diag_expect : String
  /// 期望的退出码；`None` = 这一块不声明
  exit_expect : Int32?
}

///|
/// 回放期望的块数。
///
/// 与 `docs_test_count()` 同一思路：**单一事实源 + 机检**。把 DEMO 里的输出块
/// 删掉、或解析器静默失效，块数立刻掉，判据红。改 DEMO 的块结构时同步这里。
fn demo_block_count() -> Int32 {
  7
}

///|
/// 回放用的私有目录（`_build/` 已被 `.gitignore` 忽略）。
fn demo_replay_dir() -> String {
  "_build/recall_demo_replay"
}

///|
/// 哨兵用的沙盒目录。
fn demo_sandbox_dir() -> String {
  "_build/recall_demo_sandbox"
}

///|
fn demo_mkdir(dir : String) -> Unit {
  if !@fs.path_exists(dir) {
    let _ = @fs.create_dir(dir) catch { _ => () }
  }
}

///|
/// 一次 `run_cli` 的产出：退出码 + stdout 行 + 诊断行。
struct DemoRun {
  code : Int32
  out : Array[String]
  err : Array[String]
}

///|
/// 换掉两个输出接收端跑一次 `run_cli`。
///
/// 诊断闸（`diag_enabled`）由 `run_cli` 自己按「后端有没有独立 stderr + 是不是
/// 机读正文」重设；本判据的块都不写机读正文，所以三个后端口径一致。
/// 跑完把三个全局都复原——别的用例还依赖它们。
fn demo_run(args : Array[String]) -> DemoRun {
  let saved_out = stdout_sink.val
  let saved_err = stderr_sink.val
  let saved_gate = diag_enabled.val
  let out : Array[String] = []
  let err : Array[String] = []
  stdout_sink.val = fn(msg) { out.push(msg) }
  stderr_sink.val = fn(msg) { err.push(msg) }
  let code = run_cli(args)
  stdout_sink.val = saved_out
  stderr_sink.val = saved_err
  diag_enabled.val = saved_gate
  { code, out, err, }
}

///|
/// 按行切分（**吃掉行尾 `\r`**）。
///
/// 本仓历史上混进过 CRLF（HANDOVER §16.9），而 `run_cli` 的 stdout 行里不可能
/// 有 `\r`（`println` 只加 `\n`）。不归一化的话，一张 CRLF 的 DEMO.md 会让每一
/// 行都「差一个看不见的字符」，而人眼完全看不出来——那是最难查的红。
fn demo_lines(text : String) -> Array[String] {
  let out : Array[String] = []
  for part in text.split("\n") {
    let mut s = part.to_owned()
    if s.has_suffix("\r") {
      s = s[:s.length() - 1].to_owned()
    }
    out.push(s)
  }
  out
}

///|
/// 把一行 `moon run cmd/recall -- a b c` 切成 `run_cli` 的实参表。
///
/// 只认这一种前缀：DEMO 里其余命令（`moon check` / `moon test` /
/// `python3 …`）不是本 CLI 的输出，由计数锁与文档本身负责，这里**不假装回放**。
fn demo_cli_args(line : String) -> Array[String]? {
  let prefix = "moon run cmd/recall --"
  let t = line.trim()
  if !t.has_prefix(prefix) {
    return None
  }
  let rest = t[prefix.length():].trim()
  let args : Array[String] = []
  for tok in rest.split(" ") {
    let w = tok.trim().to_owned()
    if w.length() > 0 {
      // 输出重定向（`> out.json`）是 **shell 的**语法，不是 CLI 的实参。
      args.push(w)
    }
  }
  if args.length() == 0 {
    None
  } else {
    Some(args)
  }
}

///|
/// `# → <文本>   exit N` 拆成 (文本, 退出码)。
fn demo_split_arrow(line : String) -> (String, Int32?) {
  let t = line.trim().to_owned()
  let payload = if t.has_prefix("# →") { t[3:].trim().to_owned() } else { t }
  let n = payload.length()
  // 尾部连续数字
  let mut e = n
  while e > 0 && payload[e - 1] >= '0' && payload[e - 1] <= '9' {
    e = e - 1
  }
  if e == n || e == 0 {
    return (payload, None)
  }
  let digits = payload[e:n].to_owned()
  // 数字前是空白，再前面正好是 `exit`
  let mut k = e
  while k > 0 && (payload[k - 1] == ' ' || payload[k - 1] == '\t') {
    k = k - 1
  }
  if k < 5 || payload[k - 4:k].to_owned() != "exit" {
    return (payload, None)
  }
  if payload[k - 5] != ' ' && payload[k - 5] != '\t' {
    return (payload, None)
  }
  let mut h = k - 5
  while h > 0 && (payload[h - 1] == ' ' || payload[h - 1] == '\t') {
    h = h - 1
  }
  match parse_int_loose(digits) {
    Some(v) => (payload[:h].to_owned(), Some(v))
    None => (payload, None)
  }
}

///|
/// 剥掉期望块**尾部**的空行。
///
/// Markdown 的代码块在 `\n```\n` 结束解析，块尾那个换行是围栏的语法、不是输出
/// 的一部分；而 `emit` 每条恒带一个换行。剥尾部空行是唯一不依赖文件末尾换行数
/// 的比较口径。**中间的行（含中间空行）一个字节都不动**。
fn demo_anchor(lines : Array[String]) -> Array[String] {
  let mut end = lines.length()
  while end > 0 && lines[end - 1].trim().length() == 0 {
    end = end - 1
  }
  let out : Array[String] = []
  for i = 0; i < end; i = i + 1 {
    out.push(lines[i])
  }
  out
}

///|
/// 解析 `docs/DEMO.md`，产出要回放的块。只认 DEMO 里实际出现的两种形态：
///
/// A. **bash 块 → 「预期…」→ 代码块**（期望是 stdout 的摘录）；
/// B. **bash 块里命令后跟 `# → <文本>   exit N`**（期望是诊断子串 + 退出码）。
///
/// 两者不混通道——混在一起会把「写错的通道」也算通过。
fn demo_parse_blocks(text : String) -> Array[DemoBlock] {
  let lines = demo_lines(text)
  let n = lines.length()
  let blocks : Array[DemoBlock] = []
  let mut i = 0
  let mut seq = 0
  while i < n {
    if lines[i].trim() != "```bash" {
      i = i + 1
      continue
    }
    let body : Array[String] = []
    let mut j = i + 1
    while j < n && lines[j].trim() != "```" {
      body.push(lines[j])
      j = j + 1
    }
    let after_fence = j + 1
    // 本 fence 里**最后一条** CLI 命令才配得上块后的「预期…」。
    // DEMO 一段 bash 里可能有多条命令、却只有一份预期输出；若对每条都去找，
    // 前一条会把后一条的输出块认成自己的（copybook 第一版就是这么错的）。
    let mut last_cmd = -1
    for k = 0; k < body.length(); k = k + 1 {
      if demo_cli_args(body[k]) is Some(_) {
        last_cmd = k
      }
    }
    for k = 0; k < body.length(); k = k + 1 {
      match demo_cli_args(body[k]) {
        None => ()
        Some(args) => {
          // --- B 形态：紧随其后的 `# →` 行 ---
          let mut m = k + 1
          while m < body.length() && body[m].trim().length() == 0 {
            m = m + 1
          }
          if m < body.length() && body[m].trim().has_prefix("# →") {
            seq = seq + 1
            let (txt, code) = demo_split_arrow(body[m])
            blocks.push({
              label: "block #\{seq}（# →）" + args.join(" "),
              args,
              out_expect: [],
              diag_expect: txt,
              exit_expect: code,
            })
            continue
          }
          if k != last_cmd {
            continue
          }
          // --- A 形态：fence 之后的「预期…」+ 代码块 ---
          let mut p = after_fence
          while p < n && lines[p].trim().length() == 0 {
            p = p + 1
          }
          if p >= n || !lines[p].trim().has_prefix("预期") {
            continue
          }
          p = p + 1
          while p < n && lines[p].trim().length() == 0 {
            p = p + 1
          }
          if p >= n || lines[p].trim() != "```" {
            continue
          }
          p = p + 1
          let out_lines : Array[String] = []
          while p < n && lines[p].trim() != "```" {
            out_lines.push(lines[p])
            p = p + 1
          }
          seq = seq + 1
          blocks.push({
            label: "block #\{seq} " + args.join(" "),
            args,
            out_expect: demo_anchor(out_lines),
            diag_expect: "",
            exit_expect: Some(0),
          })
        }
      }
    }
    i = after_fence
  }
  blocks
}

///|
/// 把期望块与 stdout 逐行比对。通过返回空串，否则返回一句可定位的说明。
fn demo_match_out(actual : Array[String], expect : Array[String]) -> String {
  let mut pos = 0
  let mut search = true
  let mut i = 0
  while i < expect.length() {
    let want = expect[i]
    if want.trim() == "..." {
      search = true
      i = i + 1
      continue
    }
    if search {
      let mut found = -1
      let mut q = pos
      while q < actual.length() {
        if actual[q] == want {
          found = q
          break
        }
        q = q + 1
      }
      if found < 0 {
        return "第 \{i + 1} 行在 stdout 里找不到：|\{want}|"
      }
      pos = found + 1
      search = false
    } else {
      if pos >= actual.length() {
        return "第 \{i + 1} 行超出 stdout 末尾：|\{want}|"
      }
      if actual[pos] != want {
        return "第 \{i + 1} 行不匹配：期望 |\{want}|，实际 |\{actual[pos]}|"
      }
      pos = pos + 1
    }
    i = i + 1
  }
  ""
}

///|
/// 读一段文本（读失败返回空串，由调用方断言非空）。
fn demo_read_text(path : String) -> String {
  @fs.read_file_to_string(path) catch {
    _ => ""
  }
}

///|
test "DEMO-REPLAY: docs/DEMO.md 的每个输出块都能被 run_cli 逐行复现" {
  let text = demo_read_text("docs/DEMO.md")
  assert_true(text.length() > 0)
  let blocks = demo_parse_blocks(text)
  demo_mkdir(demo_replay_dir())
  demo_mkdir(demo_sandbox_dir())
  // ── 字节级哨兵 1：DEMO 命令唯一碰到的用户文件 ──
  let input_path = "examples/reviews.jsonl"
  let before = demo_read_text(input_path)
  assert_true(before.length() > 0)
  let failures : Array[String] = []
  // 块数是判据的一部分（见文件头第 2 条）
  if blocks.length() != demo_block_count() {
    failures.push(
      "回放块数 \{blocks.length()} != demo_block_count() = \{demo_block_count()}（删块或解析器失效都会让「0 块全过」变成假绿）",
    )
  }
  for b in blocks {
    let r = demo_run(b.args)
    match b.exit_expect {
      Some(want) =>
        if r.code != want {
          failures.push(
            b.label +
            ": 退出码 \{r.code} != \{want}（诊断: " +
            r.err.join(" / ") +
            "）",
          )
        }
      None => ()
    }
    if b.diag_expect.length() > 0 {
      let joined = r.err.join("\n")
      if !joined.contains(b.diag_expect) {
        failures.push(
          b.label +
          ": 诊断里没有 |" +
          b.diag_expect +
          "|，实际 |" +
          joined +
          "|",
        )
      }
    }
    if b.out_expect.length() > 0 {
      let why = demo_match_out(r.out, b.out_expect)
      if why.length() > 0 {
        failures.push(b.label + ": " + why)
      }
    }
  }
  // ── 字节级哨兵 1（续）：回放之后必须逐字节相同 ──
  let after = demo_read_text(input_path)
  if before != after {
    failures.push(
      "examples/reviews.jsonl 在回放前后不同（长度 \{before.length()} → \{after.length()}）：CLI 改写了它的输入",
    )
  }
  // ── 字节级哨兵 2：把同一份日志复制进沙盒，喂给 CLI 跑一次 ──
  let sandbox = demo_sandbox_dir() + "/reviews.jsonl"
  let wrote : Unit? = Some(@fs.write_string_to_file(sandbox, before)) catch {
    _ => None
  }
  if wrote is Some(_) {
    let r = demo_run(["replay", "--log", sandbox, "--scheduler", "fsrs"])
    if r.code != 0 {
      failures.push("沙盒回放 exit \{r.code}（应为 0）")
    }
    let sandbox_after = demo_read_text(sandbox)
    if sandbox_after != before {
      failures.push(
        "沙盒副本在回放前后不同：CLI 改写了它读到的日志文件",
      )
    }
  } else {
    failures.push("无法把日志复制进 \{sandbox}")
  }
  // ── 私有目录必须仍然是空的（本 CLI 没有写文件的选项）──
  let left = @fs.read_dir(demo_replay_dir()) catch { _ => [] }
  if left.to_owned().length() > 0 {
    failures.push(
      "回放目录 \{demo_replay_dir()} 里出现了文件：\{left.to_owned().join(", ")}",
    )
  }
  if failures.length() > 0 {
    fail(failures.join("\n"))
  }
}

///|
test "DEMO-REPLAY-b: 解析器与匹配器的自证（不许「0 块全过」）" {
  // 解析器：一段构造的 DEMO 必须同时认出 A / B 两种形态。
  let probe = "```bash\nmoon run cmd/recall -- stats --log x.jsonl\n```\n\n预期：\n\n```\na\t b\n```\n\n```bash\nmoon run cmd/recall -- replay --log y\n# → 数据错误: 无法读取文件 y   exit 1\n```\n"
  let blocks = demo_parse_blocks(probe)
  assert_eq(blocks.length(), 2)
  assert_eq(blocks[0].out_expect.length(), 1)
  assert_eq(blocks[0].out_expect[0], "a\t b")
  assert_eq(blocks[1].diag_expect, "数据错误: 无法读取文件 y")
  assert_eq(blocks[1].exit_expect, Some(1))
  // 匹配器：相邻必须相邻、`...` 允许跳跃、数字变了必须红。
  let actual : Array[String] = ["h", "a", "b", "c", "z"]
  assert_eq(demo_match_out(actual, ["a", "b"]), "")
  assert_eq(demo_match_out(actual, ["a", "...", "z"]), "")
  assert_true(demo_match_out(actual, ["a", "z"]).length() > 0)
  assert_true(demo_match_out(actual, ["a", "b "]).length() > 0)
}
