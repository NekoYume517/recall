// RC-34：`PLAN.md` 顶部状态行写「738 测试全绿」，实际 773 —— 漂了 35 条
// （第三十七轮，2026-11-30 Lead 静态核查）
//
// 现象（修复前，`PLAN.md:5`）：
//
//   > 状态：已交付（`moon check` 0 错误 · **738 测试全绿** · CI 全绿 · wasm 构建通过）
//
// 而同一份文件第 6 行自己写着「这一行与 `docs/DEMO.md` 的硬编码期望值同源，
// 改动要一起改」——它**声明了同源**，但 DEMO.md 从 738 改到 773 的这三十几轮里，
// 这一行没人动。这与 copybook CB-29 是同一个形状：**计数锁只扫了一份文档**。
// （recall 的锁 `docs_test_count_wbtest.mbt` 只读 `docs/DEMO.md` + 常量，
//  copybook / lincheck 已经扩到 `["docs/DEMO.md", "PLAN.md"]`。）
//
// 为什么是真缺陷：`PLAN.md` 是提交给评审的计划书，第 5 行是**交付状态声明**。
// 照它对数会以为少 35 条，或者以为交付快照是旧的。
//
// 判据（**只认「当前状态形态」**，历史叙述不许被误判）：
//   1. `docs/DEMO.md` 与 `PLAN.md` 里，凡出现「N 测试全绿」/「N 个测试全绿」这种
//      形态，N 必须等于 `docs_test_count()`；
//   2. 反向自证：PLAN.md 第 55 行起的演进清单（`**738 个测试**（2026-11-29 …）`、
//      「截至 2026-11-10 是 217 个测试」）**不能**被抽出来——它们是历史，抽出来
//      这条锁就会逼人改历史（比漂移更糟）。
//
// 证伪：把 `PLAN.md:5` 的 773 改回 738，本文件两条红（第 1 条报「PLAN.md 写 738，
// 权威声明 775」）；改回 775 转绿。

///|
/// 抽「当前状态形态」的用例计数：数字后面（可隔空格）跟 `测试全绿` 或 `个测试全绿`。
///
/// 刻意不用 `docs_test_count_wbtest.mbt` 里那个 `rc22_doc_counts`：它认的是
/// 「N 个测试」这种**裸形态**，套到 PLAN.md 上会把第 55 行起那串历史演进
/// （`**738 个测试**（2026-11-29 …）`）全部抓出来，然后逼着人把历史改成现值。
fn rc34_status_counts(text : String) -> Array[Int32] {
  let out : Array[Int32] = []
  let n = text.length()
  let mut i = 0
  while i < n {
    let ch = text[i]
    if ch >= '0' && ch <= '9' {
      let sb = StringBuilder()
      let mut j = i
      while j < n && text[j] >= '0' && text[j] <= '9' {
        // `text[j]` 是 UTF-16 码元，拼字符串要走 `get_char`（与 RC-22-5 同款）。
        if text.get_char(j) is Some(c2) {
          sb.write_char(c2)
        }
        j = j + 1
      }
      // 跳过空格，看后面是不是「测试全绿」或「个测试全绿」。
      let mut k = j
      while k < n && text[k] == ' ' {
        k = k + 1
      }
      let tail = text[k:].to_owned()
      if tail.has_prefix("测试全绿") || tail.has_prefix("个测试全绿") {
        if parse_int_loose(sb.to_string()) is Some(v) {
          out.push(v)
        }
      }
      i = j
    } else {
      i = i + 1
    }
  }
  out
}

///|
test "RC-34: PLAN.md / DEMO.md 的「N 测试全绿」必须等于权威声明" {
  let mut checked = 0
  for path in ["PLAN.md", "docs/DEMO.md"] {
    let text = @fs.read_file_to_string(path) catch { _ => "" }
    assert_true(text.length() > 1000)
    for c in rc34_status_counts(text) {
      checked = checked + 1
      if c != docs_test_count() {
        fail(
          "\{path} 写 \{c} 测试全绿，权威声明是 \{docs_test_count()}",
        )
      }
    }
  }
  // 哨兵：PLAN.md 顶部那行必须真的被抽到，否则「全部相等」是空真的。
  assert_true(checked >= 1)
}

///|
test "RC-34b: 历史叙述不许被当成当前状态（否则这条锁会逼人改历史）" {
  let history = [
    // PLAN.md 第 55 行起的演进清单：名词形态，没有「全绿」。
    "- **738 个测试**（2026-11-29 裁决追加 5 条：JSONL 两条「静默接受」行为",
    "- **733 个测试**（2026-11-29 第二十一轮补 17 条：`--help` 数字全部改为实现",
    // 「截至」句式。
     "（截至 2026-11-10 是 217 个测试）",
    // 箭头链。
     "> 测试数按 2026-11-29 第二十一轮实测（669 → 691 → 708 → 716 → 733 → 738）",
  ]
  for line in history {
    let got = rc34_status_counts(line)
    if got.length() != 0 {
      fail("历史叙述被当成了当前状态：\{line} → \{got}")
    }
  }
  // 反向自证：当前状态形态必须抽得出来（三种写法）。
  let now = [
    ("> 状态：**773 测试全绿** · CI 全绿", 773),
    ("- 773 个测试全绿", 773),
    ("状态：**776 测试全绿**", 776),
  ]
  for pair in now {
    let got = rc34_status_counts(pair.0)
    assert_eq(got.length(), 1)
    assert_eq(got[0], pair.1)
  }
}
