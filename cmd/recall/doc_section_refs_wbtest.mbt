// RC-29：文档里的 `§` 引用必须指到**真的存在**的章节
// （2026-11-29 第二十三轮审计）
//
// 现象（修复前，逐字；本节里的悬空 §号故意写成**全角数字**，否则这把锁会锁到
// 自己的探针上——判据只认半角数字，读者看到的仍是同一个号）：
//
//   API.md:492   /// 为 0 时不写该键）。见 §１７「重放确定性的边界」。
//   src/replay.mbt:14  // （src/replay_tie_order_boundary_test.mbt）并记进 API.md §１７ 的确定性条款。
//
// `API.md` 只有 8 节（§1 基础类型 … §8 测试要求），根本没有那一节——这条引用是
// 从一份更早、节数更多的草稿里带过来的。读者照它翻，翻到文末也找不到。
// 第二十轮 RC-26 修的是同族的「§2 第 N 条」，那一次也是**引用指错章节**，所以
// 这一轮不再逐条改，而是把「引用必须落地」写成机检。
//
// 另一处同族（本轮顺手抓到）：`advice_cost_ceiling_wbtest.mbt` 与 `main.mbt`
// 把 `advice` 的实测表记成 `docs/implementation.md` §13，而那张表在 §14
// （§13 是「迁移提示：interval_error_days 的口径」）。指错一节，读者会读到
// 完全无关的内容。
//
// 判据（不猜语义，只查存在性）：
//   1. 带文档名的引用（`API.md` §N、`implementation.md` §N、`DEMO` §N）必须落在
//      那份文档真实的章节集合里；
//   2. 无文档名的 `§N` 只在**自身有编号章节**的文档里校验（`API.md` /
//      `implementation.md` / `DEMO.md`）——`src` / `cmd` 里裸写的 `§33.5`、
//      `§5.4` 指的是本仓库之外的 HANDOVER / DISCIPLINE，不在此列；
//   3. 引用 HANDOVER / DISCIPLINE 的一律跳过（它们不在本仓库里，本仓无法判定）。
//
// 证伪（改前跑）：API.md 的 §１７ 与 `implementation.md` §13 两处各红一次。

///|
/// 逐字符读 `text[i:]` 开头的十进制数字串。
fn rc29_read_int(text : String, i : Int32) -> (Int32, Int32) {
  let sb = StringBuilder()
  let mut j = i
  for ch in text[i:] {
    if ch >= '0' && ch <= '9' {
      sb.write_char(ch)
      j = j + 1
    } else {
      break
    }
  }
  let v = match parse_int_loose(sb.to_string()) {
    Some(n) => n
    None => -1
  }
  (v, j)
}

///|
/// 抽一份文档里所有编号章节（`## 1.` / `### 3.1` / `## 14.` 这类）的 id。
fn rc29_doc_ids(path : String) -> Array[String] {
  let out : Array[String] = []
  let text = @fs.read_file_to_string(path) catch { _ => "" }
  for raw in text.split("\n") {
    let line = raw.to_owned()
    if line.has_prefix("## ") || line.has_prefix("### ") {
      let body = line[line.find(" ").unwrap() + 1:].to_owned()
      let (major, after) = rc29_read_int(body, 0)
      if major >= 0 {
        let mut id = major.to_string()
        // 小数节：紧跟 `.` 再读一段数字（`3.1`）。
        if body[after:].has_prefix(".") {
          let (minor, _) = rc29_read_int(body, after + 1)
          if minor >= 0 {
            id = id + "." + minor.to_string()
          }
        }
        out.push(id)
      }
    }
  }
  out
}

///|
/// `docs/DEMO.md` 的章节号是中文数字，抽出每个 `##` 标题的前缀数字。
fn rc29_demo_sections() -> Array[Int32] {
  let numerals = [
    ("十一", 11),
    ("十", 10),
    ("一", 1),
    ("二", 2),
    ("三", 3),
    ("四", 4),
    ("五", 5),
    ("六", 6),
    ("七", 7),
    ("八", 8),
    ("九", 9),
  ]
  let out : Array[Int32] = []
  let text = @fs.read_file_to_string("docs/DEMO.md") catch { _ => "" }
  for raw in text.split("\n") {
    let line = raw.to_owned()
    if line.has_prefix("## ") {
      let body = line[3:].to_owned()
      for pair in numerals {
        if body.has_prefix(pair.0) {
          if !out.contains(pair.1) {
            out.push(pair.1)
          }
          break
        }
      }
    }
  }
  out
}

