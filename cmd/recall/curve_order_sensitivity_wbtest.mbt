// RC-32：同卡同刻事件的**行序**会翻转 curve 的保持率与单调性判词，
// 而 curve 原先一个字都不说（2026-11-29 第二十三轮，外部复审报的第 2 条）
//
// 复现（native release，只把两条同秒事件在文件里对调）：
//
//   $ recall curve --log order-ab.jsonl --buckets 10     # Again 在前
//   [0.0, 0.0]（零间隔样本）    100.00%  ####…
//   [0.9000, 1.0000]            100.00%  ####…
//   → 曲线单调不增，符合遗忘规律
//
//   $ recall curve --log order-ba.jsonl --buckets 10     # Good 在前
//   [0.0, 0.0]（零间隔样本）      0.00%
//   [0.9000, 1.0000]            100.00%  ####…
//   → 曲线出现回升（样本噪声，或分桶过细）
//
// 同一份内容，保持率 100% ↔ 0%，**判词也从「符合遗忘规律」翻成「出现回升」**。
// 机制：`retention_curve` 的样本来自 `review_interval(ev, prev)` —— 同卡首条
// `elapsed_days == 0` 没有前驱、不计入；紧随其后的同刻事件有前驱、计入零间隔桶。
// 换序就换了「哪一条的 grade 被计入」。
//
// 为什么是真缺陷（两层）：
//   1. `API.md` §8 把性质写成无条件：「retention_curve 不受跨卡交错与文件行序
//      影响」——前半句成立（曲线按 card 分组），后半句不成立；
//   2. `replay` 早有同刻告警（RC-20-3），`curve` 却没有出口，读者拿到两个相反
//      结论时没有任何线索。
//
// 修法：`API.md` §8 改成有条件表述 + `curve` 在检测到同刻组时给一条 stderr
// 提示（stdout 表格不动），判据见下三条。
//
// 证伪：`rc32_curve_order_hints` 先写成恒返回空数组的桩（= 修复前「一个字都
// 不说」），第 2、3 条红；换回真实检测后绿。

///|
/// 两条同秒事件的日志文本；`again_first` 决定它们在文件里的先后。
/// 第三条是 1 天间隔的正间隔样本（它让曲线出现第二个桶）。
fn rc32_log_text(again_first : Bool) -> String {
  let first = if again_first {
    "{\"card_id\":\"x\",\"reviewed_at\":1000,\"due_at\":900,\"grade\":0,\"elapsed_days\":0.0}\n" +
    "{\"card_id\":\"x\",\"reviewed_at\":1000,\"due_at\":900,\"grade\":3,\"elapsed_days\":0.0}\n"
  } else {
    "{\"card_id\":\"x\",\"reviewed_at\":1000,\"due_at\":900,\"grade\":3,\"elapsed_days\":0.0}\n" +
    "{\"card_id\":\"x\",\"reviewed_at\":1000,\"due_at\":900,\"grade\":0,\"elapsed_days\":0.0}\n"
  }
  first +
  "{\"card_id\":\"x\",\"reviewed_at\":87400,\"due_at\":90000,\"grade\":3,\"elapsed_days\":1.0}\n"
}

///|
test "RC-32: 只换行序，零间隔桶的保持率就从 100% 变 0%（敏感性确实存在）" {
  let ab = parse_log_text_for_test(rc32_log_text(true))
  let ba = parse_log_text_for_test(rc32_log_text(false))
  let cab = @lib.retention_curve(ab, 10)
  let cba = @lib.retention_curve(ba, 10)
  // 零间隔桶排在最前（RC-22-1 的约定）。
  assert_eq(cab[0].0, 0.0)
  assert_eq(cab[0].1, 0.0)
  assert_eq(cab[0].2, 1.0)
  assert_eq(cba[0].2, 0.0)
  // 正间隔那一行两边相同——变化只来自同刻样本的归属。
  assert_eq(cab[cab.length() - 1].2, cba[cba.length() - 1].2)
}

///|
test "RC-32b: 有同刻组时 curve 必须给一条提示，没有时不许加噪" {
  let tied = parse_log_text_for_test(rc32_log_text(true))
  let hints = rc32_curve_order_hints(tied)
  assert_eq(hints.length(), 1)
  // 无同刻（时刻各不同）→ 不提示。
  let untied = parse_log_text_for_test(
    "{\"card_id\":\"x\",\"reviewed_at\":1000,\"due_at\":900,\"grade\":0,\"elapsed_days\":0.0}\n" +
    "{\"card_id\":\"x\",\"reviewed_at\":2000,\"due_at\":900,\"grade\":3,\"elapsed_days\":0.0}\n",
  )
  assert_eq(rc32_curve_order_hints(untied).length(), 0)
}

///|
test "RC-32c: 提示必须说清三件事——行序、保持率、单调性判词" {
  let hints = rc32_curve_order_hints(
    parse_log_text_for_test(rc32_log_text(true)),
  )
  assert_eq(hints.length(), 1)
  let msg = hints[0]
  assert_true(msg.contains("文件行序"))
  assert_true(msg.contains("保持率"))
  assert_true(msg.contains("单调性"))
  // 指向口径（使用者不读 API.md，但维护者要能顺藤摸瓜）。
  assert_true(msg.contains("API.md"))
  // 不许把提示写成「无影响」——那正是被修掉的旧表述。
  assert_false(msg.contains("不受"))
  assert_false(msg.contains("无影响"))
}
