// recall — 未来负载模拟
//
// 合同：API.md 第 5 节（签名已按 CONTRACT-FIX.md 修正为 AnyScheduler）。
//
// 这是项目最有价值的输出：回答"如果我每天学 N 张新卡，三个月后积压多少"。
//
// **确定性是硬性要求**：伪随机用手写的 LCG，固定种子，不用 @random、
// 不用系统时间。同一配置跑两次，逐日结果必须逐字段相同。
//
// ⚠️ MoonBit 的 Int 是 32 位有符号（wasm 目标实测），乘法会溢出回绕。
// 因此 LCG 全程用 Int64 承载，再用 0x7FFFFFFF 掩码取低 31 位。

// ---------------------------------------------------------------------------
// 线性同余伪随机数（LCG）
// ---------------------------------------------------------------------------

///|
/// 乘数。1103515245 是 Numerical Recipes 的经典取值，低 31 位周期足够长。
let lcg_mul : Int64 = 1103515245L

///|
/// 增量。12345 与上式配对，构成 ANSI C 的经典 LCG。
let lcg_add : Int64 = 12345L

///|
/// 掩码：只保留低 31 位，保证结果非负。
let lcg_mask : Int64 = 0x7FFFFFFFL

///|
/// 归一化分母：2^31。LCG 状态经 lcg_mask 截断后最大取 2^31-1，
/// 除以 2^31 保证映射到 [0, 1)——上界严格排除。用 2^31-1 做分母时
/// 状态 2147483647 会恰好得到 1.0，违反上界承诺。
let lcg_denom : Double = 2147483648.0

///|
/// LCG 推进一步：`state' = (state * 1103515245 + 12345) & 0x7FFFFFFF`。
pub fn lcg_next(state : Int64) -> Int64 {
  (state * lcg_mul + lcg_add) & lcg_mask
}

///|
/// 把 LCG 状态映射到 [0, 1) 的均匀分布。
pub fn lcg_unit(state : Int64) -> Double {
  state.to_double() / lcg_denom
}

///|
/// 造一个「闭包持有状态」的随机源：每次调用推进 LCG 并返回 [0,1)。
///
/// 用 `Ref` 而不是全局变量，是为了让多个策略实例互不干扰、
/// 且同一实例的调用序列严格可复现。
fn make_rng(seed : Int64) -> () -> Double {
  // 种子为 0 会让 LCG 退化成常数序列，替换成 1
  let state = Ref(if seed == 0L { 1L } else { seed })
  fn() {
    state.val = lcg_next(state.val)
    lcg_unit(state.val)
  }
}

// ---------------------------------------------------------------------------
// 配置与结果
// ---------------------------------------------------------------------------

///|
/// 模拟配置。
#derive(Debug)
pub(all) struct SimConfig {
  /// 模拟天数
  days : Int32
  /// 每天新增卡数
  new_per_day : Int32
  /// 每天最多复习数，0 = 无限
  review_limit : Int32
  /// 目标保持率（透传给调度器构造）
  desired_retention : Double
  /// 模拟用户行为：给定到期卡状态，返回评分
  grade_fn : (CardState) -> Grade
  /// 评分策略的随机种子。**记录性字段**：种子实际是通过
  /// `grade_policy_with_seed(name, seed)` 注入 `grade_fn` 闭包的，
  /// `simulate_with` 不读取它——保留在配置里是为了完整回显与
  /// 结果自描述。换种子请走策略工厂，而不是改这个字段。
  seed : Int64
}

///|
/// 默认配置：90 天、每天 20 张、复习上限 200、optimistic 策略（总是 Good）。
///
/// 注意与 CLI 的默认不同层：`cmd_simulate` 的 --policy 默认值是 realistic，
/// 这里的 default 只是库层给出的最理想基线配置。
pub fn SimConfig::default() -> SimConfig {
  {
    days: 90,
    new_per_day: 20,
    review_limit: 200,
    desired_retention: 0.9,
    grade_fn: optimistic_policy(),
    seed: 20240101L,
  }
}

///|
/// 单日统计。
#derive(Debug)
pub(all) struct SimDay {
  /// 第几天（0 起）
  day : Int32
  /// 当天新增卡数
  new_cards : Int32
  /// 当天开始时到期的卡数
  due_cards : Int32
  /// 当天实际复习的卡数（受 review_limit 限制）
  reviewed : Int32
  /// 当天结束时的积压（到期但未复习）
  backlog : Int32
  /// 当天复习中判为"记住了"的数量（分母是 reviewed）
  retained : Int32
}

