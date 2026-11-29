// RC-27：API.md §5.1 的 advice 成本上限必须与 `advice_cost_limit()` 同源
// （2026-11-29 第二十三轮审计）
//
// 现象（修复前的 `API.md`，逐字）：
//
//   **阈值 `3e8`**（第十九轮 RC-19-4；修前是 `2.5e9`）
//   | `--days 86 --review-limit 200`（上限档，成本 99%） | `2.99e8` | 15.3 s |
//   | `--days 90 --review-limit 200`（默认档） | `3.27e8` | **exit 2** |
//   代价是**默认档 `--days 90 --review-limit 200` 现在被拒**，拒绝消息会给出
//   `--days 86`（2.99e8，99% 上限）与 `--days 30`（1/8 上限）两档，照改即可。
//   用法错误: … 必须 <= 300000000，得到 202 × 5000² × 200 = 1010000000000
//
// 而实现是 `advice_cost_limit() = 3.4e8`（第十九轮 RC-19-4 经 Lead 裁决回调过一次，
// 见 `cmd/recall/main.mbt` 的「为什么是 3.4e8」与 `docs/implementation.md` §14）：
//
//   $ recall advice --days 90 --review-limit 200     # 默认档，放行（本机 16 s）
//   $ recall advice --days 95 --review-limit 200
//   用法错误: advice 的总成本（…）必须 <= 340000000，得到 202 × 95² × 200 = 364610000 …
//     建议: 保持 --review-limit 200 时把 --days 降到 91 以内（上限档：成本约 98% 上限）
//
// 为什么是真缺陷：`API.md` 是**实现依据**（本仓唯一声明「不得更改签名」的契约文档），
// 它把被回滚的中间版本当成当前事实，且三个数字互相矛盾（阈值 `3e8` ／「默认档被拒」／
// 「上限档 86」）。照着它办事的人会以为**不带参数的 `advice` 是坏的**，并且会去找
// `--days 86` 这一档——而它只是 88% 上限，不是本守卫允准的最慢一档。
//
// 判据三条（都只读文档 + 实现常量，不测墙钟）：
//   1. 文档里每一处「advice 的总成本 … 必须 <= N」的 N == `advice_cost_limit()`；
//   2. 文档里不许出现「默认档」与「exit 2」同行（默认档放行是 RC-19-4 的下界
//      约束，`advice_cost_ceiling_wbtest.mbt` 从实现侧锁住，这里锁文档侧）；
//   3. 文档点名的「上限档」必须是真边界：该 `--days` 放行、+1 被拒。两个出处都查
//      （正文拒绝消息里的建议值、表格里的上限档行），免得只锁一种写法。
//
// 证伪（改前跑这三条）：300000000 ≠ 340000000；「`--days 90 …` 默认档 … **exit 2**」；
// 86 放行且 87 也放行（真上限档是 91）。

///|
/// 文档原文。测试的 cwd 是模块根（与 `docs_test_count_wbtest.mbt` 同口径）。
///
/// 读失败返回空串：下面的每一条判据都有「抽到几条」的哨兵，空串会让它们
/// 直接红，而不是静默全绿。
fn rc27_api_md() -> String {
  @fs.read_file_to_string("API.md") catch {
    _ => ""
  }
}

///|
/// 从 `head` 之后紧邻的数字串读出 Int64（调用方保证 `head` 在 `line` 里）。
fn rc27_number_after(line : String, head : String) -> Int64? {
  match line.find(head) {
    None => None
    Some(k) => {
      let rest = line[k + head.length():]
      let sb = StringBuilder()
      for ch in rest {
        if ch >= '0' && ch <= '9' {
          sb.write_char(ch)
        } else {
          break
        }
      }
      if sb.to_string().length() == 0 {
        None
      } else {
        parse_int64_loose(sb.to_string())
      }
    }
  }
}

///|
/// 抽出「advice 的总成本 … 必须 <= N」里的 N（每行一处）。
///
/// 只认 `必须 <= ` 之后的十进制整数字面量，别处的数字不参与——判据要指向
/// **这一句话里的那个数**，不是全文里出现过 `340000000`。
fn rc27_doc_cost_limits(text : String) -> Array[Int64] {
  let out : Array[Int64] = []
  for raw in text.split("\n") {
    let line = raw.to_owned()
    if line.contains("advice 的总成本") {
      if rc27_number_after(line, "必须 <= ") is Some(v) {
        out.push(v)
      }
    }
  }
  out
}

///|
/// 抽出文档点名的「上限档」`--days` 值：正文建议句与表格行两种写法。
fn rc27_doc_upper_tier_days(text : String) -> Array[Int32] {
  let out : Array[Int32] = []
  for raw in text.split("\n") {
    let line = raw.to_owned()
    // 写法一：拒绝消息正文「… 把 --days 降到 91 以内（上限档：成本约 98% 上限 …」
    let by_message = line.contains("把 --days 降到 ") &&
      line.contains("（上限档")
    // 写法二：表格行「| `--days 91 --review-limit 200`（**上限档**） | …」
    //
    // 排除「（旧上限档）」那一行：它记的是 2.5e9 时代的档位，本来就该被拒。
    let by_table = line.has_prefix("| `--days ") &&
      line.contains("上限档") &&
      !line.contains("旧上限档")
    if by_message || by_table {
      let head = if by_message { "把 --days 降到 " } else { "| `--days " }
      match rc27_number_after(line, head) {
        Some(v) => out.push(v.to_int())
        None => ()
      }
    }
  }
  out
}

///|
/// 真上限档：从默认档 90 往上找第一个被拒的档，它前一档（与
/// `advice_cost_ceiling_wbtest.mbt` 的找法一致）。
fn rc27_true_upper_tier_days() -> Int32 {
  let mut d = 90
  while d <= 400 && !advice_cost_over(d, 200) {
    d = d + 1
  }
  d - 1
}

///|
test "RC-27: API.md 里 advice 成本上限的每一处数字都等于实现常量" {
  let limits = rc27_doc_cost_limits(rc27_api_md())
  // 哨兵：抽取器必须真的抽到东西，否则「全部相等」是空真的。
  assert_true(limits.length() >= 1)
  for v in limits {
    if v != advice_cost_limit() {
      fail(
        "API.md 写 advice 成本上限是 \{v}，实现是 \{advice_cost_limit()}",
      )
    }
  }
}

///|
test "RC-27b: API.md 不许说默认档被拒（默认档放行是守卫的下界约束）" {
  // 反向自证：判据真的能钓上这种行（否则下面那个循环恒真）。
  let probe = "| `--days 90`（默认档） | `3.27e8` | **exit 2** |"
  assert_true(probe.contains("默认档") && probe.contains("exit 2"))
  let text = rc27_api_md()
  assert_true(text.contains("默认档"))
  for line in text.split("\n") {
    if line.contains("默认档") && line.contains("exit 2") {
      fail("API.md 说默认档 exit 2：\{line}")
    }
  }
}

///|
test "RC-27c: API.md 点名的「上限档 --days N」必须真的在边界上" {
  let days = rc27_doc_upper_tier_days(rc27_api_md())
  // 两种写法都必须在文档里出现，各抽到一条——少一种就等于放过一种写法。
  assert_true(days.length() >= 2)
  let edge = rc27_true_upper_tier_days()
  for d in days {
    assert_true(!advice_cost_over(d, 200))
    if !advice_cost_over(d + 1, 200) {
      fail(
        "API.md 把 --days \{d} 叫作上限档，但 --days \{d + 1} 也放行（真上限档是 \{edge}）",
      )
    }
  }
}
