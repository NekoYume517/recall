// RC-28：API.md 的扫描量判据还写着 `days² / 2`，与判据、与它自己印的数都不符
// （2026-11-29 第二十三轮审计）
//
// 现象（修复前的 `API.md` §5.1，逐字）：
//
//   扫描量   = new_per_day × days² / 2               <= 250000000     （时间，启动时）
//   用法错误: simulate 的扫描量（--new-per-day × --days² ÷ 2，模拟器每天两趟全表扫描）必须 <= 250000000，
//   得到 1 × 100000² ÷ 2 = 4999950000（--days 100000，--new-per-day 1）
//
// 判据（`main.mbt` 的 `simulate_scan_units`）是 `n·d·(d−1)/2`：模拟器第 0 天没有
// 到期卡，扫描量是前缀和 `0 + n + 2n + … + (d−1)n`。所以第二十二轮 RC-22-3 把
// **提示语**改成了 `(--days − 1) × --days ÷ 2`（`cmd/recall/simulate_scan_formula_wbtest.mbt`
// 锁住），但 API.md 这一层没收口：
//
//   - 判据式仍是 `days²/2`（把它当定义读，读者算出来的数与守卫判的数不一致）；
//   - 引用的拒绝消息是修复前的旧文案，且**自相矛盾**：`1 × 100000² ÷ 2` 逐字是
//     5000000000，同一行却印着 4999950000（那是 `(d−1)` 那版的结果）。
//
// 为什么是真缺陷：这是「一处语义、两套写法」的第二次复发。API.md 是契约文档，
// §5.1 的判据式是**这道守卫的定义**；定义写错，后面所有「照文档核对」都失效，
// 而这正是本仓库纪律 9（函数/提示/文档三处必须同式）要防的事。
//
// 判据两条（不测墙钟）：
//   1. API.md 里每一处「扫描量 … <= N」的行，算式必须含 `(d−1)` 因子、不许出现
//      `days²`（两种写法：判据式表格、引用的拒绝消息，都在扫描范围内）；
//   2. API.md 引用的拒绝消息，必须与 `simulate_scan_error` **逐字相同**
//      （算式与其印出的数自洽，且与实现同源）。
//
// 证伪（改前跑）：第 1 条在判据式与拒绝消息两行上各红一次（无 `days−1`／有
// `days²`）；第 2 条给出 `1 × 100000² ÷ 2 = 4999950000` ≠ 实现的
// `1 × (100000 − 1) × 100000 ÷ 2 = 4999950000`。

///|
/// 文档原文。读失败返回空串（下面的哨兵会让它红，而不是静默全绿）。
fn rc28_api_md() -> String {
  @fs.read_file_to_string("API.md") catch {
    _ => ""
  }
}

///|
/// 取 `line` 里 `start_marker` 之后、`end_marker` 之前的那一段。
fn rc28_slice_between(
  line : String,
  start_marker : String,
  end_marker : String,
) -> String? {
  match line.find(start_marker) {
    None => None
    Some(k) => {
      let rest = line[k + start_marker.length():].to_owned()
      match rest.find(end_marker) {
        None => None
        Some(j) => Some(rest[0:j].to_owned())
      }
    }
  }
}

///|
/// 去掉所有半角空格（`(days − 1)` 与 `(days−1)` 两种排版都要认）。
///
/// 不用 `String::replace(old=" ", new="")`：它在 `new` 为空串时并不删字符，
/// 于是「带空格的算式」会被漏判——判据自己先得是真的。
fn rc28_squeeze(s : String) -> String {
  let sb = StringBuilder()
  for ch in s {
    if ch != ' ' {
      sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
test "RC-28: API.md 的扫描量算式必须含 (d−1) 因子、不许写成 days²" {
  // 反向自证：判据真的能把两种写法钓上来，否则下面的循环恒真。
  let bad = "扫描量   = new_per_day × days² / 2               <= 250000000"
  let bad_norm = rc28_squeeze(bad)
  assert_true(bad_norm.contains("扫描量") && bad_norm.contains("<="))
  assert_true(bad_norm.contains("days²") || !bad_norm.contains("days−1"))
  let checked : Array[String] = []
  for raw in rc28_api_md().split("\n") {
    let norm = rc28_squeeze(raw.to_owned())
    if norm.contains("扫描量") && norm.contains("<=") {
      // `days−1` / `--days−1` 两种写法都认（表格用 `days−1`，消息里是 `--days−1`）。
      if !norm.contains("days−1") {
        fail("API.md 这一行的扫描量算式没有 (d−1) 因子：\{raw}")
      }
      if norm.contains("days²") {
        fail("API.md 这一行还用 days² 写扫描量：\{raw}")
      }
      checked.push(norm)
    }
  }
  // 表格判据式与引用的拒绝消息，两处都得被查到。
  assert_true(checked.length() >= 2)
}

///|
test "RC-28b: API.md 引用的扫描量拒绝消息与实现逐字相同" {
  // 实现侧的真值（一次调用，判据与提示同源）。
  let actual = simulate_scan_error(100000, 1)
  let actual_expr = rc28_slice_between(actual, "得到 ", "（--days ")
  assert_true(actual_expr is Some(_))
  let doc = rc28_api_md()
  let mut found = 0
  for raw in doc.split("\n") {
    let line = raw.to_owned()
    if line.contains("用法错误: simulate 的扫描量") {
      found = found + 1
      match rc28_slice_between(line, "得到 ", "（--days ") {
        None =>
          fail(
            "API.md 引用的扫描量拒绝消息里读不出「得到 …（--days」：\{line}",
          )
        Some(got) =>
          if got != actual_expr.unwrap() {
            fail(
              "API.md 引用的是 \{got}，实现印的是 \{actual_expr.unwrap()}（判据 n·d·(d−1)/2）",
            )
          }
      }
    }
  }
  assert_true(found >= 1)
}