///|
/// 模拟结果。
#derive(Debug)
pub(all) struct SimResult {
  days : Array[SimDay]
  total_reviews : Int32
  max_backlog : Int32
  final_backlog : Int32
}

// ---------------------------------------------------------------------------
// 评分策略
// ---------------------------------------------------------------------------

///|
/// 从 CardState 估「此刻」的可提取性。
///
/// `grade_fn` 的签名是 `(CardState) -> Grade`（契约如此），它拿不到
/// 调度器实例，也拿不到"现在是第几天"，因此无法直接调用
/// `Scheduler::retrievability(state, now)`——那是唯一精确的做法。
/// 本函数只能用遗忘曲线近似：`R ≈ forgetting_curve(elapsed, stability)`。
///
/// **时间信号从哪来**：`elapsed` 读的是 `interval_days`，而这个字段
/// 在 `simulate_with` 里有特殊约定——复习前会把状态副本里的
/// `interval_days` 换成「真实已过天数」（now − last_review）再喂给
/// 评分器（见 simulate_with 里的关键修正注释）。所以本函数看到的是
/// 真实逾期程度，不是调度器的计划间隔：卡片被积压拖 30 天，这里算出
/// 的 R 会真实跌破 0.9，积压会恶化记忆。
///
/// ⚠️ 契约：**只有 `simulate_with` 这条路径保证这层替换**。若绕过它、
/// 直接拿调度器刚 review 出来的状态调策略，`interval_days` 就是计划
/// 间隔，近似退化成"永远刚到点、记得很牢"——那是修复前的旧行为
/// （背景见 docs/implementation.md 第 9 节）。
///
/// 对 FSRS 这个近似相当准（它的间隔本就由 S 反解，R(I,S)=desired_retention）；
/// 对 SM-2 / Leitner，stability 只是计划间隔的镜像：到点时 R≈0.9、
/// 逾期越久越低——能反映逾期，但没有难度区分度。
///
/// `stability <= 0`（新卡，还没建立记忆）直接返回 0.9：默认能答对。
fn policy_retrievability(cs : CardState) -> Double {
  // **未复习过的新卡**：三种调度器一律按默认 0.9（第十二轮审计，P3）。
  //
  // `stability` 的语义按调度器分派（FSRS=S、SM-2=间隔镜像、Leitner=盒间隔），
  // 而 `Leitner::init` 会写 `stability = interval_of(1) = 1.0`——「尚未建立记忆」
  // 在它身上看起来像「刚复习过、记得很牢」。`simulate_with` 又会把
  // `interval_days` 换成真实流逝天数（新卡是 0），于是
  //
  //     Leitner：R = forgetting_curve(0, 1.0) = 1.0  ⇒ realistic 判 Easy、
  //               pessimistic 的新卡永远不会被记成 Again（r×0.7 = 0.7）
  //     FSRS/SM-2：stability = 0 ⇒ R = 0.9 ⇒ Good / 37% Again
  //
  // 同一个「用户模型」对同一张未复习的卡给出两个成功率，`compare` 与
  // `advice` 的跨算法结论因此不是同口径。判据用**调度器无关**的 `phase`
  // （只有从未复习过才是 `New`），不引入第二套遗忘曲线。
  if cs.phase == New || cs.stability <= 0.0 {
    // 新卡（还没建立记忆）：默认能答对
    return 0.9
  }
  let elapsed = if cs.interval_days > 0.0 { cs.interval_days } else { 0.0 }
  forgetting_curve(elapsed, cs.stability)
}

///|
/// optimistic：总是 Good。
///
/// 用于"最理想情况"基线：如果用户每次都答对，负载曲线长什么样。
pub fn optimistic_policy() -> (CardState) -> Grade {
  fn(_cs) { Good }
}

