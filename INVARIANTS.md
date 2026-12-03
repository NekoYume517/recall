# INVARIANTS — recall

本轮（2026-12-03 第六轮）：**找出代码里所有没写下来的规矩，要么证明它成立，要么找出反例。**

每条给出：陈述 → 代码为什么依赖它 → 证明或反例 → 锁住它的测试。
「证明」= 封闭有界域上穷举，或封闭域论证。含糊的「应该没问题」不算。

---

## 已证明成立（P）

### P-1 `replay` 的输出对同一份日志文件是确定的（浮点累加顺序固定）

**陈述**：同一份 JSONL 文件、同一个调度器，`replay` 的每个字段逐位相同，
与调用次数、后端、机器无关。

**为什么需要**：API.md §4 承诺「同输入必得同输出」。破坏方式是隐蔽的：
卡片遍历顺序若取自 `Map`（哈希序），浮点增量的求和顺序就变，
`interval_error_days` 的末位就抖。代码因此显式
`card_ids.sort_by(lexical_compare)`，且事件按 `(reviewed_at, 文件序)` 稳定排序。

**证明**：遍历顺序是 `card_ids` 的**字典序**（确定性），事件序是 `by_card`
的稳定排序（`RJ-2` 已修 Int64 减法回绕），均值用增量式（每步只依赖前一步
与固定顺序）。三者都不含哈希序。

**锁**：`src/replay_test.mbt`、`src/by_card_order_test.mbt`。

---

### P-2 同刻事件的先后由**文件行序**决定 —— 这是一条已知边界，不是 bug

**陈述**：同一张卡在同一秒的两条事件，互换文件行序会得到不同终态。

**为什么需要**：缺 `elapsed_days` 的事件按「上一条」回推间隔，而日志里没有
字段能区分同刻先后。第二十轮（RC-20-3）的结论是**不修语义**，只把边界写成
可执行断言并暴露一个计数器 `same_timestamp_groups`。

**反例（即这条边界的证明）**：同一批数据换行序，实测终态 2.0 vs 6.0。
所以「同输入同输出」里的「同输入」必须解释成「同一份文件」，不是「同一事件集合」。

**锁**：`src/replay_tie_order_boundary_test.mbt`。

---

### P-3 间隔偏差的采样门槛：`scheduled > 0` 是判据，夹取只是防御

**陈述**：`interval_error_days` / `signed_interval_error_days` /
`late_review_ratio` 这三个读数，只在「有上次调度 且 `scheduled > 0` 且有限」
时收样本；`due_at` 不晚于上次复习的事件整个不计入。

**为什么需要**：这三个数字是用户唯一能看到的「调度器准不准」。口径错了，
整个产品的价值主张就错了。

**证明 + 反例（本轮实测，§33.5）**：
- 把 `if planned > 0` 的夹取整个删掉 → 754 条测试**一条不红**。因为采样的
  门槛是 `scheduled > 0`，负值本来过不去。所以**夹取是冗余的**（留着当防御）。
- 把门槛 `scheduled > 0.0` 改成 `>= 0.0` → RC-22-4b/4c/4e 立刻三条红。
  所以**真正决定语义的是那道门槛**。
- `due_at = 上次复习 − 3 天`、`elapsed = 4` ⇒ 三个读数全 0、样本 0。
  API.md §4.1 此前写的「signed = +3、记成整段逾期」是错的，从未发生过。

**锁**：`src/replay_nonfinite_elapsed_regression_test.mbt`、RC-22-4 系列。

---

### P-4 非有限 `elapsed_days` 不进均值（`+Infinity` 与 NaN 都不污染）

**陈述**：`elapsed_days` 为 `+Infinity` / `NaN` 时，那个事件不进偏差均值；
写盘时写成 0，读回重放得到有限值 —— 往返一致。

**为什么需要**：`1e308` 这类合法输入若进均值，`error_sum` 加成 `+Inf`，
CLI 打出的 JSON 不合法（`Infinity` 不是 JSON）。更阴的是叠加：先收一个
`+Inf` 样本，再收一个有限样本，增量均值执行 `Infinity - Infinity` 变 **NaN**，
而且同一份日志落盘（写 0）再读回重放却是有限值 —— `log.mbt` 声明的往返
一致性因此破裂。

