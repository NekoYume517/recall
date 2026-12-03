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

---

## 性能重写所依赖的规矩（S 系列，2026-12-03）

`simulate_with_budget` 从「每天两趟全表扫描 + 整条队列排序」换成「到期队列 +
未来最小堆」（`src/simulate.mbt`）。这一步**只有在下面四条同时成立时**才是
精确等价 —— 单独拿出来写，是因为它们此前一条都没写下来。

### S-1 `"c"+n` 的 `String <` 序 == 数值序

**陈述**：对 `simulate` 自己生成的 id 集合 `{"c0","c1",…,"cN-1"}`，
`"c"+a < "c"+b  ⟺  a < b`（数值）。

**为什么需要**：重写把排序比较器里的 `String` 字典序比较换成**下标**比较
（每次比较不再复制 9 字段的 `CardState`）。这一步只有在「下标序 == 字符串序」
时才是恒等；否则 `--review-limit` 截断先复习哪张卡就变了。

**证明**：MoonBit 的 `String` `<` 是**长度优先**序（`"c2" < "c10"`），
而 `lexical_compare` 是纯字典序（`"c10" < "c2"`）—— 两者在 `N >= 11` 上
结论相反。长度优先序下，先按位数分组、组内字典序 == 数值序，而位数少的
数值恒小于位数多的，于是整体等价于数值序。
**锁**：`src/simulate_optimized_class_test.mbt` 的 `S-1`（穷举 0..20000 全部
下标，`bad=0`）。

**反例（本轮的，已修）**：第一版用 `lexical_compare` 当平局键，
`d90-n20-rl50` 从第 3 天起 `due/backlog/retained` 全变
（`total_reviews` 4388 vs 4384）。`S-3` 的差分测试当场打红。

---

### S-2 积压恒等式 `backlog == due_cards − limit + late`

**陈述**：某天结束时的积压，恒等于「当天到期数 − 当天复习数 + 复习后仍然到期的卡数」。

**为什么需要**：重写删掉了「每天全表重数 `due <= now`」那一趟 O(卡数) 扫描，
改成 O(1) 的算术。若这个等式不成立，`--json` 打出的 `backlog` 与
`final_backlog` 就是错的，而它们正是「积压预测」这个产品的输出。

**证明**：当天到期的卡分两类 —— 复习了的 `limit` 张、没排上的 `due_cards − limit` 张。
没排上的 `due` 不变，仍在到期集合内；复习了的按 **S-3** 恒有 `due > now`，
离开到期集合 —— 除非自定义 `Scheduler` 给出 `due <= now`，那种卡由代码里的
`late` 分支逐张计回。两类不重不漏，等式成立。
**锁**：`S-2 + S-3`（5184 个配置 / 33696 个日格，与全表重数的参考实现逐日比对）。

---

### S-3 三种内置调度器复习后的 `interval_days` 恒 >= 1 天

**陈述**：`sm2_next_interval` / `Fsrs::interval_days` / `Leitner::interval_of`
的返回值在整个有界定义域上 >= 1.0。

**为什么需要**：这是 S-2 的**充要前提**。`add_days(now, d)` 只把 `d` 夹到
`[0, 36500]`，所以「复习后 `due > now`」⟺「`interval_days >= 1.0`」。
三种调度器各自在源头夹：`sm2_next_interval` 的 `raw < 1.0 → 1.0`、
`Fsrs::interval_days` 的 `rounded < 1.0 → 1.0`、`Leitner::interval_of` 的同型夹取。
**锁**：`src/simulate_optimized_class_test.mbt` 的 `I-4`（2400 个
(调度器, 边界输入) 组合，含 `1e308` / 次正规 / 病态自定义盒表）。

**这条同时是一道"夹击"**：谁把下限从 1.0 改成 0，`I-4` 立刻红；即使有人顺手
把它改回去，`S-2 + S-3` 的差分也会红 —— 因为队列会漏卡。

---

### S-4 `due` **不保证**按天对齐 —— 所以不能按"到期日"分桶

**陈述**：`Leitner::with_intervals(n, [1.5])` 这类自定义盒表给出的
`interval_days = 1.5`，于是 `due = now + 1.5 天`，不是 `86400` 的整数倍。

**为什么需要**：重写本来可以更简单（按 `due / 86400` 分桶、每天取一个桶），
但那会**静默丢卡**：落在半天处的卡要么当天被提前复习、要么当天被漏掉。
所以实现坚持用**精确时间戳**做堆键、只把"当天新到期的这一批"排序。
**反例即上句**：`with_intervals(1, [1.5])` 复现即可。
**锁**：`I-4` 的 Leitner 分支覆盖含 `[1.0e-9]` / `[1.0e-300, 1.0e308]` 的病态盒表；
`S-3` 的差分网格里 `new-per-day` / `review-limit` 的 0 边界会走到空队列。

---

### I-6 `R(t=S, S) == 0.9` 是**位级**成立的（实测确认，文档没吹牛）

**陈述**：对每个有限 `S > 0`，`forgetting_curve(S, S)` 的返回值逐位等于 `0.9`。

**为什么需要**：这是 FSRS 里 `S` 的定义（「保持率衰减到 90% 所需天数」）。
`API.md` §3.2 把它写成「逐位成立」—— 这是个可被证伪的硬声明，必须当真核对。

**证明（实测）**：13 个量级 × 1000 个**非格点** `S`（`1e0`..`1e12`），
13000 个样本全部 `exact`，`worst_abs_err = 0`。原因是公式写成
`factor * (t / s)` 而不是 `(factor * t) / s`：`t = s` 时 `t / s` 精确为 `1`，
于是 `pow(1 + 19/81, -0.5)` 是个与 `S` 无关的常数，等于 `0.9` 的最近 Double。
**锁**：`src/fsrs_identity_bitwise_test.mbt` 的 `I-6`。

---

### C-4 `interval_days(S, 0.9) == S` **不是**恒等，只是 1e-12 内近似

**陈述（文档假定的）**：未取整前 `interval_days(S, 0.9)` 应还原出 `S`。

**反例（实测）**：1393 个样本里 `raw == S` 一次都没发生，`worst_abs_err = 5.96e-8`
（`S = 1.38e8` 处）。方向是对的（单调、量级对），但**末位不还原**。
取整后的出口倒是真恒等：恒落在 `[1, 36500]` 且对 `S` 单调不减（5000 步核对）。
**影响**：任何"`interval_days` 是 `R` 的精确逆"的推理都是错的；反解建议值
必须用夹取后的整数走一遍守卫，不能假设还原。
**锁**：`src/fsrs_identity_bitwise_test.mbt` 的 `I-7`。