///|
/// realistic：以 retrievability 为"成功回忆"的概率抽样。
///
/// 抽样流程：
///   1. 用遗忘曲线算出此刻的 R
///   2. 抽 u ~ U[0,1)；u < R 则判为记住，否则判为 Again
///   3. 记住时再按 R 的高低细分 Hard / Good / Easy
///      —— R 高说明记得很牢（Easy），R 一般给 Good，勉强记住给 Hard
///
/// 这样长期看，实际保留率会收敛到目标保持率附近，是真实的用户行为模型。
pub fn realistic_policy(seed : Int64) -> (CardState) -> Grade {
  let next_u = make_rng(seed)
  fn(cs) {
    let r = policy_retrievability(cs)
    let u = next_u()
    if u < r {
      if r > 0.95 {
        Easy
      } else if r > 0.85 {
        Good
      } else {
        Hard
      }
    } else {
      Again
    }
  }
}

///|
/// pessimistic：成功概率乘以 0.7，且即便答对也偏保守（多数给 Hard）。
///
/// 用于"最坏情况"压力测试：复习量会显著上升，积压更容易出现。
pub fn pessimistic_policy(seed : Int64) -> (CardState) -> Grade {
  let next_u = make_rng(seed)
  fn(cs) {
    let r = policy_retrievability(cs) * 0.7
    let u = next_u()
    if u < r {
      if u < r * 0.3 {
        Good
      } else {
        Hard
      }
    } else {
      Again
    }
  }
}

///|
/// 按名字取评分策略。未知名字退回 optimistic。
///
/// 使用固定的默认种子，保证 CLI 不传 --seed 时仍可复现。
pub fn grade_policy(name : StringView) -> (CardState) -> Grade {
  let key = name.to_owned().to_lower()
  if key == "realistic" {
    realistic_policy(20240101L)
  } else if key == "pessimistic" {
    pessimistic_policy(667788L)
  } else {
    optimistic_policy()
  }
}

///|
/// 带显式种子的策略工厂（模拟器与测试用）。
pub fn grade_policy_with_seed(
  name : StringView,
  seed : Int64,
) -> (CardState) -> Grade {
  let key = name.to_owned().to_lower()
  if key == "realistic" {
    realistic_policy(seed)
  } else if key == "pessimistic" {
    pessimistic_policy(seed)
  } else {
    optimistic_policy()
  }
}

///|
/// 名字是否是受支持的评分策略（供 CLI 做用法校验）。
pub fn grade_policy_valid(name : StringView) -> Bool {
  let key = name.to_owned().to_lower()
  key == "optimistic" || key == "realistic" || key == "pessimistic"
}

// ---------------------------------------------------------------------------
// 模拟主体
// ---------------------------------------------------------------------------

///|
/// 第 `day` 天开始时的时刻（第 0 天 = 时间原点）。
fn day_start(day : Int32) -> Timestamp {
  day.to_int64() * 86400L
}

// ---------------------------------------------------------------------------
// 到期队列的两件基础设施（2026-12-03 性能审计）
//
// 这两个循环旧实现里每天各跑一遍（全表扫描），而 `sort_by` 里每比较一次就要
// 把两个 `CardState` 整体取出来、比两次 `String` 字典序。实测
// `--days 5000 --new-per-day 20 --review-limit 200` 76.6 s，其中 74 s 是那
// 个每日全量排序。这里换成「到期队列 + 未来最小堆」之后，每天的排序只覆盖
// 当天新到期的那一小撮，全表扫描两趟都消失了。
// ---------------------------------------------------------------------------

///|
/// 到期次序的全序：(due 升序, card_id「长度优先」升序)。
///
/// 与旧实现逐字相同 —— 这是**可观察行为**的一部分（决定 `--review-limit`
/// 截断时先复习哪张）。
///
/// ## 为什么平局用**下标**而不是 `card_id`
///
/// 本函数只服务 `simulate`，而 simulate 的卡号是它自己按
/// `"c" + next_card_no.to_string()`、从 0 开始逐个加一生成的，且每张卡的
/// 下标就是它被生成时的序号。于是字符串比较退化为
///
///     "c0" … "c9"（长度 2） < "c10" … "c99"（长度 3） < …
///
/// 即**先比位数、再比同位数下的数值** —— 因为同一位数内两位数字串的字典序
/// 与数值序一致，而 `next_card_no` 单调递增。这正是 MoonBit `String` 的
/// `<`（先比长度、再逐字符）在本 id 集合上的取值，于是
///
///     下标 a < 下标 b  ⟺  card_id(a) < card_id(b)
///
/// 对 simulate 生成的全部 id 成立。这不是"近似"，是集合内的恒等；
/// 锁在 `src/simulate_tie_order_test.mbt`（穷举 0..20000 全部相邻对）。
///
/// 换掉字符串比较省两件事：每次比较不再复制两个 `CardState` 结构体
/// （9 字段含 `String`），也不再走字符串长度 + 逐字符比较。堆/排序每天要
/// 做 O(队列) 次比较，这是 `d90-n20-rl200` 这类**小配置**的主要开销来源。
fn due_cmp(due_of : Array[Int64], a : Int32, b : Int32) -> Int32 {
  let da = due_of[a]
  let db = due_of[b]
  if da < db {
    -1
  } else if da > db {
    1
  } else if a < b {
    -1
  } else if a > b {
    1
  } else {
    0
  }
}