**证明**：判据是 `ev.elapsed_days > 0.0 && ev.elapsed_days != 1.0/0.0`，
与 `stats.review_interval`、`ReviewEvent::new` 的写出口（`0`）、API.md §6
逐字一致。

**锁**：`src/replay_nonfinite_elapsed_regression_test.mbt`。

---

## 反例（找到的规矩被违反，或规矩本身不存在）

### C-1 上游 `x/fs` 在 wasm 上读文件慢 1000 倍 —— 本仓 CLI 的下限不在本仓

**陈述（代码假定的）**：`read_file_to_string` 是常数因子的慢，优化解析器有意义。

**反例（逐段实测，8 MB / 8 万事件）**：

| 环节 | 每行 | 占 CLI 整条的比例 |
|---|---|---|
| `@json.parse` 单行 | 2.26 µs | 1.7% |
| `from_jsonl` 全量 | 5.9 µs | 4.4% |
| `compute_stats` | 0.4 µs | 0.3% |
| `by_card` | 0.2 µs | 0.1% |
| **读文件（`read_file_to_string`）** | **~135 µs** | **99.6%** |

同一个 8 MB 文件：wasm 8.2 s，js **5 ms**（`read_file_to_bytes`）。
根因是 `x/fs` 的 `fs_wasm.mbt` 对**每个字节**做一次 FFI 调用
（`byte_array_read_byte`）再 `Array[Byte].push`。0.5.5 与 0.5.6 都一样。

**这条推翻了我自己的一次判断**：我先把 `read_text` 改成
`read_file_to_bytes + utf8.decode_lossy` 想省解码开销 —— 实测 wasm 上
8840 ms vs 原 8257 ms，**更慢**，已撤销。`decode_lossy` 只要 3 ms。

**影响**：本仓所有 CLI 读文件路径；大输入用 `--target js` 绕行。
证据文件：`bench/UPSTREAM_IO_DEFECT.md`、`bench/io_probe/`。

---

### C-2 「预算 `time_budget_ms: 0` = 零预算」是错的 —— 它等于**不限预算**

**陈述（我一度这么以为）**：把预算设成 0 就能确定性地造出「搜索被截断」。

**反例**：`checker.mbt` 的 `let no_deadline = config.time_budget_ms <= 0`，
`docs/exit-codes.md:128` 明写「0 or negative means no time limit」。
所以 0 是**最宽松**的取值，不是最严格的。我用它去造确定性截断，方向反了，
被 lincheck 的类测试当场打红，已改回 1。

---

### C-3 「1 ms 预算下一定搜不完 1201 个操作」不成立 —— 它依赖机器快慢

**陈述（测试假定的）**：小预算下搜索一定被截断。

**反例**：本机 1 ms 不够（返回 `Inconclusive`），CI 机器够（返回
`Consistent`），于是同一个断言在本机绿、在 CI 红。**这是拿机器快慢当契约**，
而该测试文件自己的注释（第 238-239 行）恰好写明不许这么做 —— 实现与它自己
声明的原则打架。

**正确的判据（与机器无关）**：可线性化的历史绝不能被报成有违规。
`Consistent` 与 `Inconclusive` 都诚实；`MinViolation` / `NoWitness` 才撒谎。
已按此修。

---

## 本轮没能证明也没找到反例的（待办）

- `snapshots` 的推进顺序是否**恒等于** `total_reviews` 的递增顺序（目前靠
  「按 card_id 升序、卡内按时间升序」间接成立，没有直接断言）。
- `total_interval` 先 `keys()` 再 `sort_by` 两次遍历之间，若 `final_states`
  被外部改写会怎样（目前 `ReplayResult` 是不可变值，但没有类型层面的保证）。
- `scheduler_lapses` 里「interval 从 >1 缩回 <=1 计一次回退」的阈值 1.0
  是否有文档依据，还是实现里拍的。