///|
/// 判断一处引用的文档归属：返回 "api" / "impl" / "demo" / "readme" / ""（无归属）。
fn rc29_ref_target(prefix : String) -> String {
  if prefix.contains("implementation.md") {
    "impl"
  } else if prefix.contains("API.md") {
    "api"
  } else if prefix.contains("DEMO") {
    "demo"
  } else if prefix.contains("README") {
    "readme"
  } else {
    ""
  }
}

///|
/// 扫一个文件里的所有 `§N[.M]` 引用，逐个判它是否落地。
fn rc29_check_file(
  path : String,
  api_ids : Array[String],
  impl_ids : Array[String],
  demo : Array[Int32],
) -> Array[String] {
  let bad : Array[String] = []
  let text = @fs.read_file_to_string(path) catch { _ => "" }
  // 无文档名的 `§N` 只在自身有编号章节的文档里校验。
  let self_doc = if path.has_suffix("API.md") {
    "api"
  } else if path.has_suffix("implementation.md") {
    "impl"
  } else if path.has_suffix("DEMO.md") {
    "demo"
  } else {
    ""
  }
  let mut line_no = 0
  for raw in text.split("\n") {
    line_no = line_no + 1
    let line = raw.to_owned()
    let mut from = 0
    while true {
      let rest = line[from:].to_owned()
      let at = match rest.find("§") {
        Some(k) => k
        None => break
      }
      let pos = from + at
      let (major, after) = rc29_read_int(line, pos + 1)
      if major < 0 {
        from = pos + 1
        continue
      }
      let mut id = major.to_string()
      let mut next = after
      if line[next:].has_prefix(".") {
        let (minor, after2) = rc29_read_int(line, next + 1)
        if minor >= 0 {
          id = id + "." + minor.to_string()
          next = after2
        }
      }
      // 往前 30 字符找文档名（同一行内）。
      let ctx_start = if pos > 30 { pos - 30 } else { 0 }
      let target = rc29_ref_target(line[ctx_start:pos].to_owned())
      let effective = if target == "" { self_doc } else { target }
      let ok = match effective {
        "api" => api_ids.contains(id)
        "impl" => impl_ids.contains(id)
        "readme" => true // README 没有编号章节，无引用可判
        "demo" =>
          // `§N` 对到中文数字；不存在的那一节自然会落空。
          if major >= 1 {
            let numerals = [
              "一", "二", "三", "四", "五", "六", "七", "八", "九", "十",
              "十一",
            ]
            major <= numerals.length() && demo.contains(major)
          } else {
            false
          }
        _ => true // 指向 HANDOVER / DISCIPLINE 等仓外文档
      }
      if !ok {
        bad.push(
          "\{path}:\{line_no} 引用了不存在的 §\{major}：\{line.trim()}",
        )
      }
      from = next
    }
  }
  bad
}

///|
test "RC-29: 文档里的 §引用必须指到真实存在的章节" {
  let api_ids = rc29_doc_ids("API.md")
  let impl_ids = rc29_doc_ids("docs/implementation.md")
  let demo = rc29_demo_sections()
  // 哨兵：三份文档都要真的读出章节，否则「全部落地」是空真的。
  assert_true(api_ids.length() >= 8)
  assert_true(impl_ids.length() >= 10)
  assert_true(demo.length() >= 10)
  let bad : Array[String] = []
  let sources = [".", "src", "cmd/recall", "docs"]
  for dir in sources {
    for name in @fs.read_dir(dir) {
      if name.has_suffix(".md") || name.has_suffix(".mbt") {
        let path = if dir == "." { name } else { "\{dir}/\{name}" }
        for msg in rc29_check_file(path, api_ids, impl_ids, demo) {
          bad.push(msg)
        }
      }
    }
  }
  if bad.length() > 0 {
    let head : Array[String] = []
    let n = if bad.length() > 5 { 5 } else { bad.length() }
    for i in 0..<n {
      head.push(bad[i])
    }
    fail("有 \{bad.length()} 处悬空 §引用：\{head.join(" ／ ")}")
  }
}