///|
/// 最小堆上浮。`heap` 存的是卡片下标，比较键由 `due_cmp` 给出。
fn heap_sift_up(heap : Array[Int32], due_of : Array[Int64], at : Int32) -> Unit {
  let mut i = at
  while i > 0 {
    let parent = (i - 1) / 2
    if due_cmp(due_of, heap[i], heap[parent]) < 0 {
      let tmp = heap[i]
      heap[i] = heap[parent]
      heap[parent] = tmp
      i = parent
    } else {
      break
    }
  }
}

///|
/// 入堆。
fn heap_push(heap : Array[Int32], due_of : Array[Int64], idx : Int32) -> Unit {
  heap.push(idx)
  heap_sift_up(heap, due_of, heap.length() - 1)
}

///|
/// 弹出堆顶（调用方保证非空）并下沉恢复堆序。
fn heap_pop(heap : Array[Int32], due_of : Array[Int64]) -> Int32 {
  let top = heap[0]
  let last = heap[heap.length() - 1]
  heap.truncate(heap.length() - 1)
  if heap.length() > 0 {
    heap[0] = last
    let n = heap.length()
    let mut i = 0
    while true {
      let l = 2 * i + 1
      let r = l + 1
      let mut best = i
      if l < n && due_cmp(due_of, heap[l], heap[best]) < 0 {
        best = l
      }
      if r < n && due_cmp(due_of, heap[r], heap[best]) < 0 {
        best = r
      }
      if best == i {
        break
      }
      let tmp = heap[i]
      heap[i] = heap[best]
      heap[best] = tmp
      i = best
    }
  }
  top
}

///|
/// 运行时中止信息（2026-11-13 追加轮：运行时工作预算）。
///
/// `work` 是**中止时**已累计的到期条数（`Σ due_cards`，超过 `limit` 的第一天），
/// `backlog` / `due_cards` 是那一天的真实状态。
#derive(Debug)
pub(all) struct SimAbort {
  /// 中止发生的那一天（0 基）
  day : Int32
  /// 当天结束时的积压（到期但没排上）
  backlog : Int32
  /// 当天的到期条数（= 当天要排序/处理的队列长度）
  due_cards : Int32
  /// 中止时已累计的到期条数
  work : Int64
  /// 预算
  limit : Int64
}

///|
/// `simulate_with_budget` 的结果：跑完，或撞上预算被中止。
#derive(Debug)
pub(all) enum SimOutcome {
  Completed(SimResult)
  Aborted(SimAbort)
}

///|
/// 用任意调度器跑一次模拟（**不限**运行时工作量）。
///
/// 每天的流程：
///   1. **新卡入场**：造 `new_per_day` 张新卡，`due = now`（当天就学）
///   2. **找到期卡**：所有 `due <= now` 的卡
///   3. **按优先级排序**：先按 due 升序（逾期最久的先复习），
///      再按 card_id 升序（打破平局，保证确定性）
///   4. **受复习上限截断**：最多处理 `review_limit` 张
///   5. **逐张复习**：调 grade_fn 拿评分，再调 scheduler.review 推进状态
///   6. **统计积压**：当天结束时仍 `due <= now` 的卡数
///
/// 注意复习上限的含义：**新卡也占用配额**（与 Anki 一致）。
/// 因此当 backlog 很大时，用户实际上连新卡都学不了——
/// 这正是"积压拖垮学习节奏"的真实机制。
///
/// 需要「撞到运行时长就中止」时用 `simulate_with_budget`。
pub fn[T : Scheduler] simulate_with(s : T, config : SimConfig) -> SimResult {
  match simulate_with_budget(s, config, 9223372036854775807L) {
    Completed(r) => r
    // 预算取 Int64.MAX 时不可达（累计量最大 ~5e14）。防御性分支：
    // 返回一份空结果而不是抛错，保持 `simulate_with` 是全函数。
    Aborted(_) =>
      { days: [], total_reviews: 0, max_backlog: 0, final_backlog: 0, }
  }
}

