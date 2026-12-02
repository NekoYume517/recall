// README 里硬编码的用例总数（RC-README-COUNT，2026-12-03 审计）
//
// ## 现象
//
// 仓库首页 `README.md` 第 93 行写着
//
//     本仓在 `moonc v1.0.0-rc1` 上 738 个用例在 wasm、wasm-gc、js 三个后端全过，
//
// 而权威声明 `docs_test_count()` 是 **782**，`moon test` 实际也报 782。
//
// ## 为什么它能一直错
//
// 项目已经为这个数字建了三把锁：`docs_test_count_wbtest`（DEMO.md 的两处）、
// `plan_status_count_wbtest`（PLAN.md 的状态行）与 RC-22-5c（常量 == 源码树
// `test "…"` 条数）。**README 不在任何一把锁里**——`doc_section_refs_wbtest`
// 只把 README 当「没有编号章节、无引用可判」而跳过。
//
// 于是同一个数字在三处被锁、在第四处漂：2026-11-29 那次把 PLAN 的「738」改成
// 775（提交 5964564）时，README 的 738 原样留着；之后 775 → 782 又走了两轮，
// README 一次都没跟上。读者打开仓库首页看到的首个数字就是错的。
//
// ## 判据
//
// 与 `docs_test_count_wbtest` 同形：README.md 里**每一处**「N 个用例 / N 个测试 /
// Total tests: N」都必须等于 `docs_test_count()`。第二条用例是抽取器的自证——
// 否则「一个都没抽到」也会「全部相等」地通过（德摩根陷阱）。

///|
/// 从一段文本里抽出所有「N 个用例」「N 个测试」「…, passed: N」形态的计数。
///
/// 与 `rc22_doc_counts`（`docs_test_count_wbtest.mbt`）同一形态，额外认
/// 「个用例」——README 用的正是这个措辞。
fn rc_readme_counts(text : String) -> Array[Int32] {
  let out : Array[Int32] = []
  let mut i = 0
  let n = text.length()
  while i < n {
    let ch = text[i]
    if ch >= '0' && ch <= '9' {
      let sb = StringBuilder()
      let mut j = i
      while j < n && text[j] >= '0' && text[j] <= '9' {
        if text.get_char(j) is Some(c2) {
          sb.write_char(c2)
        }
        j = j + 1
      }
      let tail = text[j:].to_owned()
      let is_test_count = tail.has_prefix(" 个用例") ||
        tail.has_prefix(" 个测试") ||
        tail.has_prefix(", passed: ")
      if is_test_count {
        match parse_int_loose(sb.to_string()) {
          Some(v) => out.push(v)
          None => ()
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
test "RC-README-COUNT: README.md 里每一处用例总数都等于权威声明" {
  let text = @fs.read_file_to_string("README.md") catch { _ => "" }
  assert_true(text.length() > 0)
  let counts = rc_readme_counts(text)
  // 抽取器抽不到东西时，下面那个循环会「全部相等」地通过——先在自证用例里
  // 钉住抽取器，再在这里要求非空（README 至少有一处该数字）。
  assert_true(counts.length() > 0)
  let wrong : Array[String] = []
  for c in counts {
    if c != docs_test_count() {
      wrong.push(c.to_string())
    }
  }
  if wrong.length() > 0 {
    fail(
      "README.md 里的用例总数 \{wrong.join(", ")} 与 docs_test_count() = \{docs_test_count()} 不一致（加/删测试时三处必须同改：常量、DEMO.md、README.md）",
    )
  }
}

///|
test "RC-README-COUNT-b: 抽取器自证（三种形态都要认得）" {
  let probe = "上 123 个用例在 wasm；共 456 个测试；Total tests: 789, passed: 789"
  let got = rc_readme_counts(probe)
  assert_eq(got.length(), 3)
  assert_eq(got[0], 123)
  assert_eq(got[1], 456)
  assert_eq(got[2], 789)
}
