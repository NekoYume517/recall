// RJ-R 收口：`grade` 重复键的容量判定必须按**生效值**（last-wins）走。
//
// API.md §2 明确：重复键后者覆盖前者（与 `@json.parse` 落到 Map 一致）。
// `event_from_line` 取到的 `grade` 是最后一个，但 `grade_spelling_from_line`
// 曾按**第一个** `"grade"` 取原文做 2^53 容量判定，于是：
//
//   - 前一个 `grade` 是小整数、后一个（生效）是 `9.007199254740993e15`
//     （= 2^53+1）⇒ 该拒未拒，2^53+1 被静默舍入成 2^53；
//   - 前一个 `grade` 超 2^53、后一个（生效）是 `3`
//     ⇒ 该收未收，合法事件被误拒。
//
// 两条都与 last-wins 语义相反。修复后原文扫描取**最后一个**同名键。

///|
test "grade 重复键: 生效值 2^53+1 必须按原文拒收（last-wins）" {
  let bad = "{\"card_id\":\"c\",\"grade\":1.0,\"reviewed_at\":1700000000,\"due_at\":1700000000,\"grade\":9.007199254740993e15,\"elapsed_days\":0.0}\n"
  match ReviewLog::from_jsonl(bad) {
    Ok(log) =>
      fail(
        "重复 grade 的生效值 2^53+1 被静默接受（grade_raw=" +
        log.events[0].grade_raw.to_string() +
        "）",
      )
    Err(BadLine(_, _)) => ()
    Err(_) => fail("期望 BadLine")
  }
}

///|
test "grade 重复键: 生效值为合法小整数时不得因前面的超大拼写误拒" {
  let good = "{\"card_id\":\"c\",\"grade\":9.007199254740993e15,\"reviewed_at\":1700000000,\"due_at\":1700000000,\"grade\":3,\"elapsed_days\":0.0}\n"
  match ReviewLog::from_jsonl(good) {
    Ok(log) => {
      inspect(log.events[0].grade_raw.to_string(), content="3")
      inspect(Grade::label(log.events[0].grade), content="good")
    }
    Err(_) => fail("生效值 3 的合法事件被误拒")
  }
}