///|
/// 带**运行时工作预算**的模拟（2026-11-13 追加轮）。
///
/// ## 为什么需要运行时判据
///
/// 前三道 CLI 守卫（单轴 / 卡数乘积 / 扫描量）都是「启动时按三个参数算一个数」，
/// 它们算不出**积压**——积压是运行时涌现的。实测（native release，只改
/// `--review-limit`，其余 `--days 2000 --new-per-day 20`）：
///
///     rl=20 → 9.2 s（最终积压 39844）  rl=200 → 3.1 s（22451）
///     rl=50 → 7.0 s（39275）           rl=500 → 0.3 s（0）
///                                      rl=2000 → 0.3 s（0）
///
/// 五组的扫描量 `new_per_day × days² / 2` 完全相同（4e7），耗时差 30 倍；
/// 主导项是「积压能不能被 `--review-limit` 消化」，而这在启动时不可计算。
///
/// ## 判据
///
/// 每天累计「当天到期条数」`Σ due_cards`（= 当天要排序/处理的队列长度）。
/// 该量与实测耗时近似线性（release 约 1e6–5e6 条/秒，`moon run` debug 约 8e5），
/// 而**判定点只由参数与种子决定**：同一配置两次运行在同一天、同一积压处中止，
/// 与机器快慢、墙钟无关。
///
/// `work_limit <= 0` 按字面执行（第 0 天就中止），不做「不限」的特殊处理。
pub fn[T : Scheduler] simulate_with_budget(
  s : T,
  config : SimConfig,
  work_limit : Int64,
) -> SimOutcome {
  let out : Array[SimDay] = []
  // 所有卡的状态。用 Array 顺序存，索引稳定，便于原地更新。
  let states : Array[CardState] = []
  // ── 到期集合：已到期未复习的卡（`states` 下标），按 (due, card_id) 升序 ──
  //
  // `due_buf[0..due_head]` 是**本窗口内已复习**的残渣（只为下标稳定，随时压缩）；
  // `due_buf[due_head..]` 才是「到期但没排上」的队列。
  //
  // 为什么换成这个结构（2026-12-03 性能审计，见 `bench/sim` 的 before/after）：
  // 旧实现每天 (a) 全表扫描 1 次找到期卡、(b) 对**整条到期队列**排序一次、
  // (c) 全表扫描第 2 次数积压。三件事都是 O(卡数) 或 O(队列 × log 队列)，
  // 每天做一遍 ⇒ O(days × cards)。实测 `--days 5000 --new-per-day 20
  // --review-limit 200` 单测 76.6 s，其中 74 s 是那个每日全量排序
  // （消融：只删 `sort_by` 一行 → 2.22 s）。
  //
  // 新结构的依据是**两条可证的性质**：
  //   1. 复习后 `due > now` 恒成立（三种调度器的间隔都 >= 1 天，
  //      且 `add_days` 夹取后不会回退）⇒ 被复习的卡一定离开到期集合；
  //   2. 未复习的卡 `due` 不变 ⇒ 队列相对次序不变。
  // 于是「昨天的到期队列」在追加「今天新到期的卡」之后**仍然有序**，
  // 每天只需要排序「今天新到的这一小撮」。
  // 与 `states` 平行的 `due` 镜像：堆/排序比较只读这一列 `Int64`，不再每次
  // 比较都复制一份 9 字段的 `CardState`。
  let due_of : Array[Int64] = []
  let due_buf : Array[Int32] = []
  let mut due_head = 0
  // ── 未到期的卡：(due, card_id) 最小堆 ──
  //
  // 只装 `due > now` 的卡，每天弹出堆顶直到 `due > now`，弹出的那一段
  // **天然按 (due, card_id) 升序**（堆序展开），正好是当天新到期的集合。
  let future : Array[Int32] = []
  let mut total_reviews = 0
  let mut max_backlog = 0
  let mut next_card_no = 0
  let mut day = 0
  let mut work : Int64 = 0L
  // 「复习后 due 没有前进」的卡（只有自定义 Scheduler 能触发）：它们的
  // (due, card_id) 次序无法靠追加维持，次日对整条队列重排一次。
  let mut resort_due = false
  while day < config.days {
    let now = day_start(day)
    if resort_due {
      resort_due = false
      if due_head > 0 {
        let keep = due_buf.length() - due_head
        for i in 0..<keep {
          due_buf[i] = due_buf[due_head + i]
        }
        due_buf.truncate(keep)
        due_head = 0
      }
      due_buf.sort_by(fn(a, b) { due_cmp(due_of, a, b) })
    }
    // --- 1. 新卡入场 ---
    let new_today = if config.new_per_day > 0 { config.new_per_day } else { 0 }
    let fresh : Array[Int32] = []
    let mut n = 0
    while n < new_today {
      let cid = "c" + next_card_no.to_string()
      states.push(s.init(cid, now))
      due_of.push(states[states.length() - 1].due)
      let idx = states.length() - 1
      // 契约上 `init` 的 `due == now`，但 `CardState` 是 pub(all)、
      // 自定义 Scheduler 可以给别的值 —— 按实际 due 分流，语义不变。
      if states[idx].due <= now {
        fresh.push(idx)
      } else {
        heap_push(future, due_of, idx)
      }
      next_card_no = next_card_no + 1
      n = n + 1
    }
    // --- 2. 弹出今天新到期的卡 ---
    while future.length() > 0 && due_of[future[0]] <= now {
      fresh.push(heap_pop(future, due_of))
    }
    // 堆弹出的那段已有序，新卡那段无序；统一排「今天新到的」这一小撮。
    // 排序键与旧实现逐字相同：(due 升序, card_id 字典序升序)。
    //
    // 长度 <= 1 时跳过 `sort_by`：即使只有 0/1 个元素，`sort_by` 也要走一遍
    // 闭包构造与参数校验。`d90-n20-rl200` 这类小配置每天只到 20–25 张，
    // 这一步单独就是可测的常数开销。
    if fresh.length() > 1 {
      fresh.sort_by(fn(a, b) { due_cmp(due_of, a, b) })
    }
    for idx in fresh {
      due_buf.push(idx)
    }
    let due_cards = due_buf.length() - due_head

    // --- 3. 复习上限截断 ---
    let limit = if config.review_limit > 0 && config.review_limit < due_cards {
      config.review_limit
    } else {
      due_cards
    }

    // --- 4. 逐张复习 ---
    let mut reviewed = 0
    let mut retained = 0
    let mut late = 0
    let mut j = 0
    while j < limit {
      let idx = due_buf[due_head + j]
      let before = states[idx]
      // ⚠️ 关键修正：喂给 grade_fn 的不是原始状态，而是把 `interval_days`
      // 换成「真实已过天数」（now - last_review）之后的副本。
      //
      // 为什么必须这么做：`grade_fn` 拿不到 `now`，只能从 CardState 推时间。
      // 而 `interval_days` 是**调度器给出的计划间隔**，并非真实流逝的时间。
      // 当卡片被积压拖到逾期 30 天，真实 elapsed 远大于 interval_days，
      // 真实 R 早已跌破 0.9 —— 不做这层替换，策略就会误以为「刚到点、
      // 记得很牢」，于是**积压永远不会恶化记忆**，模拟出的积压偏乐观。
      //
      // 替换之后积压会自我强化：越拖越忘 → 更多 Again → 间隔回退 →
      // 更需要复习。这才是「积压拖垮学习节奏」的真实机制。
      //
      // 注意：只污染传给评分器的副本；`s.review` 仍收到原始 `before`
      // （调度器自己会按 last_review 与 now 算 elapsed，不需要外力帮忙）。
      let elapsed_real = days_between(before.last_review, now)
      let for_grading = {
        card_id: before.card_id,
        stability: before.stability,
        difficulty: before.difficulty,
        reps: before.reps,
        lapses: before.lapses,
        last_review: before.last_review,
        due: before.due,
        interval_days: elapsed_real,
        phase: before.phase,
      }
      let g = (config.grade_fn)(for_grading)
      // 记忆的判定标准：只有 Again 算遗忘（与 SM-2 的 q<3 一致）
      if g != Again {
        retained = retained + 1
      }
      states[idx] = s.review(before, g, now)
      due_of[idx] = states[idx].due
      if states[idx].due <= now {
        // 复习后仍然到期 ⇔ 新 due 没有越过 `now`。三种内置调度器的间隔
        // 都 >= 1 天（`add_days` 也把负间隔夹到 0 而不会回退），所以这里
        // **不可达**；自定义 `Scheduler` 可以给出这种状态。
        // 语义：它明天仍然到期，且**今天**就计入积压。
        late = late + 1
        due_buf.push(idx)
        resort_due = true
      } else {
        // 复习后 due 前进 ⇒ 它离开到期集合，等 `due` 到了再回到队列。
        heap_push(future, due_of, idx)
      }
      reviewed = reviewed + 1
      total_reviews = total_reviews + 1
      j = j + 1
    }
    due_head = due_head + limit
    // --- 5. 统计积压 ---
    //
    // 旧实现再全表扫一遍数 `due <= now`。那一步是 O(卡数)，每天一次，
    // 而它数的东西**恒等于**
    //
    //     没排上的（`due_cards - limit`） + 复习后 due 没前进的（`late`）
    //
    // ——前者是同一批卡（`due` 没被改动），后者按上面的判据逐张计过。
    // 这是 `INVARIANTS.md` 的 **S-3**（积压恒等式），锁在
    // `src/simulate_backlog_identity_test.mbt`。
    //
    // 该恒等式的**前提**是「复习成功的卡一定离开到期集合」，也就是
    // 「新 due > now」。三种内置调度器满足（间隔 >= 1 天）；自定义
    // `Scheduler` 不满足时由上面的 `late` 分支补上，仍是逐张精确的。
    let backlog = due_cards - limit + late
    if backlog > max_backlog {
      max_backlog = backlog
    }
    // 压缩已复习残渣（摊还 O(1)：只在占了一半以上时搬一次）。
    if due_head > 0 && due_head >= due_buf.length() - due_head {
      let keep = due_buf.length() - due_head
      for i in 0..<keep {
        due_buf[i] = due_buf[due_head + i]
      }
      due_buf.truncate(keep)
      due_head = 0
    }
    // --- 7. 运行时工作预算 ---
    //
    // 累计量 = 当天的到期条数（当天要排序/处理的队列长度）。它与实测耗时
    // 近似线性，而且**判定点与墙钟无关**：同一配置两次运行必在同一天、
    // 同一积压处中止（`SimAbort` 逐字段可复现）。
    //
    // 放在「统计积压」之后：中止信息里要给出那一天的**真实积压**，
    // 它比 `due_cards` 更能说明「rl 消化不了」这件事。
    work = work + due_cards.to_int64()
    if work > work_limit {
      return Aborted({ day, backlog, due_cards, work, limit: work_limit, })
    }
    out.push({
      day,
      new_cards: new_today,
      due_cards,
      reviewed,
      backlog,
      retained,
    })
    day = day + 1
  }
  let final_backlog = if out.length() == 0 {
    0
  } else {
    out[out.length() - 1].backlog
  }
  Completed({ days: out, total_reviews, max_backlog, final_backlog, })
}

