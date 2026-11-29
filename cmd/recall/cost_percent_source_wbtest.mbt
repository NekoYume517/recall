// RC-30：`3e8` 是 advice 成本上限的**回滚值**，不许再在任何 advice 语境里当现行值出现
// （2026-11-29 第二十三轮审计，RC-27 的收口遗漏）
//
// 现象（修复前）`cmd/recall/advice_hint_speed_wbtest.mbt`：
//
//     // 常规值：90/200 = 3.27e8 / 3ｅ8 → 100%（第十九轮 RC-19-4 把上限降到 3ｅ8，
//     // 这一档正好压在上限上，实测 18.7 s）。
//     inspect(advice_cost_percent(90, 200), content="96")
//     // 更轻的一档：60/200 = 1.45e8 / 3ｅ8 = 48%
//     inspect(advice_cost_percent(60, 200), content="42")
//
// 断言是对的（96 = 3.27e8/3.4e8、42 = 1.45e8/3.4e8），注释却是 `3e8` 时代的
// （照注释算，90/200 该是 100%、60/200 该是 48%——两个数都与紧邻的断言矛盾）。
// 这是 §34.0 第 1 条的同一个形状：**断言指向一个数、解释指向另一个数**，而看
// 注释的人不会去跑断言。RC-27 修了 API.md 与两份实测表，漏了这一处注释。
//
// 判据（结构性，锚在「词」而不是「数」）：
//   扫 `cmd/recall` 与 `src` 的全部 `.mbt`，任何一行**同时**出现 `advice` 与
//   回了滚的上限字面量（写成 `"3" + "e8"` 的字面拼接，免得这把锁去锁自己），
//   除非同一行显式标注了「RC-19-4」/「回滚」/「历史」——历史叙述是唯一豁免。
//
// 证伪：修复前跑，本测试报出 `advice_hint_speed_wbtest.mbt:77`；改掉那条注释
// 后转绿。第二次再跑（把注释改回 3e8）仍红，见本轮 audit 目录的探针输出。

///|
/// 回滚掉的那个上限值。用字面拼接，判据自己就不含这个串。
fn rc30_rolled_back_limit_text() -> String {
  "3" + "e8"
}

///|
/// 这一行是不是「显式标注过的历史叙述」。
///
/// 只认「回滚」「历史」两个词：`RC-19-4` **不算**豁免——正是那条注释顶着
/// RC-19-4 的编号、写着回滚前的分母，把它自己洗成了历史。
fn rc30_is_history(line : String) -> Bool {
  line.contains("回滚") || line.contains("历史")
}

///|
/// 这一行是不是在讲 advice 的成本（`--review-limit` / `/200` / 「上限」都是
/// 同一语境的写法——目标注释行只写了 `90/200 = 3.27e8 / 3ｅ8`，并不出现
/// 「advice」这个词，判据必须认这种同义写法，否则漏的正是它）。
fn rc30_is_cost_context(line : String) -> Bool {
  line.contains("advice") ||
  line.contains("Advice") ||
  line.contains("--review-limit") ||
  line.contains("/200") ||
  line.contains("上限")
}

///|
test "RC-30: advice 语境里不许再出现回了滚的 3e8（历史叙述除外）" {
  let rolled = rc30_rolled_back_limit_text()
  // 反向自证：判据真的能找到这种行，否则扫出来的「干净」毫无意义。
  let probe = "// 常规值：90/200 = 3.27e8 / " +
    rolled +
    " → 100%（第十九轮）"
  assert_true(probe.contains(rolled) && probe.contains("3.27e8"))
  assert_true(
    rc30_is_history("// 中间一版曾收到 3e8，经 Lead 裁决回滚"),
  )
  assert_false(
    rc30_is_history(
      "// 常规值：90/200 = 3.27e8 / " +
      rolled +
      " → 100%（第十九轮 RC-19-4）",
    ),
  )
  let bad : Array[String] = []
  let mut scanned = 0
  for dir in ["cmd/recall", "src"] {
    for name in @fs.read_dir(dir) {
      if name.has_suffix(".mbt") {
        scanned = scanned + 1
        let text = @fs.read_file_to_string("\{dir}/\{name}") catch { _ => "" }
        let mut line_no = 0
        for raw in text.split("\n") {
          line_no = line_no + 1
          let line = raw.to_owned()
          if line.contains(rolled) &&
            rc30_is_cost_context(line) &&
            !rc30_is_history(line) {
            bad.push("\{dir}/\{name}:\{line_no}：\{line.trim()}")
          }
        }
      }
    }
  }
  // 哨兵：两个目录里确实有上百个文件，扫空不能蒙过。
  assert_true(scanned > 50)
  if bad.length() > 0 {
    fail(
      "有 \{bad.length()} 处还在把回滚值当现行值：\{bad.join(" ／ ")}",
    )
  }
}

///|
test "RC-30b: advice 成本的百分比与 units/limit 同源（改动上限不会留下另一套分母）" {
  let limit = advice_cost_limit()
  for pair in [(12, 200), (30, 200), (60, 200), (90, 200), (91, 200)] {
    let units = advice_cost_units(pair.0, pair.1)
    // 实现是**截断**（`cost / (limit/100)`），不是四舍五入；越界档按 100 封顶。
    let raw = units / (limit / 100L)
    let want = if raw > 100L { 100L } else { raw }
    if advice_cost_percent(pair.0, pair.1) != want {
      fail(
        "advice_cost_percent(\{pair.0}, \{pair.1}) = \{advice_cost_percent(pair.0, pair.1)}，按 units/limit 应为 \{want}",
      )
    }
  }
  // 两处被注释写错过的档位，钉死当前真值（3.4e8 分母）。
  inspect(advice_cost_percent(90, 200), content="96")
  inspect(advice_cost_percent(60, 200), content="42")
}
