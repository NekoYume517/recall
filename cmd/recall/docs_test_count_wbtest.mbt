// 文档里硬编码的用例总数必须与一个**仓库内可读**的声明同源
// （第二十二轮 RC-22-5，2026-11-30）
//
// 现象：docs/DEMO.md 第 25 行与第 29 行各写了一个硬编码用例数：
//
//   moon test      # 738 个测试
//   预期：`Total tests: 738, passed: 738, failed: 0.`
//
// 而实际 `moon test --release` 报 `Total tests: 749`。DEMO.md 自己在那两行下面
// 就写着「这一行是**硬编码的期望值**：每加一条测试都要跟着改」——这句自述正是
// 缺陷：一个只能靠人记住的数字，必然漂移。历史记录里它至少错过一次（482 vs 510）。
//
// 「凡写进文档的数字必须能从实现常量算出来」（纪律 9）。用例总数不能由本仓库
// 在运行时数出来（测试数量是 `moon test` 的运行时事实，库代码看不见），所以
// 只能退一步：把那个数变成一个**单一事实源**（常量），并让测试断言两边一致。
// 两边再一起漂，就没人拦得住。
//
// 做法：
//   1. 新增 `docs_test_count()` 作为唯一权威声明（cmd/recall/main.mbt 旁边，
//      与其它 `cli_*` 常量同族）；
//   2. 本测试断言 DEMO.md 里出现的**每一处**用例总数都等于它——不是「至少
//      有一处」，是**全部**（漏改一处的老毛病就是这么长出来的）；
//   3. 反向：DEMO.md 里不得再出现除该值之外的「N 个测试 / Total tests: N」
//      形态的数字，否则下一轮加测试时又只改常量、文档留旧值。
//
// 判据是双向的：常量改了文档没改 ⇒ 红；文档多写一个旧数字 ⇒ 也红。
//
// **2026-11-29 补（RC-22-5c）**：上面两条把「文档」与「常量」拧在一起，却没有
// 任何东西把「常量」与**现实**拧在一起。实测它俩一起漂过：常量 749 / DEMO 749，
// 而 `moon test` 报 751。现在由 `RC-22-5c` 数源码树里的 `test "…"` 块来闭这条
// ——加测试不改常量，套件直接红，不再需要谁记得。

///|
/// 从一段文本里抽出所有「N 个测试」与「Total tests: N」形态的计数。
fn rc22_doc_counts(text : String) -> Array[Int32] {
  let out : Array[Int32] = []
  // 逐字符扫描：遇到数字就收集整段，再看后面跟着的是不是那两个标记之一。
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
      let is_test_count = tail.has_prefix(" 个测试") ||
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
test "RC-22-5: docs/DEMO.md 里每一处用例总数都等于权威声明" {
  let text = @fs.read_file_to_string("docs/DEMO.md")
  let counts = rc22_doc_counts(text)
  println("counts=" + counts.to_string())
  assert_true(counts.length() > 0)
  for c in counts {
    assert_eq(c, docs_test_count())
  }
}

///|
test "RC-22-5b: 权威声明本身不是 0（反向判据：不许用 0 蒙过上面那条）" {
  assert_true(docs_test_count() > 700)
  // 抽取器必须真的能认出那两种形态——用构造文本自证，否则上面那条可能因为
  // 「一个都没抽到」而「全部相等」地通过（德摩根陷阱）。
  let probe = "moon test      # 123 个测试\n预期：`Total tests: 456, passed: 456"
  let got = rc22_doc_counts(probe)
  println("probe=" + got.to_string())
  assert_eq(got.length(), 2)
  assert_eq(got[0], 123)
  assert_eq(got[1], 456)
}

///|
/// 源码树里的 `test "…"` 块数。两个能放测试的目录，与 bitnum / ltcode 同形。
///
/// **基准块是 `test` 块，但不是测试。** `moon bench` 跑的是
/// `test "…" (it : @bench.T) {`，`moon test` 不跑它们，所以它们不出现在
/// `Total tests:` 里。判据「一个 `test "` 块 == 一条测试」因此必须点名这个
/// 例外，否则加一个基准就会让文档里那个数字对不上 —— 实测：`src/` 里放三个
/// 基准块后，`moon test` 报 820，而这个计数器答 827。
///
/// 判据是**参数表**不是名字：`(it : @bench.T)` 才是让它成为基准的东西，
/// 把它命名成含 "bench" 的字样改变不了任何行为。
fn rc22_tree_test_count() -> Int32 raise {
  let mut total = 0
  for dir in ["src", "cmd/recall"] {
    for name in @fs.read_dir(dir) {
      if name.has_suffix(".mbt") {
        let text = @fs.read_file_to_string("\{dir}/\{name}")
        for line in text.split("\n") {
          // `test "…" {` 在第 0 列；注释里的 `test` 前面有 `//`，不会误计。
          if line.has_prefix("test \"") {
            if line.contains("@bench.T") {
              // 基准：`moon bench` 跑，`moon test` 看不见。
              continue
            }
            total = total + 1
          }
        }
      }
    }
  }
  total
}

///|
/// **RC-22-5c（2026-11-29 补）**：权威声明必须等于**源码树真实条数**。
///
/// 5/5b 两条只把 `DEMO.md` 与常量拧在一起，却没有任何东西把常量与**现实**
/// 拧在一起 —— 于是它俩可以一起漂。实测就漂了：写这条时常量是 749、DEMO 也是
/// 749，而 `moon test` 报的是 **751**（两轮共加了 2 条测试，两边都没人改）。
/// 判据「文档 == 常量」全绿，用户照着 DEMO 对数会以为少了 2 条。
///
/// 修法与 bitnum（第 19 轮）、ltcode（LT39）、copybook（2026-11-29）一致：
/// 数源码树里的 `test "…"` 块。它是**仓库内可读**的事实，`moon test` 的
/// `Total tests:` 就是它——不需要起进程。
test "RC-22-5c: 权威声明 == 源码树真实 `test \"` 条数" {
  let actual = rc22_tree_test_count() catch { _ => -1 }
  // 哨兵：树里确实有几百条，读目录失败（-1）或数空（0）不能蒙过相等。
  assert_true(actual > 700)
  if actual != docs_test_count() {
    fail(
      "docs_test_count() 是 \{docs_test_count()}，源码树有 \{actual} 条测试",
    )
  }
}