///|
/// 运行期分发入口（CLI / 需要按名字选算法的地方用）。
///
/// **`config.desired_retention` 在这里真正生效（RC-3，2026-10-27）。**
///
/// 背景：该字段的注释一直写着「透传给调度器构造」，`API.md` 第 5 节把
/// 它列为公开字段，`AdviceRequest::to_config` 每次都填它，但旧实现
/// **没有任何读取点**——两个只差该字段的配置输出逐字段相同：
///   0.9 → total=480  final_backlog=1164
///   0.7 → total=480  final_backlog=1164
/// 而 `Fsrs::with_retention(0.7)` 的实例才是 1089。声明为「透传」的
/// 字段必须真的影响结果，否则调用方会拿到一个自己没要求的实验
/// （与 CLI 侧 R1 缺陷同型，那次只修了 CLI 路径）。
///
/// 语义按调度器分派，与 CLI `--retention` 完全一致：
///   - **FSRS**：用 `AnyScheduler::with_retention` 重建实例（保留自备
///     权重；值按 `clamp_retention` 夹取，(0,1) 外的无效值回退 0.9、
///     越界夹到 [0.5, 0.99]）。
///   - **SM-2 / Leitner**：算法本身没有保持率参数
///     （`desired_retention()` 固定 0.9 / 1.0），字段对它们无效，原样跑。
pub fn simulate(s : AnyScheduler, config : SimConfig) -> SimResult {
  simulate_with(AnyScheduler::with_config(s, config), config)
}
