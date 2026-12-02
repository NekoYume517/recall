// recall CLI
//
// 合同：API.md 第 7 节。
//
//   recall replay   --log <file.jsonl> --scheduler sm2|fsrs|leitner [--json]
//   recall compare  --log <file.jsonl> --a sm2 --b fsrs
//   recall simulate --scheduler fsrs --days 90 --new-per-day 20 --review-limit 200 --policy realistic
//   recall stats    --log <file.jsonl>
//   recall curve    --log <file.jsonl> --buckets 10
//
// 退出码：0 成功 / 1 数据错误 / 2 用法错误。
// 输出流：数据（JSON / TSV / 表格 / 摘要 / 用法）走 stdout，
//         诊断（用法错误 / 数据错误 / 守卫拒绝 / 预算中止 / 提示）走 stderr。
//
// 实现说明：
// - 手写参数解析（`--key value` / `--flag`），不引 argparse——
//   依赖越少，CLI 越不容易因为版本漂移而坏。
// - MoonBit 的 `fn main` 只能返回 Unit，退出码靠 `@sys.exit`。
// - MoonBit 不支持多行字符串字面量，用法文本用数组拼。

// ---------------------------------------------------------------------------
// 输出通道：数据 / 诊断
// ---------------------------------------------------------------------------
//
// **契约（API.md 第 7 节）**：stdout 只放数据——`--json` 的 JSON、`--anki` 的
// TSV、各命令的表格与摘要、用法文本；诊断一律走 stderr——用法错误、数据错误、
// 量级守卫的拒绝理由、预算中止、⚠ 解读提示。
//
// 为什么（第十七轮审计 F1）：本工具的主用法是
//
//     recall replay --log x.jsonl --json > out.json
//
// 旧实现把诊断也 `println` 到 stdout，于是日志有一行坏数据时 `out.json` 里躺着
// 一行中文错误、退出码 1 —— 文件不是 JSON，而 stdout 已经被写脏。`--anki`
// 侧同理：`--json --anki` 同给时的提示行原本会混进 TSV 正文。
//
// 两个接收端用 `Ref` 暴露：进程级 stdout/stderr 在 `moon test` 进程里分不开，
// 白盒测试必须能把它们换成内存收集器，才能断言「诊断不污染 stdout」。
// `cli_stream_split_wbtest.mbt` 就是锁这条的。

///|
let stdout_sink : Ref[(String) -> Unit] = { val: fn(msg) { println(msg) }, }

///|
let stderr_sink : Ref[(String) -> Unit] = { val: fn(msg) { eprintln(msg) }, }

///|
/// 数据输出（stdout）：表格、摘要、JSON、TSV、用法文本。
fn emit(msg : String) -> Unit {
  let sink = stdout_sink.val
  sink(msg)
}

///|
/// 诊断输出（stderr）：用法错误、数据错误、守卫拒绝、预算中止、提示。
///
/// 受 `diag_enabled` 闸约束——机读正文 + 后端无独立 stderr 时静默，
/// 避免把一行中文告警写进 `out.json`。**致命**诊断不走这里，走
/// `fatal_diag`（见 RC-43-1）。
fn diag(msg : String) -> Unit {
  if diag_enabled.val {
    let sink = stderr_sink.val
    sink(msg)
  }
}

///|
/// **致命**诊断输出（stderr）：数据错误、用法错误、守卫拒绝、预算中止。
///
/// 与 `diag` 的区别只有一条：**不受机读闸约束**（RC-43-1，2026-12-03）。
///
/// ## 为什么必须分两个出口
///
/// `should_emit_diag` 的收益是「正文不变形」，代价是「失败无原因」。这个
/// 权衡在**提示**上成立（丢一条同刻事件告警，用户仍拿到完整 JSON），但在
/// **致命**诊断上不成立：致命诊断一定发生在任何数据正文之前
/// （`load_log` 在解析前、各守卫在 `emit` 前、用法错误在分发前），此时
/// stdout 上**没有正文可变形**。闸保护的是一个不存在的正文，代价是抹掉
/// 唯一的失败原因。
///
/// 实测（wasm-gc，2026-12-03）：
///
///     recall replay --log 不存在的文件 --json   → exit 1，两流均 0 字节
///     recall replay --log 不存在的文件          → exit 1，数据错误: 无法读取文件 …
///
/// 用户拿到的是「一个字节都没有的失败」，脚本无法区分「文件不存在」
/// 「JSON 坏了」「参数写错了」——正是 `load_log` 五条分支各写一句原因
/// 想避免的事。
///
/// ## 为什么仍然写 stderr 而不是改走 stdout
///
/// 保持「stdout 只放数据」这条既有契约（第十七轮 F1）。wasm-gc 上
/// `eprintln` 会由 core 落回 stdout，那是后端的性质，不是本函数的
/// 选择——三个后端的行为因此一致：**原因总是出现在诊断流上**。
fn fatal_diag(msg : String) -> Unit {
  let sink = stderr_sink.val
  sink(msg)
}

///|
/// 后端有没有**独立的 stderr**。
///
/// wasm-gc 没有：core 的 `console.mbt` 写着 `eprintln` “Currently not supported
/// on Wasm-gc backend, will fallback to standard output”。本工具的主用法是
///
///     recall replay --log x.jsonl --scheduler fsrs --json > out.json
///
/// 同刻事件提示走 `diag`，在 wasm-gc 上就落进 `out.json` 中间：文件不再是
/// 一个 JSON 文档，退出码却仍是 0（2026-12-01 复现）。
#cfg(target="wasm-gc")
fn backend_has_stderr() -> Bool {
  false
}

///|
#cfg(not(target="wasm-gc"))
fn backend_has_stderr() -> Bool {
  true
}

///|
/// 一条诊断该不该真的写出去：后端分不开两条流、且这条命令在写机读正文时，
/// 宁可丢掉提示也不让正文变形。
fn should_emit_diag(has_stderr : Bool, machine_output : Bool) -> Bool {
  has_stderr || !machine_output
}

///|
/// 诊断总闸，`main` 在分发子命令前按上面的判据设定。
let diag_enabled : Ref[Bool] = { val: true, }

///|
/// `--name` / `--name=value` 的生效值（与 `Args` 的解析口径一致：
/// 纯 flag 与 `--name=` 算开，显式 `false`/`0` 算关）。
fn arg_flag_on(args : Array[String], name : String) -> Bool {
  let bare = "--" + name
  let eq_form = "--" + name + "="
  let mut on = false
  for a in args {
    if a == bare {
      on = true
    } else if a.has_prefix(eq_form) {
      let value = a[eq_form.length():a.length()].to_owned()
      on = !(value == "false" || value == "0")
    }
  }
  on
}

///|
/// 这条命令行是不是在写机读正文：`replay --json`（JSON 文档）与
/// `--anki`（TSV，每行一条记录）都算。其余输出（表格、摘要、用法）是给人
/// 读的，丢诊断只会少信息。
fn machine_output_from_args(args : Array[String]) -> Bool {
  arg_flag_on(args, "json") || arg_flag_on(args, "anki")
}

// ---------------------------------------------------------------------------
// 参数解析
// ---------------------------------------------------------------------------

///|
/// 解析后的命令行参数。
struct Args {
  /// `--key value` 形式
  params : Map[String, String]
  /// `--flag` 形式（无值）
  flags : Map[String, Bool]
  /// 不以 `--` 开头的裸 token（第十二轮审计：不再静默忽略，
  /// 由 positional_args_error 统一报用法错误）
  positionals : Array[String]
}

///|
/// 手写解析，支持三种形式：
///   - `--key value`   ：下一项不以 `--` 开头时当作值
///   - `--key=value`   ：按**第一个** `=` 切分（值里可以再含 `=`）
///   - `--flag`        ：无值，记为布尔 flag
///
/// `--key=`（右侧为空）记入 params 且值为空串：这样数值参数会经
/// `get_opt → Some("") → parse_*_loose("") = None` 走到「用法错误 exit 2」，
/// 而不是静默回退默认值；布尔参数仍靠 `Args::has`（params 或 flags 命中即真）
/// 正常工作，`--json=` 与 `--json` 等效。
///
/// **重复参数**：同一 key 给多次时**后者胜出**（last-wins），
/// 两种形式共用这一规则，也不再另行报错——避免打断既有脚本。
///
/// RC-1（2026-10-27）：旧实现只按空格切分，`--days=10` 会整体落进
/// flags（键值一起丢失），参数静默回退默认值且退出码 0：
///   `replay --scheduler=sm2` 实跑 fsrs、`simulate --days=10` 实跑 90 天。
fn parse_args(argv : Array[String]) -> Args {
  let params : Map[String, String] = Map([])
  let flags : Map[String, Bool] = Map([])
  let positionals : Array[String] = []
  let mut i = 0
  while i < argv.length() {
    let tok = argv[i]
    if tok.has_prefix("--") {
      let body = tok.substring(start=2, end=tok.length())
      // **键名为空**（单独一个 `--`）不是参数（第十三轮审计，P3）。
      //
      // `--` 是所有 CLI 的「选项结束」记号，本工具不支持它；但也不能把它
      // 当成「名字为空的参数」：那样 `-- 5` 会把 `5` 静默收成空键的值
      // （既不当位置参数报错、也不当非法值报错），而报错信息会打印成
      // 「未知参数 （…）」——空名字的位置什么都没有，用户看不出写错了什么。
      // 归入位置参数即可复用既有的第五种报错形态（`positional_args_error`），
      // 它会如实列出多余的 `'--'`。
      if body.length() == 0 {
        positionals.push(tok)
        i = i + 1
        continue
      }
      // --- 等号形式：按第一个 '=' 切成 key=value ---
      match body.find("=") {
        Some(eq) => {
          if eq == 0 {
            // `--=value` 与单独 `--` 一样没有参数名；保留原 token 供位置
            // 参数诊断展示，不能写入 params[""] 后打印空白“未知参数”。
            positionals.push(tok)
            i = i + 1
            continue
          }
          let key = body.substring(start=0, end=eq)
          let value = body.substring(start=eq + 1, end=body.length())
          // 空值也写入 params（值为空串），让调用方有机会报「提供了但非法」；
          // 静默丢弃才是缺陷。
          params[key] = value
          // 同一键的后一次出现覆盖前一次，跨 params/flags 也一样。
          flags.remove(key)
          i = i + 1
          continue
        }
        None => ()
      }
      let has_next = i + 1 < argv.length()
      if has_next && !argv[i + 1].has_prefix("--") && !is_bool_switch(body) {
        params[body] = argv[i + 1]
        flags.remove(body)
        i = i + 2
      } else {
        flags[body] = true
        params.remove(body)
        i = i + 1
      }
    } else {
      // 裸 token（位置参数）**收下而不是丢掉**（第十二轮审计，P3）：
      // 子命令本身已经在 main 里取走，所以进到这里的一定是多余的。旧实现
      // 直接跳过，于是 `recall simulate 200` 跑默认 90 天并 exit 0——
      // 与 N-5（未知键）/ 空值（--days=）/ 非法值（--days abc）/ flag 形态
      // 四种「提供了但不对必须报错」的形态不一致。
      positionals.push(tok)
      i = i + 1
    }
  }
  { params, flags, positionals, }
}

///|
/// 把**用户输入的片段**放进报错消息时的展示形式（第十九轮 RC-19-5）。
///
/// 报错要引用用户的原文（`--seed` 写错了得让人看见自己写了什么），但超长输入
/// 会把整条消息撑爆：`--seed 9…9（4000 位）` 会让一行诊断变成几百行，
/// 终端刷屏之后真正的原因（「需要一个整数」）反而被冲走。
///
/// 规则（**头尾都留**）：不超过 `keep` 个字符就原样返回；超了保留前 `keep`
/// 与后 `keep`，中间用 `…(共 N 字符，省略 M 字符)…` 标出代价——只留开头会让
/// 用户看不到自己写错的末几位，只留结尾则丢掉上下文。
///
/// `keep` 取 60：两条 60 字符的片段加省略标注约 150 个字符，常见终端一行能放
/// 下，同时长到足以认出「这一串是什么」。
fn echo_clip(s : String, keep : Int32) -> String {
  let n = s.length()
  if n <= keep * 2 + 8 {
    return s
  }
  let head = s.substring(start=0, end=keep)
  let tail = s.substring(start=n - keep, end=n)
  head +
  "…(共 " +
  n.to_string() +
  " 字符，省略 " +
  (n - keep * 2).to_string() +
  " 字符)…" +
  tail
}

///|
/// 报错里回显用户输入的统一入口（带默认 `keep = 60`）。
fn echo_field(s : String) -> String {
  echo_clip(s, 60)
}

///|
/// **纯开关**（布尔）键的清单（第二十轮 RC-20-2）。
///
/// `parse_args` 看到 `--key` 时先判断「下一个 token 是不是以 `--` 开头」：
/// 不是就当**值**收进 params，是就当 flag。这套规则对值形参数（`--log`、
/// `--days`…）没问题，但对纯开关会把后面的**裸 token 静默吞成值**：
///
///     recall replay --json stray --log r.jsonl --scheduler fsrs
///       -> exit 0，正常输出；`stray` 成了「--json 的值」被吃掉
///     recall replay --log r.jsonl --scheduler fsrs stray
///       -> exit 2「不接受位置参数，多余的 'stray'」
///
/// 同一类错法两种结果。更糟的是 flag 被提升成值形参数后，`Args::flag` 仍返回
/// true（非空即真），所以**输出形态没变、错误也没报**。
///
/// 修法：把已知的开关清单下沉到解析层——这些键后面跟的裸 token 一律落进
/// positionals（复用既有的「第五种报错形态」），不再被吞。
/// 显式 `--json=false` / `--json=1` 走等号分支，语义不变。
fn is_bool_switch(key : String) -> Bool {
  key == "json" || key == "anki"
}

///|
fn Args::get(self : Args, key : String, fallback : String) -> String {
  match self.params.get(key) {
    Some(v) => v
    None => fallback
  }
}

///|
/// 参数存在性查询：None = 未提供，Some = 提供了（可能值不合法）。
/// 数值参数需要区分这两种情况——前者用默认值，后者报用法错误。
fn Args::get_opt(self : Args, key : String) -> String? {
  self.params.get(key)
}

///|

///|
fn Args::flag(self : Args, key : String) -> Bool {
  // **布尔参数的生效值**（第十二轮审计，P3）：`--json=false` / `--json=0`
  // 必须真的关掉。修复前只看「键在不在」（`Args::has`），于是
  // `replay --log x --json=false` 照样输出 JSON —— 显式给了 false 却被当成
  // 开启，与「`--key=value` 等价于 `--key value`」的自我描述直接冲突。
  // 其余取值按「非空即真」处理（`--json=` 等价 `--json`，既有规则不变）。
  if !self.has(key) {
    return false
  }
  match self.params.get(key) {
    Some(v) => !(v == "false" || v == "0")
    // `--json`（纯 flag 形态）与 `--json=`（空串）都按「开」处理。
    None => true
  }
}

///|
fn Args::has(self : Args, key : String) -> Bool {
  match self.params.get(key) {
    Some(_) => true
    None =>
      match self.flags.get(key) {
        Some(_) => true
        None => false
      }
  }
}

// ---------------------------------------------------------------------------
// 宽松的数字解析（不抛异常，非法值返回 None）
//
// moonbitlang/core/string 的 parse_* 是 `raise` 风格，
// 在 CLI 里到处 try/catch 很啰嗦，这里自己实现一份"探测式"解析。
// ---------------------------------------------------------------------------

///|
fn digit_of(c : UInt16) -> Int32 {
  if c >= '0' && c <= '9' {
    c.to_int() - 48
  } else {
    -1
  }
}

///|
/// 解析整数。允许前导 +/−，不允许其它字符。
///
/// 累加用 Int64 承载，但结果必须落在 32 位有符号范围内才返回——
/// 否则 `--days 4294967297` 会被 `.to_int()` 截断成 1、`--days 2^63`
/// 被截断成 0，超长窗口静默当成短窗口跑完。越界返回 None，
/// 由调用方走「用法错误 exit 2」路径。
fn parse_int_loose(s : String) -> Int32? {
  let t = s.trim_space().to_owned()
  if t.length() == 0 {
    return None
  }
  let mut i = 0
  let mut neg = false
  if t[0] == '-' {
    neg = true
    i = 1
  } else if t[0] == '+' {
    i = 1
  }
  if i >= t.length() {
    return None
  }
  let mut acc : Int64 = 0L
  while i < t.length() {
    let dg = digit_of(t[i])
    if dg < 0 {
      return None
    }
    acc = acc * 10L + dg.to_int64()
    // 越界即失败：等收完全部数字再判断会被 Int32 截断吞掉错误
    //（例：4294967297 截断后恰好等于 1，落回合法范围）。
    if acc > 2147483648L {
      return None
    }
    i = i + 1
  }
  let signed = if neg { -acc } else { acc }
  if signed < -2147483648L || signed > 2147483647L {
    None
  } else {
    Some(signed.to_int())
  }
}

///|
/// 解析 64 位整数。与 `parse_int_loose` 同一套「探测式」规则，
/// 但结果允许落在 Int64 **全域** `[-2^63, 2^63-1]`——`--seed` 用它解析，
/// 否则 `--seed 3000000000` 会被 Int32 解析误报非法。
///
/// **为什么不能直接用 Int64 累加幅值**（第十九轮 RC-19-3）：幅值 2^63 在
/// Int64 上界之外，`-9223372036854775808` 因此被当成越界拒绝。修前实测
///
///     9223372036854775807   -> Some（上界可达）
///     -9223372036854775807  -> Some
///     -9223372036854775808  -> None（下界不可达，注释却写「全域」）
///
/// 更糟的是**溢出判据本身不严**：`(limit - dg) / 10` 这类先减后除的写法在
/// 19 位数上会被舍入放过，`-9223372036854775999` 能静默通过。现在改成
/// 「末位之前的守卫 + 末位单独判」：
///
///   1. `acc > 922337203685477580` 直接 None（再乘 10 必溢出）；
///   2. `acc == 922337203685477580` 时末位只允许 0..7（正负同界 2^63-1），
///      只有负号分支在最后一位额外允许 8——那一格的值就是 Int64 下界本身。
fn parse_int64_loose(s : String) -> Int64? {
  let t = s.trim_space().to_owned()
  if t.length() == 0 {
    return None
  }
  let mut i = 0
  let mut neg = false
  if t[0] == '-' {
    neg = true
    i = 1
  } else if t[0] == '+' {
    i = 1
  }
  if i >= t.length() {
    return None
  }
  // 末位之前的上界：再乘 10 接一位数字仍不越界
  let pre_limit : Int64 = 922337203685477580L
  let mut acc : Int64 = 0L
  while i < t.length() {
    let dg = digit_of(t[i])
    if dg < 0 {
      return None
    }
    if acc > pre_limit {
      return None
    }
    // 恰好等于 pre_limit 时，末位只允许 0..7（正负同界 2^63-1）；
    // 负号分支在最后一位允许 8（幅值 2^63 只对 Int64 下界合法）。
    // 为避免 `acc * 10 + 8` 在 Int64 上回绕成负值，这一格只标记不累加。
    let dg64 = dg.to_int64()
    if acc == pre_limit {
      let last_digit_ok = if neg && i == t.length() - 1 {
        dg64 <= 8L
      } else {
        dg64 <= 7L
      }
      if !last_digit_ok {
        return None
      }
      if dg64 == 8L {
        return Some(-9223372036854775808L)
      }
    }
    acc = acc * 10L + dg64
    i = i + 1
  }
  if neg {
    Some(-acc)
  } else {
    Some(acc)
  }
}

///|
/// 解析浮点。支持 `1`、`1.5`、`-0.25`、`+2.`。
///
/// **整数部分带溢出预检（RC-5，2026-10-27）**：累加用 Int64 承载，
/// 与 `parse_int_loose` / `parse_int64_loose` 同一套「快过界就拒绝」做法。
///
/// 为什么必须预检：旧实现只有 `int_part = int_part * 10L + dg`，超长数字
/// 静默回绕；小数部分随后照常拼上，于是回绕后的整数 + 用户的小数位
/// 构成一个"看起来合法"的值：
///   18446744073709551616.7  (= 2^64 + 0.7)   → 0.70
///   36893488147419103232.9  (= 2*2^64 + 0.9) → 0.90
/// `--retention` 是决定间隔倍率的一等参数（dr=0.7 与 0.9 差 2.7 倍间隔），
/// 把它静默改写成另一个合法值，比静默改写 `--days` 更严重。
///
/// 上界取 `(2^63-1 - 9) / 10`，即"再多接一位十进制数字仍不越界"的临界值；
/// 超出即返回 None，由调用方走「用法错误 exit 2」。
fn parse_double_loose(s : String) -> Double? {
  let t = s.trim_space().to_owned()
  if t.length() == 0 {
    return None
  }
  let mut i = 0
  let mut neg = false
  if t[0] == '-' {
    neg = true
    i = 1
  } else if t[0] == '+' {
    i = 1
  }
  // 与 parse_int64_loose 同法的溢出预检（见其注释的推导）
  let limit : Int64 = 9223372036854775807L
  let mut int_part : Int64 = 0L
  let mut any = false
  while i < t.length() {
    let dg = digit_of(t[i])
    if dg < 0 {
      break
    }
    // acc*10+dg > limit ⟺ acc > (limit-dg)/10（整数除法）
    if int_part > (limit - dg.to_int64()) / 10L {
      return None
    }
    int_part = int_part * 10L + dg.to_int64()
    any = true
    i = i + 1
  }
  let mut value = int_part.to_double()
  if i < t.length() && t[i] == '.' {
    i = i + 1
    let mut scale = 0.1
    while i < t.length() {
      let dg = digit_of(t[i])
      if dg < 0 {
        break
      }
      value = value + dg.to_double() * scale
      scale = scale / 10.0
      any = true
      i = i + 1
    }
  }
  if !any || i != t.length() {
    return None
  }
  if neg {
    Some(-value)
  } else {
    Some(value)
  }
}

// ---------------------------------------------------------------------------
// 格式化
//
// 不用 Double::to_string（它会给出 0.9000000000000001 这类尾巴，
// 而且某些值会走科学计数法），自己按位数四舍五入。
// 注意 Int 只有 32 位，所以缩放用 Int64。
// ---------------------------------------------------------------------------

///|
/// 定点小数格式化，四舍五入到 `digits` 位。
///
/// 防护：定点换算 `v * 10^digits` 用 Int64 承载，超出 Int64 表示范围
/// （约 9.22e18）时会静默饱和成 92233720368547758.07 这类垃圾值——
/// 合法输入（`elapsed_days` 允许任意有限 Double，如 1e300）也会触发。
/// 超出定点安全范围，或非零值会按请求精度舍成零时，退回
/// `Double::to_string`（指数形式），长度受控且量级诚实。
fn fmt_float(x : Double, digits : Int32) -> String {
  // Int64 定点安全上界：留出 0.5 的进位余量后仍远小于 2^63-1
  let fixed_limit = 9.0e18
  let scale_dbl = @math.pow(10.0, digits.to_double())
  let mag = if x < 0.0 { -x } else { x }
  let scaled_mag = mag * scale_dbl
  if mag.is_nan() || scaled_mag > fixed_limit || (mag > 0.0 && scaled_mag < 0.5) {
    // 非有限、定点溢出，或非零值会按请求精度舍成零：交给 Double
    // 自己的字符串化（指数形式），避免把 5e-324 天标成 0.0000 天。
    return x.to_string()
  }
  let neg = x < 0.0
  let v = if neg { -x } else { x }
  let mut scale : Int64 = 1L
  let mut i = 0
  while i < digits {
    scale = scale * 10L
    i = i + 1
  }
  let rounded = @math.floor(v * scale.to_double() + 0.5).to_int64()
  let ip = rounded / scale
  let fp = rounded % scale
  let body = if digits == 0 {
    ip.to_string()
  } else {
    let fs = fp.to_string()
    let sb = StringBuilder()
    sb.write_string(ip.to_string())
    sb.write_string(".")
    let mut pad = 0
    while pad < digits - fs.length() {
      sb.write_string("0")
      pad = pad + 1
    }
    sb.write_string(fs)
    sb.to_string()
  }
  if neg {
    "-" + body
  } else {
    body
  }
}

///|
/// 百分比格式化（0.9123 → "91.23%"）。
fn fmt_pct(x : Double) -> String {
  fmt_float(x * 100.0, 2) + "%"
}

///|
/// **JSON 数字**格式化：非有限值写成 `null`，其余照 `fmt_float`。
///
/// 为什么必须单独一个出口（第十二轮审计，P2）：`fmt_float` 对非有限值的兜底
/// 是 `Double::to_string`，它给出 `Infinity` / `NaN` —— 这两个**不是 JSON
/// 字面量**。`recall replay --json` 的字段曾经因此产出
/// `"interval_error_days":Infinity`：退出码 0、机器读不了，而且是静默的。
///
/// 这是**通用的序列化层守卫**，不是给某一个字段打补丁：这条 JSON 里所有浮点
/// 出口（`interval_error_days` 与 `final_intervals` 的每一项）都走它，将来
/// 新增字段也走它。`null` 是 JSON 对「没有可用数值」的既定表达，且解析器与
/// 调用方都能立刻分辨（比偷偷写成 0 或一个巨大值诚实）。
fn fmt_json_number(x : Double, digits : Int32) -> String {
  if x.is_nan() || x == 1.0 / 0.0 || x == -1.0 / 0.0 {
    "null"
  } else {
    fmt_float(x, digits)
  }
}

///|
/// 十六进制数字表（`cell_text` 用，避免 `Char` → 数字字符串的切片）。
let cell_hex_digits : Array[String] = [
  "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "A", "B", "C", "D", "E", "F",
]

///|
/// 表格单元格净化：**日志文本是不可信数据**（第十七轮审计 F2）。
///
/// 卡号来自 `reviews.jsonl`——它可能由别的工具生成，Anki 卡号里带换行/制表符
/// 并不稀奇。原样打进表格会破三件事：
///
///   1. 「一张卡一行」——`a\nb` 让 `stats` / `replay` / `compare` 多出一行，
///      靠行数解析表格的脚本错位；
///   2. 列宽——制表符跳到下一个 TAB 位，整行错位；
///   3. 终端安全——`\u001B[2J` 这类 ANSI 序列能清屏、改色、伪造提示。
///
/// 所以控制字符转成可见形式（`\n` / `\r` / `\t` / `\uXXXX`），宽度按转义后的
/// 长度算。三个输出出口各有各的守卫：`--json` 走 `Json::string` 转义、
/// `--anki` 走 CSV 引号规则（`anki_escape_field`），这里是第三个——控制台表格。
fn cell_text(s : String) -> String {
  let sb = StringBuilder()
  for c in s.to_array() {
    let v = c.to_int()
    if c == '\n' {
      sb.write_string("\\n")
    } else if c == '\r' {
      sb.write_string("\\r")
    } else if c == '\t' {
      sb.write_string("\\t")
    } else if v < 0x20 || (v >= 0x7F && v <= 0x9F) {
      sb.write_string("\\u")
      sb.write_string(cell_hex_digits[(v >> 12) & 0xF])
      sb.write_string(cell_hex_digits[(v >> 8) & 0xF])
      sb.write_string(cell_hex_digits[(v >> 4) & 0xF])
      sb.write_string(cell_hex_digits[v & 0xF])
    } else {
      sb.write_char(c)
    }
  }
  sb.to_string()
}

///|
/// 左对齐、右侧补空格到 `width`（宽度按 `cell_text` 转义后的长度算）。
fn pad_right(s : String, width : Int32) -> String {
  let cell = cell_text(s)
  let sb = StringBuilder()
  sb.write_string(cell)
  let mut n = width - cell.length()
  while n > 0 {
    sb.write_string(" ")
    n = n - 1
  }
  sb.to_string()
}

///|
/// 右对齐、左侧补空格到 `width`（宽度按 `cell_text` 转义后的长度算）。
fn pad_left(s : String, width : Int32) -> String {
  let cell = cell_text(s)
  let sb = StringBuilder()
  let mut n = width - cell.length()
  while n > 0 {
    sb.write_string(" ")
    n = n - 1
  }
  sb.write_string(cell)
  sb.to_string()
}

///|
/// 横向分隔线。
fn hr(width : Int32) -> String {
  let sb = StringBuilder()
  let mut i = 0
  while i < width {
    sb.write_string("-")
    i = i + 1
  }
  sb.to_string()
}

///|
/// 简易条形图（用 # 表示），用于积压趋势。
fn bar(value : Double, max_value : Double, width : Int32) -> String {
  let cells = if max_value <= 0.0 {
    0
  } else {
    (value / max_value * width.to_double()).to_int()
  }
  let n = if cells < 0 { 0 } else if cells > width { width } else { cells }
  let sb = StringBuilder()
  let mut i = 0
  while i < n {
    sb.write_string("#")
    i = i + 1
  }
  sb.to_string()
}

// ---------------------------------------------------------------------------
// 用法文本
// ---------------------------------------------------------------------------

///|
/// 用法说明。数组拼装，因为 MoonBit 没有多行字符串。
fn usage_text() -> String {
  // ⚠️ 本函数里**不许出现手写的数字字面量**：凡要显示的数都读 `cli_*` /
  // `*_limit()` 常量（第二十一轮 RC-21-1）。`usage_constants_wbtest.mbt` 会扫
  // 渲染结果里的每个整数并逐个查白名单——白名单本身也由这些常量生成，所以
  // 「下一个改上限的人不用记得改 help」。
  let lines = [
    "recall - 间隔重复调度引擎 (SM-2 / FSRS-5 / Leitner)",
    "",
    "用法:",
    "  recall replay   --log FILE --scheduler sm2|fsrs|leitner [--json|--anki]",
    "  recall compare  --log FILE --a sm2 --b fsrs",
    "  recall simulate --scheduler fsrs [--days " +
    cli_days_default().to_string() +
    "] [--new-per-day " +
    cli_per_day_default().to_string() +
    "]",
    "                  [--review-limit " +
    cli_review_limit_default().to_string() +
    "] [--policy realistic] [--retention " +
    cli_retention_default_text() +
    "] [--seed N]",
    "  recall advice   --scheduler fsrs [--days " +
    cli_days_default().to_string() +
    "] [--review-limit " +
    cli_review_limit_default().to_string() +
    "]",
    "                  [--target-backlog " +
    cli_target_backlog_default().to_string() +
    "] [--policy realistic] [--retention " +
    cli_retention_default_text() +
    "] [--seed N]",
    "  recall stats    --log FILE",
    "  recall curve    --log FILE [--buckets " +
    cli_buckets_default().to_string() +
    "]",
    "",
    "选项:",
    "  --log            复习日志路径 (JSONL, 每行一个事件)",
    "  --scheduler      调度器: sm2 | fsrs | leitner",
    "  --a / --b        compare 的左右两侧调度器",
    "  --days           模拟天数 (默认 " +
    cli_days_default().to_string() +
    ", 上限 " +
    cli_days_max().to_string() +
    "；simulate 允许 " +
    cli_days_min().to_string() +
    " = 空结果，advice 必须 >= 1)",
    "  --new-per-day    每天新增卡片数 (默认 " +
    cli_per_day_default().to_string() +
    ")",
    "  --days × --new-per-day 的乘积上限 " +
    cli_total_cards_max().to_string() +
    " 张（每次模拟逐日逐卡推进）",
    "  --new-per-day × --days² ÷ 2 的扫描量上限 " +
    simulate_scan_limit().to_string() +
    "（模拟器每天两趟全表扫描），超界 exit 2",
    "  --review-limit   每天复习上限, 0 表示不限 (默认 " +
    cli_review_limit_default().to_string() +
    ")",
    "  --policy         评分策略: optimistic | realistic | pessimistic (默认 realistic)",
    "  advice 的成本守卫: 探测上界 × --days² × --review-limit <= " +
    advice_cost_limit().to_string() +
    "，超界 exit 2",
    "  simulate 的运行时工作预算: 累计到期条数 <= " +
    simulate_work_limit().to_string() +
    "，超出即中止 exit 2（大 --days × 小 --review-limit）",
    "  --buckets        保持率曲线分桶数 (默认 " +
    cli_buckets_default().to_string() +
    ", 上限 " +
    cli_buckets_max().to_string() +
    ")",
    "  --retention      目标保持率 (默认 " +
    cli_retention_default_text() +
    ", fsrs 有效区间 [" +
    cli_retention_min_text() +
    "," +
    cli_retention_max_text() +
    "], 越界夹到边界)",
    "  --target-backlog advice 的积压目标, 张 (默认 " +
    cli_target_backlog_default().to_string() +
    " = 清零)",
    "  --seed           模拟的伪随机种子 (默认 " +
    cli_seed_default().to_string() +
    ", " +
    cli_seed_bits().to_string() +
    " 位整数)",
    "  --json           以 JSON 输出 (仅 replay, 与 --anki 同给时被忽略)",
    "  --anki           以 Anki 文本导入格式(TSV)输出最终状态 (仅 replay, 优先于 --json)",
    "",
    "参数写法: --key value 与 --key=value 等价；--flag 表示布尔开",
    "          同一参数重复给出时后者生效 (last-wins)",
    "          不以 -- 开头的裸参数会被拒绝（必须写成 --key value 或 --key=value）",
    "          单独一个 -- 也不被接受：本工具没有「选项结束」记号，它会被当成多余的裸参数",
    "",
    "退出码: 0 成功 / 1 数据错误 / 2 用法错误",
    "输出: 数据 (JSON/TSV/表格/摘要/本说明) 走 stdout, 诊断 (错误/警告/提示) 走 stderr",
    "",
  ]
  let sb = StringBuilder()
  for line in lines {
    sb.write_string(line)
    sb.write_string("\n")
  }
  sb.to_string()
}

// ---------------------------------------------------------------------------
// 保持率曲线标签
// ---------------------------------------------------------------------------

///|
/// 曲线桶标签。常规桶是左闭右开 `[lo, hi)`；零间隔样本桶是单个
/// `(0, 0)`——`[0.0, 0.0)` 是数学上的空区间，读者会以为曲线丢了数据，
/// 所以打闭区间 `[0.0, 0.0]` 并注明语义。
///
/// **`only_zero` 决定注语口径**（第二十二轮 RC-22-2）：RC-22-1 之后
/// `(0, 0)` 不再只出现在「全部样本都是零间隔」的场景——混入正间隔样本时
/// 它照样是单独一档。此时说「全部为零间隔」就是在说谎（曲线明明还画着
/// `[15, 20]`），必须改成只描述这一档。

///|
/// 定点标签的安全上界（Int64 之内，留出进位余量）。
fn curve_fixed_limit() -> Double {
  9.0e18
}

///|
/// 这个量级用定点 `digits` 位小数**装不下**吗？
///
/// `elapsed_days` 是任意有限 Double（1e300 也合法）。定点换算走 Int64，
/// 越界后会饱和；`scaled_ceil` 的自校正循环在饱和值上永远等不到 `n >= s`，
/// 于是 `curve` 在 1e300 这种输入上**挂死**（2026-12-01 实测：1e300 + 4 桶
/// 30 s 不返回），循环退出后打出的上界也会小于桶里的样本。所以量级越界的
/// 桶改用 Double 的字符串化（指数形式）打标签，既终止也诚实。
fn curve_exceeds_fixed(x : Double, digits : Int32) -> Bool {
  let mag = if x < 0.0 { -x } else { x }
  mag * curve_scale(digits) > curve_fixed_limit()
}

///|
/// 一个非零桶的标签：`[lo, hi)`，末桶是闭区间 `[lo, hi]`。
///
/// **取整方向是契约的一部分**（RC-33）：下界向下取整、上界向**上**取整，
/// 于是打印出来的区间**包含**桶的真实区间。用最近取整（RC-31 那版）会出现
/// 「两端都往里收」的标签：真桶 `[0.0009, 0.00104]` 打成 `[0.0009, 0.0010]`,
/// 上界比桶里最大的样本 0.00104 还小 —— 区间不空、也不含样本。
///
/// 量级超出 Int64 定点范围的一端（1e300 这类）退回 Double 字符串化：
/// `to_string` 是最短往返表示，值就是原值，包含性不受影响。
fn curve_bucket_label(
  lo : Double,
  hi : Double,
  digits : Int32,
  is_last : Bool,
) -> String {
  let close = if is_last { "]" } else { ")" }
  let lo_text = if curve_exceeds_fixed(lo, digits) {
    lo.to_string()
  } else {
    fmt_scaled(scaled_floor(lo, digits), digits)
  }
  let hi_text = if curve_exceeds_fixed(hi, digits) {
    hi.to_string()
  } else {
    fmt_scaled(scaled_ceil(hi, digits), digits)
  }
  "[" + lo_text + ", " + hi_text + close
}

///|
/// 定点刻度 `10^digits`。`digits` 由 `curve_label_digits_max()` 封顶，
/// 12 位仍在 Double 的整数精确区内。
fn curve_scale(digits : Int32) -> Double {
  @math.pow(10.0, digits.to_double())
}

///|
/// `x` 按 `digits` 位小数**向下**取整后的定点整数（`floor(x·10^d)`）。
///
/// 两个细节：
/// - **噪声吸附**：桶沿是 `max/n·k` 算出来的，常常落在格点上却带着 1e-16 的
///   乘法残差（`0.0007*1e5 = 700000.0000000001`）。这种残差是浮点噪声，不是
///   「真的差一点」，直接 floor 会白丢一格、ceil 会白进一格（标签尾巴上长出
///   `…001`）。残差 ≤ 1e-6 格时吸附到格点。
/// - **自校正**：`x*scale` 本身带 ≤0.5 ulp 误差，可能把 399.99999999999994
///   抬成 400。校正子句与判据用同一个表达式比较，保证不跨格。
fn scaled_floor(x : Double, digits : Int32) -> Int64 {
  let s = x * curve_scale(digits)
  // 超出 Int64 定点范围：饱和返回，绝不让下面“往回收”的循环在饱和值上空转。
  if s >= curve_fixed_limit() {
    return 9223372036854775807L
  }
  if s <= -curve_fixed_limit() {
    return -9223372036854775807L - 1L
  }
  if scaled_on_grid(s) {
    let n = @math.round(s).to_int64()
    // 负的小量：round 会把它吸成 0，下界就落到了样本的**右边**，
    // `[0,0]` 这种退化区间还会让非空桶看起来是空的（SUB-12）。
    // 向负方向至少保留一格。
    if n == 0L && s < 0.0 {
      return -1L
    }
    return n
  }
  let mut n = @math.floor(s).to_int64()
  while n.to_double() > s {
    n = n - 1L
  }
  n
}

///|
/// `x` 按 `digits` 位小数**向上**取整后的定点整数（`ceil(x·10^d)`）。
///
/// 上界必须朝外取整（RC-33）：否则 `[0.0009, 0.00104]` 会被打成
/// `[0.0009, 0.0010]`——上界比桶里最大的样本还小。
fn scaled_ceil(x : Double, digits : Int32) -> Int64 {
  let s = x * curve_scale(digits)
  // 同 `scaled_floor`：越界立刻饱和返回。这里曾经是活锁 —— `ceil(s).to_int64()`
  // 饱和成 Int64::MAX 后，`n.to_double() < s` 恒真，`n = n + 1L` 溢出回绕，
  // 循环永不结束（1e300 的桶让 `curve` 30 秒不返回）。
  if s >= curve_fixed_limit() {
    return 9223372036854775807L
  }
  if s <= -curve_fixed_limit() {
    return -9223372036854775807L - 1L
  }
  if scaled_on_grid(s) {
    let n = @math.round(s).to_int64()
    // 正的小量：round 会把它吸成 0，上界就落到了样本的**左边**，
    // 非空桶被打成 `[0.000000000000, 0.000000000000]`（SUB-12）。
    // 向上取整至少给一格：样本仍在 `[lo, hi)` 内，且区间不再退化。
    // `s == 0.0` 仍是 0 —— 零间隔桶的语义不能动（RC-31）。
    if n == 0L && s > 0.0 {
      return 1L
    }
    return n
  }
  let mut n = @math.ceil(s).to_int64()
  while n.to_double() < s {
    n = n + 1L
  }
  n
}

///|
/// 定点刻度值是否实质落在格点上（残差 ≤ 1e-6 格，见 `scaled_floor`）。
fn scaled_on_grid(s : Double) -> Bool {
  let n = @math.round(s)
  let diff = if s > n { s - n } else { n - s }
  diff <= 1.0e-6
}

///|
/// 把定点整数按 `digits` 位小数打印（`1799, 2` → `"17.99"`）。
fn fmt_scaled(v : Int64, digits : Int32) -> String {
  let neg = v < 0L
  let mag = if neg { -v } else { v }
  let mut scale : Int64 = 1L
  let mut i = 0
  while i < digits {
    scale = scale * 10L
    i = i + 1
  }
  let ip = mag / scale
  let fp = mag % scale
  let body = if digits == 0 {
    ip.to_string()
  } else {
    let fs = fp.to_string()
    let sb = StringBuilder()
    sb.write_string(ip.to_string())
    sb.write_string(".")
    let mut pad = 0
    while pad < digits - fs.length() {
      sb.write_string("0")
      pad = pad + 1
    }
    sb.write_string(fs)
    sb.to_string()
  }
  if neg {
    "-" + body
  } else {
    body
  }
}

///|
/// 让**每一桶**的打印区间都说得过去所需的（统一）小数位。
///
/// 起点是调用方按桶宽挑的基数（1/2/3/4 位），再往上抬直到下面三条同时成立
/// （上限 `curve_label_digits_max()`）：
///
/// 1. **不退化**：`lo` 与 `hi` 打印成不同的串（`[x, x)` 是空区间记号）；
/// 2. **不吞邻桶**：相邻两个非空桶的打印区间不得重叠（相接可以——真区间在
///    桶沿上是同一个数），更不许跨桶重叠；
/// 3. **不放大**：打印区间的宽度不超过真实桶宽的 1.5 倍。没有这一条，
///    `[0.0006, 0.0007)` 这种「包含但粗得读不出量级」的标签就合法了。
///
/// 全表统一位数而不是逐行变，是为了让标签列能上下对齐、也能横向比较。
/// 零间隔桶 `(0, 0)` 走 `zero_interval_label`（本来就打印成 `[0.0, 0.0]`），
/// 不参与抬精度——否则一个 (0,0) 桶会把整表精度无谓地拉满。
fn curve_label_digits(
  curve : Array[(Double, Double, Double)],
  base : Int32,
) -> Int32 {
  let mut digits = base
  while digits < curve_label_digits_max() {
    if !curve_labels_degraded(curve, digits) {
      break
    }
    digits = digits + 1
  }
  digits
}

///|
/// `digits` 位小数下，这组桶的标签是否还「说不过去」（见
/// `curve_label_digits` 的三条）。全部用**定点整数**比较，避免同一组边界
/// 在浮点上比出两种结论。
///
/// 相邻两桶的打印区间**允许相接甚至重叠一格**：桶沿是同一个数，`ceil(沿)`
/// 必然 ≥ `floor(沿)`，而包含性又要求两端朝外取整——重叠是包含性的必然代价，
/// 指着它判负等于要求「精确」，那得把位数抬到能写完 `17.9890104` 这种边界，
/// 标签会失控（12 位小数）。所以这里守的是「**非邻桶**不许重叠」。
fn curve_labels_degraded(
  curve : Array[(Double, Double, Double)],
  digits : Int32,
) -> Bool {
  let scale = curve_scale(digits)
  // 非零桶的 [lo, hi] 定点表示与真实宽度。
  let los : Array[Int64] = []
  let his : Array[Int64] = []
  let widths : Array[Double] = []
  for row in curve {
    if !(row.0 == 0.0 && row.1 == 0.0) {
      // 定点装不下的量级由 `curve_bucket_label` 走指数形式，不参与这一轮
      // 「同一精度下是否说得过去」的比较（否则一行 1e300 会把整表精度抬满）。
      if !curve_exceeds_fixed(row.0, digits) &&
        !curve_exceeds_fixed(row.1, digits) {
        los.push(scaled_floor(row.0, digits))
        his.push(scaled_ceil(row.1, digits))
        widths.push(row.1 - row.0)
      }
    }
  }
  for i in 0..<los.length() {
    // 1. 不退化：`[x, x)` 是空区间记号，而桶里有样本。
    if los[i] == his[i] {
      return true
    }
    // 2. 不放大：打印宽度 <= 1.5 × 真实宽度（否则「包含」但粗得读不出量级）。
    let printed_w = (his[i] - los[i]).to_double() / scale
    if printed_w > widths[i] * 1.5 {
      return true
    }
    // 3. 不吞邻桶：非邻桶的打印区间不许重叠（相邻只允许在桶沿处叠一格）。
    for j in (i + 2)..<los.length() {
      if los[j] < his[i] {
        return true
      }
    }
  }
  false
}

///|
/// 标签精度的上限（位）。12 位小数 ≈ 0.09 µs，细于任何日历能表达的间隔。
fn curve_label_digits_max() -> Int32 {
  12
}

///|
fn zero_interval_label(
  row : (Double, Double, Double),
  only_zero : Bool,
) -> String {
  if row.0 == 0.0 && row.1 == 0.0 {
    return if only_zero {
      "[0.0, 0.0]（全部为零间隔）"
    } else {
      "[0.0, 0.0]（零间隔样本）"
    }
  }
  "[" + fmt_float(row.0, 1) + ", " + fmt_float(row.1, 1) + ")"
}

// ---------------------------------------------------------------------------
// 参数生效值/守卫（对抗性审计 P3：打印值必须等于生效值）
// ---------------------------------------------------------------------------

///|
/// `--retention` 的**生效值**：fsrs 会被 `Fsrs::with_retention`
/// 夹到 [0.5,0.99]、无效值回退 0.9（scheduler.mbt），其它调度器
/// 没有该参数、原样透传。打印参数行前先过这里，保证「打印值=生效值」。
fn effective_retention(sched_name : String, requested : Double) -> Double {
  if sched_name != "fsrs" {
    return requested
  }
  if requested.is_nan() || requested <= 0.0 || requested >= 1.0 {
    0.9
  } else if requested < 0.5 {
    0.5
  } else if requested > 0.99 {
    0.99
  } else {
    requested
  }
}

///|
/// 参数行里「目标保持率」这一格该打印什么（R-3，2026-11-11 审计）。
///
/// 修复前非 FSRS 调度器也把**请求值**原样打出来：
///
/// ```
/// 提示: sm2 调度器没有目标保持率参数（算法局限），--retention 0.70 未生效（仅 FSRS 支持）
/// 参数: 5 天, 每天新增 5 张, 复习上限 200, 目标保持率 0.70, 种子 20240101
/// ```
///
/// 紧邻的两行自相矛盾：前一行说没生效，后一行把它当成生效值列出来。这与
/// 项目已经修过的 R1「打印值必须等于生效值」是同一类问题 —— 那时修的是
/// FSRS 越界夹取，非 FSRS 这一支被漏掉了。
fn retention_field_text(sched_name : String, effective : Double) -> String {
  if sched_name == "fsrs" {
    fmt_float(effective, 2)
  } else {
    "n/a（该调度器不支持）"
  }
}

///|
/// `--retention` 请求值与生效值不一致时的提示行；一致时返回空串。
/// 复现 `with_retention` 的夹取逻辑而不是调用它——那条路径在 lib 里，
/// 这里只负责把同一决策如实告诉用户。
fn retention_hint(sched_name : String, requested : Double) -> String {
  if sched_name != "fsrs" {
    return ""
  }
  let eff = effective_retention(sched_name, requested)
  if eff == requested {
    return ""
  }
  if requested.is_nan() || requested <= 0.0 || requested >= 1.0 {
    "提示: --retention \{fmt_float(requested, 4)} 无效（合法区间 (0,1)），已按默认 0.9 生效"
  } else {
    "提示: --retention \{fmt_float(requested, 4)} 超出 [0.5,0.99]，已按 \{fmt_float(eff, 2)} 生效"
  }
}

// ---------------------------------------------------------------------------
// CLI 常量：**凡是会出现在 `--help` 里的数字，都必须有名字、并且由守卫和
// 帮助页读同一个函数**（第二十一轮 RC-21-1）。
//
// 上一轮（RC-20-4）只把三条文案改成引用实现，同一段 help 里还留着十几个人肉
// 写的数字。只要其中任何一个守卫上限变了而 help 没跟上，就又是一次「帮助印的
// 数和实现判的数不一样」。所以这里把数字全部收成常量，并在
// `usage_constants_wbtest.mbt` 里用「渲染结果里的整数 ⊆ 常量渲染值集合」锁死。
// ---------------------------------------------------------------------------

///|
/// `--days` 的单轴上界（simulate / advice 共用）。
fn cli_days_max() -> Int32 {
  100000
}

///|
/// `--days × --new-per-day` 的乘积上界（张）。
fn cli_total_cards_max() -> Int64 {
  100000L
}

///|
/// `--new-per-day` / `--review-limit` 的单轴上界。
fn cli_per_day_max() -> Int32 {
  100000
}

///|
/// `--buckets` 的上界。
fn cli_buckets_max() -> Int32 {
  10000
}

///|
/// `--buckets` 的默认值。
fn cli_buckets_default() -> Int32 {
  10
}

///|
/// `--days` 的默认值。
fn cli_days_default() -> Int32 {
  90
}

///|
/// `--new-per-day` 的默认值。
fn cli_per_day_default() -> Int32 {
  20
}

///|
/// `--review-limit` 的默认值（0 = 不限）。
fn cli_review_limit_default() -> Int32 {
  200
}

///|
/// **文档里用例总数的唯一权威声明**（第二十二轮 RC-22-5）。
///
/// `docs/DEMO.md` 有两处硬编码的用例总数（`moon test # N 个测试` 与
/// `Total tests: N, passed: N`），而那两行下面自己写着「这一行是硬编码的
/// 期望值，每加一条测试都要跟着改」——一个只能靠人记住的数字，必然漂移：
/// 2026-11-13 它就错过一次（文档 482 / 实际 510）。
///
/// 用例总数是 `moon test` 的运行时事实，库代码看不见它，所以本仓库能做的
/// 只有「单一事实源 + 机检」：这个常量是唯一权威值，`docs_test_count_wbtest`
/// 断言 DEMO.md 里**每一处**该值都等于它。加测试时改这里与文档各一处，
/// 漏改任何一边都会红。
///
/// 更新流程：`moon test` 末尾打印 `Total tests: N`，把 N 写进这里与 DEMO.md。
/// 漏改会被 `docs_test_count_wbtest` 的 RC-22-5c 抓住（它数源码树里的
/// `test "…"` 块并与本常量比对），不必再靠人记。
fn docs_test_count() -> Int32 {
  820
}

///|
/// `--seed` 的默认值。
fn cli_seed_default() -> Int64 {
  20240101L
}

///|
/// `--seed` 的宽度（帮助文案里的「64 位整数」）。
fn cli_seed_bits() -> Int32 {
  64
}

///|
/// `--retention` 的生效区间下界（百分数，与 help 的 `[0.5,0.99]` 对应）。
fn cli_retention_min_percent() -> Int32 {
  50
}

///|
/// `--retention` 的生效区间上界（百分数）。
fn cli_retention_max_percent() -> Int32 {
  99
}

///|
/// `--target-backlog` 的默认值。
fn cli_target_backlog_default() -> Int32 {
  0
}

///|
/// `--days` 的下界（advice 必须 >= 1；simulate 允许 0 = 空结果）。
fn cli_days_min() -> Int32 {
  0
}

///|
/// `--retention` 的默认值，帮助文案形式（`0.9`）。
///
/// 注意：help 里写的是 `0.9` 这种**小数**形态，`rc21_ints` 会把 `0.9` 拆成
/// 两个整数 `0` 和 `9`——所以白名单必须包含这两个数，并且它们必须真的来自
/// 常量（`cli_retention_min_percent / 10` 之类）而不是凭空写的。
fn cli_retention_default_text() -> String {
  "0.9"
}

///|
/// 保留区间下界的文案形态（`0.5`）。
fn cli_retention_min_text() -> String {
  fmt_decimal_percent(cli_retention_min_percent())
}

///|
/// 保留区间上界的文案形态（`0.99`）。
fn cli_retention_max_text() -> String {
  fmt_decimal_percent(cli_retention_max_percent())
}

///|
/// 把百分数整数渲染成 `0.xx` 形态：50 -> `0.5`、99 -> `0.99`。
/// 用整数运算避免浮点尾差（`0.5` 与 `0.50` 在白名单里是两个不同的整数集合）
fn fmt_decimal_percent(pct : Int32) -> String {
  if pct % 10 == 0 {
    "0." + (pct / 10).to_string()
  } else {
    "0." + pct.to_string()
  }
}

///|
/// 帮助页白名单（第二十一轮 RC-21-1）：**由常量生成**，不是手写清单。
///
/// ## 判据
///
/// 「帮助里出现的每个整数」都必须能在这里找到来源。来源分两类：
///
/// **(A) 实现常量**——上限、默认值、预算。它们由 `cli_*` / `*_limit()` 提供，
/// 改一个数 help 就跟着变。这一类**不需要人工判断**，加新数只需加常量。
///
/// **(B) 协议文本的固定表述**——这些数**不是**实现常量，而是文案本身的语法：
/// 退出码的三个取值、公式里的「÷2」、`[0.5,0.99]` / `0.9` 里的小数点前后。
/// 它们**不可能**「由实现推出」，因为它们是「怎么说话」而不是「说话的内容」。
/// 这一类靠人工判断，所以下面**每一个都写明：为什么它不算实现常量、以及它变了
/// 什么时候需要人重审**（Lead 裁决 2026-11-29：让下一个人能复核，
/// **不许**为了自动化把「所有小整数」一律放行——那等于取消判据）。
///
/// ## 为什么不能用「把 0..9 全部放行」来省事
///
/// 那会让 `--days 上限 10000` 这种**改坏了的常量**也蒙混过关（10000 拆成
/// 1+0+0+0+0，每个数字都 ≤ 9）。白名单必须比的是**整数**，不是字符。
fn rc21_allowed_help_ints() -> Array[Int64] {
  let out : Array[Int64] = []

  // —— (A) 实现常量：改常量 help 自动跟随，无需人工判断 ——
  //
  // 每一项的来源都是 `usage_text()` 里的一处 `.to_string()` 拼接：
  out.push(cli_days_max().to_int64()) // 「--days … 上限 N」「--days 必须 <= N」
  out.push(cli_days_min().to_int64()) // 「simulate 允许 N = 空结果」
  out.push(cli_days_default().to_int64()) // 「--days (默认 N)」与用例模板
  out.push(cli_total_cards_max()) // 「--days × --new-per-day 的乘积上限 N 张」
  out.push(cli_per_day_max().to_int64()) // 「--new-per-day / --review-limit 必须 <= N」
  out.push(cli_per_day_default().to_int64()) // 「--new-per-day (默认 N)」
  out.push(cli_review_limit_default().to_int64()) // 「--review-limit (默认 N)」
  out.push(cli_buckets_max().to_int64()) // 「--buckets (默认 10, 上限 N)」
  out.push(cli_buckets_default().to_int64()) // 同上
  out.push(cli_seed_default()) // 「--seed (默认 N)」
  out.push(cli_seed_bits().to_int64()) // 「N 位整数」
  out.push(cli_target_backlog_default().to_int64()) // 「--target-backlog (默认 N)」
  out.push(simulate_scan_limit()) // 「扫描量上限 N」
  out.push(simulate_work_limit()) // 「累计到期条数 <= N」
  out.push(advice_cost_limit()) // 「成本守卫 … <= N」

  // —— (B1) `[0.5, 0.99]` 与 `0.9` 的小数拆解 ——
  //
  // 为什么不算实现常量：文案里写的是 **小数字符串** `0.9` / `0.5` / `0.99`，
  // 而 `rc21_ints` 是按「连续数字串」切整数的，于是 `0.99` 会被读成 `0` 和 `99`
  // 两个整数、`0.5` 读成 `0` 和 `5`。这些「整数」只是**小数点把词切开了**的产物，
  // 不对应任何语义常量。
  //
  // 但**上下界本身是语义**（`cli_retention_min_percent` / `max_percent`），所以
  // 这里刻意由那两个常量算出来（`/10` 与 `%10`），而不是硬写 0/5/9：
  // 一旦有人把上界从 99 改成 95，`%10` 那项就从 9 变 5，白名单自动跟上。
  //
  // 复核时机：改 retention 语义区间时。改完后若 help 里出现新的「小数位数字」，
  // 这里会红，提醒你确认那个数字是从哪来的。
  out.push(cli_retention_min_percent().to_int64() / 10L) // `0.5` 的 0
  out.push(cli_retention_min_percent().to_int64() % 10L) // `0.5` 的 5
  out.push(cli_retention_max_percent().to_int64()) // `0.99` 的 99
  out.push(cli_retention_max_percent().to_int64() / 10L) // `0.99` 的 0
  out.push(cli_retention_max_percent().to_int64() % 10L) // `0.99` 的 9

  // —— (B2) 退出码 0 / 1 / 2 ——
  //
  // 为什么不算实现常量：这不是「某个可以调的数」，而是**进程契约的三值域**：
  // `0 成功 / 1 数据错误 / 2 用法错误`。它写在 `usage_text` 的最后一行，也写在
  // 每一次 `@sys.exit(...)` 里。它「变」不是调参，而是**破坏接口**——那时候
  // 不止这张白名单要改，全部调用方都要改。
  //
  // 复核时机：任何一次修改退出码语义（如引入第 3 个码）时。这条不会自动跟着变，
  // **必须**手工加一行并同步 API.md 的退出码表。
  out.push(0L) // exit 0 成功
  out.push(1L) // exit 1 数据错误
  out.push(2L) // exit 2 用法错误

  // —— (B3) 公式里的 `2` ——
  //
  // 为什么不算实现常量：`--new-per-day × --days² ÷ 2 的扫描量上限` 里的 `2`
  // 是「模拟器每天两趟全表扫描」这句话的**语法成分**（趟数），它是解释
  // `simulate_scan_limit()` 为什么那样算的**说明**，本身不是可调参数——
  // 真要改「每天扫几趟」，改的是模拟器循环，那时这句文案要重写，不是改个常量。
  //
  // 复核时机：`simulate` 的逐日循环结构变化时（例如从两趟并成一趟）。
  out.push(2L) // 「每天两趟全表扫描」

  out
}

///|
/// 白名单里全部数值的渲染串（用于「改了常量 help 必须跟着变」那条断言）。
fn rc21_constants_rendered() -> String {
  let sb = StringBuilder()
  for v in rc21_allowed_help_ints() {
    sb.write_string(v.to_string())
    sb.write_string(" ")
  }
  sb.to_string()
}

///|
/// 「一周 3650 万张」那个描述性数字的来源：其实 help 里没用到，删掉即可。
/// 这里保留函数是为了让白名单有据可查（见 usage_constants_wbtest）。
fn cli_noop_unused() -> Int32 {
  0
}

///|
/// `--days` 的量级守卫：负数非法；比照 `--buckets` 的上限思路，
/// 这里上限 `cli_days_max()`（simulate 是 O(days×卡片) 的模拟，天文天数 =
/// 天文运行时间与输出行数）。合法返回空串，非法返回错误消息。
fn days_range_error(days : Int32) -> String {
  if days < 0 {
    return "用法错误: --days 必须非负"
  }
  if days > cli_days_max() {
    return "用法错误: --days 必须 <= " +
      cli_days_max().to_string() +
      "（模拟成本与天数十万倍成正比），得到 \{days}"
  }
  ""
}

///|
/// `--days × --new-per-day` 的**乘积**守卫。
///
/// 三个单轴守卫各管一维（days ≤ 100000、new_per_day ≤ 100000、
/// review_limit ≤ 100000），但一次 `simulate` 的成本是两轴的乘积，两个"合格"
/// 的值乘起来可以进到天文量级：`--days 100000 --new-per-day 200` = 2000 万张卡，
/// 实测 60 s 无输出也不退出——不崩、不报错，只是看起来挂住，比崩溃更难诊断。
///
/// 上限 100000 张的依据是实测曲线（4 万张 22 s、10 万张 159 s）与被接受的
/// `advice --review-limit 500` 的 136 s（API.md §5.1）；边界值仍合法，比较用 `>`。
/// 乘积用 `Int64`：`100000 × 100000` 在 `Int32` 里会绕成负数，那样守卫反而放行。
/// 合法返回空串，非法返回错误消息。
fn total_cards_error(days : Int32, new_per_day : Int32) -> String {
  let cards = days.to_int64() * new_per_day.to_int64()
  if cards > cli_total_cards_max() {
    return "用法错误: --days × --new-per-day 必须 <= " +
      cli_total_cards_max().to_string() +
      " 张（每次模拟逐日逐卡推进，实测 10 万张约 159 s），得到 \{days} × \{new_per_day} = \{cards}"
  }
  ""
}

///|
/// 不超过 `x` 的最大整数平方根（`x >= 0`），纯整数二分。
///
/// 反算建议值要用到开方；用浮点 `sqrt` 会在边界上给出「再走一步就超界」的
/// 建议值（`sqrt(2.5e9)` 这类恰好落在整数边上的值尤其容易），而建议值必须
/// 代回去 **确实** 通过守卫。
fn int64_sqrt_floor(x : Int64) -> Int64 {
  if x <= 0L {
    return 0L
  }
  let mut lo = 0L
  let mut hi = x
  while lo < hi {
    let mid = lo + (hi - lo + 1L) / 2L
    // 用除法比较，避免 mid*mid 溢出。
    if mid <= x / mid {
      lo = mid
    } else {
      hi = mid - 1L
    }
  }
  lo
}

///|
/// `advice` 的成本上限（工作单元 = 探测次数 × 单次模拟）。
///
/// **单点来源**：`advice_cost_over` / `advice_cost_units` / 提示文案 / 百分比
/// 全部读这里，避免「判定用一套数、建议用另一套数」的漂移。
///
/// ## 为什么从 2.5e9 降到 3e8（第十九轮 RC-19-4）
///
/// 旧上限 2.5e9 的注释写着「上限档 ≈ 三十秒量级」，实测（native release、
/// 独立进程、`Stopwatch`）：
///
/// | 配置 | 工作单元 | 实测耗时 |
/// |---|---|---|
/// | `--days 12 --review-limit 200` | 3.4e7 | 0.42 s |
/// | `--days 24 --review-limit 200` | 1.9e8 | 1.27 s |
/// | `--days 48 --review-limit 200` | 1.1e9 | 4.37 s |
/// | `--days 48 --review-limit 400` | 2.0e9 | **21.6 s** |
/// | `--days 99 --review-limit 500` | 2.5e9（旧上限档） | **704 s（12 分钟）** |
///
/// 也就是说旧判据的单位换算整体差一个数量级：同一个数在 `simulate` 那条路径上
/// 是「几十秒」，在 advice 上（每次探测都重建整份模拟器、hi+2 次探测不一定提前
/// 命中、且 hi 越大约容易命中）是「十二分钟」。守卫允准的档位必须是自己实测
/// 能承受的档位，否则守卫生效性等于零。
///
/// ## 为什么是 3.4e8（第十九轮 RC-19-4，经 Lead 裁决回调一次）
///
/// 取值按**双向**约束定，不是拍脑袋：
///
/// **下界 = 默认档必须放行。** 不带参数的 `recall advice` 就是
/// `days = 90, review_limit = 200`（3.27e8 单元），这是文档与 README 里最常见的
/// 调用；中间一版把它收到 3e8 之后，默认调用直接 exit 2 并提示「把 --days 降到
/// 86」——把守卫做反了。所以上限必须 ≥ 3.27e8。
///
/// **上界 = 上限档的实测耗时必须有界。** 本机实测表（native release、独立进程、
/// `Stopwatch`；`docs/implementation.md` §14 同表）：
///
/// | 配置（`--review-limit 200`） | 工作单元 | 占上限 | 实测 |
/// |---|---|---|---|
/// | `--days  12` | 5.8e6 | 2% | 0.32 s |
/// | `--days  30` | 3.6e7 | 11% | 1.20 s |
/// | `--days  60` | 1.5e8 | 43% | 5.36 s |
/// | `--days  90`（**默认档**） | 3.27e8 | 96% | **16.0 s** |
/// | `--days  95` | 3.65e8 | — | exit 2（107% → 越界） |
///
/// 3.4e8 = 默认档 3.27e8 再留 ~4% 余量：默认档刚好在界内且是线性的最慢一档
/// （16 s），越界那一格（95 天）立刻被拒，不会出现「越界一点点却要跑一分钟」的
/// 灰区。旧 2.5e9 的时间见上一节（`--days 99 --review-limit 500` = 704 s）。
///
/// `advice_cost_ceiling_wbtest.mbt` 同时锁住了这两侧：默认档必须 `cost_error`
/// 为空、上限档实测必须 ≤ 40 s（本机 16 s 留 2 倍机器余量），任何一侧被下一轮
/// 改动撞破都会红。
///
/// 与 `simulate_scan_limit()`（2.5e8）的关系：advice 的一次探测就是一次
/// `simulate_with_budget`，所以上限必须 ≥ 单次扫描上限，否则会出现
/// 「同样规模 simulate 放行、advice 拒绝」的新倒挂。3.4e8 > 2.5e8 满足此约束。
fn advice_cost_limit() -> Int64 {
  340000000L
}

///|
/// `advice` 的成本是否超界（纯判定，供 `advice_cost_error` 与反算建议共用）。
fn advice_cost_over(days : Int32, review_limit : Int32) -> Bool {
  let limit = advice_cost_limit()
  let hi = if review_limit > 0 { review_limit } else { 500 }
  let hi64 = hi.to_int64()
  let d = days.to_int64()
  // `days` / `hi` 已被单轴守卫限到 <= 100000，`per_probe <= 1e15`，不会溢出。
  let per_probe = d * d * hi64
  per_probe > limit / (hi64 + 2L)
}

///|
/// `advice` 的成本（探测次数 × 单次模拟成本 = `(hi+2) × days² × hi`），
/// **饱和**到 Int64 上界。
///
/// `days` / `hi` 已被单轴守卫限到 `<= 1e5`，但 `1e5² × 1e5 × 1e5 = 1e20` 会
/// 超出 Int64，所以在乘之前就按除法预检并饱和。调用方用
/// `cost == Int64.MAX` 判「已饱和」。
fn advice_cost_units(days : Int32, review_limit : Int32) -> Int64 {
  let hi = if review_limit > 0 { review_limit } else { 500 }
  let hi64 = hi.to_int64()
  let d = days.to_int64()
  let per_probe = d * d * hi64
  let probes = hi64 + 2L
  let max : Int64 = 9223372036854775807L
  if per_probe > max / probes {
    max
  } else {
    per_probe * probes
  }
}

///|
/// 成本占上限的**整数百分比**（用于在建议里标出「这一档有多慢」）。
///
/// 先除以 1% 的单位再算，避免成本接近上限时 `cost * 100` 再溢出；
/// 饱和值直接按 100% 以上处理（`cost` 已达 `Int64.MAX` 说明远超上限）。
fn advice_cost_percent(days : Int32, review_limit : Int32) -> Int64 {
  let limit = advice_cost_limit()
  let cost = advice_cost_units(days, review_limit)
  if cost > 9223372036854775807L / 100L {
    return 100L
  }
  let pct = cost / (limit / 100L)
  if pct > 100L {
    100L
  } else {
    pct
  }
}

///|
/// 超界时给出**按当前另一轴反算的可行值**（R-7 同族：报错必须给能执行的下一步）。
///
/// 两侧都反算完必须**代回判定**（`advice_cost_over`）确认通过才写进建议——
/// 「建议一个也会被拒的值」是这条修复最容易犯的错，回归用例把这条钉住了。
///
/// - 固定 `--review-limit`，`--days` 的上界：`floor(sqrt(limit / ((hi+2)·hi)))`；
/// - 固定 `--days`，`--review-limit` 的上界：解 `h² + 2h <= limit / days²`，
///   即 `floor(sqrt(q+1)) - 1`（`q = limit / days²`）；
/// - `--review-limit 0`（不限）不反算 `review-limit`：把它改成具体值就改掉了
///   「不限」语义，此时如实说只能减 `--days`。
///
/// ## 为什么还要给「快速档」（第十二轮审计，P3）
///
/// 反算出来的上界值**就是成本上限本身**，也就是最慢的一档：照
/// `--days 5000 --review-limit 200` 的建议改成 `--days 248` 代回真跑，
/// 实测 **245.96 s**（本机 release）。一个让人等四分钟的建议比不给建议更糟。
/// 所以每条建议后面标出「上限档 + 成本占比」，并另给一条**同一公式、上限压到
/// 1/8** 的快速档（同样代回判定后才写出来）。两侧的快速档都只是「同一根轴上
/// 再收一档」，不改变 `--review-limit 0` 的「不限」语义。
fn advice_cost_hint(days : Int32, review_limit : Int32) -> String {
  let limit = advice_cost_limit()
  let hi = if review_limit > 0 { review_limit } else { 500 }
  let hi64 = hi.to_int64()
  let d = days.to_int64()
  let denom = (hi64 + 2L) * hi64
  let days_max = int64_sqrt_floor(limit / denom)
  let q = limit / (d * d)
  let review_max = int64_sqrt_floor(q + 1L) - 1L
  // 快速档：同一条成本公式，上限压到 1/8（≈ 三十秒量级而不是分钟量级）。
  let fast_limit = limit / 8L
  let days_fast = int64_sqrt_floor(fast_limit / denom)
  let qf = fast_limit / (d * d)
  let review_fast = int64_sqrt_floor(qf + 1L) - 1L
  let parts : Array[String] = []
  if days_max >= 1L && !advice_cost_over(days_max.to_int(), review_limit) {
    let keep = if review_limit == 0 {
      "保持 --review-limit 0（不限）时"
    } else {
      "保持 --review-limit \{review_limit} 时"
    }
    parts.push(
      keep +
      "把 --days 降到 \{days_max} 以内（上限档：成本约 \{advice_cost_percent(days_max.to_int(), review_limit)}% 上限，是本守卫允准的最慢的一档）",
    )
  }
  if review_limit > 0 &&
    review_max >= 1L &&
    !advice_cost_over(days, review_max.to_int()) {
    parts.push(
      "保持 --days \{days} 时把 --review-limit 降到 \{review_max} 以内（上限档：成本约 \{advice_cost_percent(days, review_max.to_int())}% 上限）",
    )
  }
  let body = if parts.length() == 0 {
    "--days 与 --review-limit 都需调小（任一轴单独下调都已超界）"
  } else {
    parts.join("；或")
  }
  let zero_note = if review_limit == 0 {
    "；0 表示不限，搜索上界固定为 500，要保留「不限」语义只能减 --days"
  } else {
    ""
  }
  // 快速档：两条都代回判定；只有真的更快（严格小于上限档）才写出来。
  let fast : Array[String] = []
  if days_fast >= 1L &&
    days_fast < days_max &&
    !advice_cost_over(days_fast.to_int(), review_limit) {
    fast.push("--days \{days_fast}（--review-limit 不变）")
  }
  if review_limit > 0 &&
    review_fast >= 1L &&
    review_fast < review_max &&
    !advice_cost_over(days, review_fast.to_int()) {
    fast.push("--review-limit \{review_fast}（--days 不变）")
  }
  let fast_note = if fast.length() == 0 {
    ""
  } else {
    "\n  更快的一档: " +
    fast.join("；或") +
    "——成本约为上限的 1/8"
  }
  "\n  建议: " + body + zero_note + fast_note
}

///|
/// `advice` 的**成本**守卫：探测次数 × 单次模拟成本。
///
/// `load_advice` 从 `hi = review_limit`（0 = 不限时取固定 500）向下逐张探测
/// 直到达标，最坏 `hi + 2` 次探测（`f(0)`、`f(hi)`、`hi-1` … `f(1)`），每次
/// 都是一整段 `O(days² × n)` 的完整模拟。所以成本的主项是
///
///     probes(hi + 2) × days² × hi
///
/// 三个单轴守卫一个也拦不住它：`--days 5000 --review-limit 200` 两轴都在上限
/// 内，真值 `202 × 5000² × 200 = 1.01e12`，实测 90 s 零字节输出、不退出
/// （与 `simulate` 的 `total_cards_error` 同族：不崩、不报错，只是看起来挂住）。
///
/// 上限 `2.5e9` 的依据（本机实测 + API.md §5.1 已被接受的成本口径）：
///   - 默认档 `--days 90 --review-limit 200` = `202 × 8100 × 200 = 3.27e8`
///     → 实测 **31.8 s**；
///   - `--days 90 --review-limit 500` = `2.03e9` → **136 s**，API.md §5.1 明文
///     把「秒级到两分钟的等待」定为可接受代价，所以这条基线必须放行；
///   - 阈值 `2.5e9` 比该基线高 23%（按「探测次数取上界」的保守模型约 240 s，
///     实际通常 150 s 上下），而 `--days 5000 --review-limit 200` 的 `1.01e12`
///     高 400 倍，被干净拦住。
///
/// 边界值本身合法（`> 2.5e9` 才拒）；`--review-limit 0` 与 `--review-limit 500`
/// 同形（`hi` 都是 500），0 的「不限」语义不变（R-7 的文案锁定不受影响）。
/// 乘积用 `Int64`：`100000²` 在 `Int32` 里就绕了；报错路径上再做饱和，
/// 因为 `1e5² × 1e5 × 1e5` 会超出 `Int64`。合法返回空串，非法返回错误消息
/// （消息末尾附反算出的可行值，见 `advice_cost_hint`）。
fn advice_cost_error(days : Int32, review_limit : Int32) -> String {
  if !advice_cost_over(days, review_limit) {
    return ""
  }
  let hi = if review_limit > 0 { review_limit } else { 500 }
  let probes = hi.to_int64() + 2L
  let max : Int64 = 9223372036854775807L
  // 成本与饱和判定集中在 `advice_cost_units` 一处（与建议里的百分比同源）。
  let cost = advice_cost_units(days, review_limit)
  let suffix = if cost == max { "（已到 Int64 饱和值）" } else { "" }
  "用法错误: advice 的总成本（探测次数 × 单次模拟 = 探测上界 × --days² × --review-limit）必须 <= \{advice_cost_limit()}，得到 \{probes} × \{days}² × \{hi} = \{cost}\{suffix}（--days \{days}，--review-limit \{review_limit}）" +
  advice_cost_hint(days, review_limit)
}

///|
/// `simulate` 的**扫描量**上限（工作单元，见 `simulate_scan_units`）。
///
/// 取值依据（本机实测，`--review-limit 200`、native 构建，见
/// `audit/2026-11-13/recall/probe/simulate-cost*.log`）：
///
/// | 配置 | 卡数 | 扫描量 | 实测耗时 |
/// |---|---|---|---|
/// | `--days 90 --new-per-day 20` | 1 800 | 8.0e4 | 0.4 s |
/// | `--days 2000 --new-per-day 20` | 4 万 | 4.0e7 | 10.5 s |
/// | `--days 20000 --new-per-day 1` | 2 万 | 2.0e8 | 6.4 s |
/// | `--days 5000 --new-per-day 20` | 10 万 | 2.5e8 | 221 s |
/// | `--days 100000 --new-per-day 1` | 10 万 | 5.0e9 | **300 s 零输出、不退出** |
///
/// 边界取 `2.5e8`：正好是被接受过的「10 万张」那档（旧守卫的注释写着
/// 「实测 10 万张约 159 s」，与上表 221 s 同量级），比较用 `>`（边界值合法）。
fn simulate_scan_limit() -> Int64 {
  250000000L
}

///|
/// 一次 `simulate` 的**扫描量**（工作单元）。
///
/// `simulate_with` 每天做两趟全表扫描（找 due、统计 backlog），于是
///
///     Σ_{d<days} states(d) = new_per_day · days · (days−1) / 2
///
/// （第 0 天没有到期卡，所以是前缀和 `0 + n + 2n + … + (d−1)n`；常见的
/// `n·days²/2` 只是它的上界近似，差 `n·days/2`——RC-22-3 修的就是把近似
/// 当判据写在提示里的那份文案。）
///
/// 与卡数 `days × new_per_day` 是两个形状：卡数相同的配置，扫描量可以差
/// 上万倍（`--days 1 --new-per-day 100000` 是 0，`--days 100000
/// --new-per-day 1` 是 5.0e9）。旧守卫只卡了卡数，所以后者合法却挂住。
///
/// 全程 `Int64`：`days² × new_per_day` 在 `Int32` 里第二个轴就绕了
/// （`100000 × 100000` 溢出成负数，守卫反而放行）。`days <= 100000`
/// 与 `new_per_day <= 100000` 已由单轴守卫保证，最大值 5e14 不溢出。
fn simulate_scan_units(days : Int32, new_per_day : Int32) -> Int64 {
  if days <= 0 || new_per_day <= 0 {
    return 0L
  }
  let d = days.to_int64()
  let n = new_per_day.to_int64()
  n * d * (d - 1L) / 2L
}

///|
/// 固定 `--new-per-day` 时 `--days` 的可行上界（`n == 0` 返回 0 = 无上界）。
///
/// 解 `n·d·(d-1)/2 <= limit`，即 `d(d-1) <= q = 2·limit/n`：
/// `d = floor((1 + floor(sqrt(1+4q))) / 2)`，再**代回判定**收紧/放宽
/// （R-7 同族：建议一个也会被拒的值是这个仓库最容易犯的错）。
/// 用纯整数开方 `int64_sqrt_floor`，不用浮点 `sqrt`——后者在整数边界上
/// 会给出「再走一步就超界」的建议值。
fn suggested_days_upper_bound(new_per_day : Int32) -> Int64 {
  if new_per_day <= 0 {
    return 0L
  }
  let limit = simulate_scan_limit()
  let n = new_per_day.to_int64()
  let q = 2L * limit / n
  let s = int64_sqrt_floor(1L + 4L * q)
  let mut d = (1L + s) / 2L
  while d > 0L && simulate_scan_units(d.to_int(), new_per_day) > limit {
    d = d - 1L
  }
  while simulate_scan_units((d + 1L).to_int(), new_per_day) <= limit {
    d = d + 1L
  }
  d
}

///|
/// `simulate` 的**扫描量守卫**（2026-11-13 审计 D1：旧守卫漏了 `--days` 的
/// 平方贡献）。合法返回空串，非法返回带反算建议的错误消息。
fn simulate_scan_error(days : Int32, new_per_day : Int32) -> String {
  let limit = simulate_scan_limit()
  let units = simulate_scan_units(days, new_per_day)
  if units <= limit {
    return ""
  }
  // 文案必须与判据**同一算式**（第二十二轮 RC-22-3）。
  //
  // 判据是 `n·d·(d-1)/2`——模拟器第 0 天没有任何到期卡，所以扫描量是
  // 前缀和 `0 + n + 2n + … + (d-1)n`。旧文案把它写成 `n·d² ÷ 2`，在
  // 5000/20 上恰好对上（差值 n·d/2 被整除吞掉），在 8000/12 上差 48000，
  // 于是「照提示核对」永远算不出印出来的数。一处写法、两套语义，读者
  // 只能得出「这道守卫在瞎判」的结论。
  let msg = "用法错误: simulate 的扫描量（--new-per-day × (--days − 1) × --days ÷ 2，第 0 天没有到期卡，逐日扫描量从 0 起累加）必须 <= \{limit}，得到 \{new_per_day} × (\{days} − 1) × \{days} ÷ 2 = \{units}（--days \{days}，--new-per-day \{new_per_day}）"
  let bound = suggested_days_upper_bound(new_per_day)
  if bound < 1L {
    msg +
    "\n  建议: --new-per-day \{new_per_day} 时无论 --days 取多少都超界，请先调小 --new-per-day"
  } else {
    msg +
    "\n  建议: 保持 --new-per-day \{new_per_day} 时把 --days 降到 \{bound} 以内（扫描量与 --days 的平方成正比，调 --days 才是最有效的一侧）"
  }
}

///|
/// `advice` 的探测被运行时工作量预算中止时的错误消息
/// （第十二轮审计 P2：`advice` 的每一次探测就是一次 `simulate`，
/// 必须与 `simulate` 的第四道守卫用同一个判据，而不是另写一套计数器）。
///
/// 两条建议都**可执行**，论证与 `simulate_budget_error` 逐字同源：
///   - `--days` 降到中止那天之前：第 `abort.sim.day` 天之前的累计量必然
///     ≤ 预算（预算是那一天才超的）；
///   - `--review-limit 0`（不限）：积压不再增长时成本回归线性。
///
/// 与 `simulate_budget_error` 的差别只在措辞：这里被中止的是**搜索中的
/// 一次探测**，所以必须报出「探测到多少张新卡时中止」——用户传的是
/// `--days` / `--review-limit`，`new_per_day` 是搜索量，不能让他自己去找。
fn advice_budget_error(
  abort : @lib.AdviceAbort,
  days : Int32,
  review_limit : Int32,
) -> String {
  let head = "用法错误: advice 的探测被运行时工作量预算中止（累计到期条数上限 \{abort.sim.limit}，判据与墙钟无关）：探测 --new-per-day \{abort.new_per_day}（--days \{days}、--review-limit \{review_limit}）时，第 \{abort.sim.day + 1} 天已累计 \{abort.sim.work} 条，当天到期 \{abort.sim.due_cards} 张、积压 \{abort.sim.backlog} 张——这个窗口内的积压已无法被 --review-limit 消化，继续探测只会更慢"
  if abort.sim.day >= 1 {
    head +
    "\n  建议: 把 --days 降到 \{abort.sim.day} 以内（第 \{abort.sim.day} 天之前的累计量在预算内）；或把 --review-limit 0（不限）——积压不再增长时成本回归线性"
  } else {
    head +
    "\n  建议: 第 1 天就超预算，先把 --review-limit 调小一档再试，或把 --review-limit 0（不限）"
  }
}

///|
/// `simulate` 的**运行时工作预算**（2026-11-13 追加轮）。
///
/// 前三道守卫（单轴 / 卡数乘积 / 扫描量）都是「启动时按三个参数算一个数」，
/// 它们算不出**积压**——积压是运行时涌现的，由调度器给的间隔分布与三个参数
/// 交互决定。实测（native release，`--days 2000 --new-per-day 20`，只改
/// `--review-limit`；`probe/LEAD-COST-SURFACE.log`、`probe/grid-release.log`）：
///
/// | review_limit | 扫描量 | 耗时 | 最终积压 |
/// |---|---|---|---|
/// | 20 | 4.0e7 | 9.2 s | 39 844 |
/// | 50 | 4.0e7 | 7.0 s | 39 275 |
/// | 200 | 4.0e7 | 3.1 s | 22 451 |
/// | 500 | 4.0e7 | 0.3 s | 0 |
/// | 2000 | 4.0e7 | 0.3 s | 0 |
///
/// 扫描量完全相同、耗时差 30 倍 ⇒ 「`days × review_limit`」和「扫描量」都不是
/// 主导项，**积压能不能被 `--review-limit` 消化**才是。而积压在启动时不可计算，
/// 所以判据只能放在运行时：累计「当天到期条数」（= 当天要排序/处理的队列长度）。
/// 该量与实测耗时近似线性（release 约 1e6–5e6 条/秒，debug 约 8e5），
/// 且判定点与墙钟无关（同参数必在同一天、同一积压处中止）。
///
/// 阈值 `6e7` 的取法：
///   - **必须放行**：文档里所有 `simulate` 配置 + 上一轮的建议值
///     （`--days 22361 --new-per-day 1`）累计量最大 4.6e5 —— 130 倍余量；
///     顺带放行 8 s 级的 `--days 2000 --new-per-day 20 --review-limit 20`（4.0e7）。
///   - **必须拦下**：实测 ≥120 s 的那档累计量 ≥1e8（`--days 5000
///     --new-per-day 20 --review-limit 200` 是 1.75e8 / release 52.8 s /
///     debug 221 s），在 6e7 处中止 ⇒ 实测中止时间 release ~15 s、debug ~70 s，
///     两侧都 < 120 s。
///   - 没有可判定的启动时代理量能分开这两侧（见 `API.md` §5.1 的实测表），
///     所以这里是**运行时**判据，不是「按公式拒绝」的假守卫。
fn simulate_work_limit() -> Int64 {
  60000000L
}

///|
/// 撞上运行时预算时的错误消息（纯函数，供 `cmd_simulate` 与回归用例共用）。
///
/// 两条建议都必须**可执行**：
///   - `--days` 降到 `abort.day` 以内：第 `abort.day` 天之前的累计量必然 ≤ 预算
///     （预算是那一天才超的），所以这条是**可证的**，回归用例做了双向验证
///     （`simulate_budget_wbtest.mbt`：d 通过、d+1 在同一位置中止）；
///   - `--review-limit 0`（不限）：积压不增长时每天只处理当天到期的卡，
///     成本回归线性（实测 `--days 5000 --new-per-day 20 --review-limit 0`
///     累计 1.3e6 条 / release 1.2 s）。
fn simulate_budget_error(
  abort : @lib.SimAbort,
  days : Int32,
  new_per_day : Int32,
  review_limit : Int32,
) -> String {
  let head = "用法错误: simulate 的运行时工作量超过预算（累计到期条数上限 \{abort.limit}，判据与墙钟无关）：第 \{abort.day + 1} 天已累计 \{abort.work} 条，当天到期 \{abort.due_cards} 张、积压 \{abort.backlog} 张，--review-limit \{review_limit} 消化不了 —— 积压越堆越大，每天要在更长的队列上排序/扫描"
  if abort.day >= 1 {
    head +
    "\n  建议: 把 --days 降到 \{abort.day} 以内（第 \{abort.day} 天之前的累计量在预算内，实测该配置 exit 0）；或把 --review-limit 0（不限）——积压不再增长时成本回归线性"
  } else {
    head +
    "\n  建议: 第 1 天就超预算，先把 --new-per-day（当前 \{new_per_day} 张/天）降下来，或把 --review-limit 0（不限）再试"
  }
}

///|
/// replay 的 `--anki` 与 `--json` 同给时，`--json` 分支永远走不到
/// （anki 在前并 return）。不改变「按 --anki 输出」的优先级，
/// 但补一行提示让用户知道 --json 被忽略了。
fn replay_conflict_hint(has_anki : Bool, has_json : Bool) -> String {
  if has_anki && has_json {
    return "提示: --anki 与 --json 同时给出，按 --anki 输出（--json 被忽略）"
  }
  ""
}

// ---------------------------------------------------------------------------
// 日志读取
// ---------------------------------------------------------------------------

///|
/// 读文本文件，失败返回 None（不抛）。
fn read_text(path : String) -> String? {
  let r = Some(@fs.read_file_to_string(path)) catch { _ => None }
  r
}

///|
/// 加载并解析日志。任何失败都打印原因并返回 None（调用方转成退出码 1）。
fn load_log(path : String) -> @lib.ReviewLog? {
  match read_text(path) {
    None => {
      fatal_diag("数据错误: 无法读取文件 " + path)
      None
    }
    Some(text) => {
      let parsed = Some(@lib.ReviewLog::from_jsonl(text)) catch {
        @lib.BadLine(ln, why) => {
          fatal_diag(
            "数据错误: 第 " +
            ln.to_string() +
            " 行解析失败 — " +
            why,
          )
          None
        }
        @lib.BadTimestamp(ln, raw) => {
          fatal_diag(
            "数据错误: 第 " +
            ln.to_string() +
            " 行时间戳非法 — " +
            raw,
          )
          None
        }
        _ => {
          fatal_diag("数据错误: JSONL 解析失败")
          None
        }
      }
      match parsed {
        None => None
        Some(result) =>
          match result {
            Ok(log) => Some(log)
            // Err 分支必须打印原因：core 的 from_jsonl 把错误包在 Result 里，
            // 不 raise 也不打印，静默返回 None 会让用户只看到退出码 1。
            Err(@lib.BadLine(ln, why)) => {
              fatal_diag(
                "数据错误: 第 " +
                ln.to_string() +
                " 行解析失败 — " +
                why,
              )
              None
            }
            Err(@lib.BadTimestamp(ln, raw)) => {
              fatal_diag(
                "数据错误: 第 " +
                ln.to_string() +
                " 行时间戳非法 — " +
                raw,
              )
              None
            }
          }
      }
    }
  }
}

// ---------------------------------------------------------------------------
// 子命令：replay
// ---------------------------------------------------------------------------

///|
/// **同刻事件**告警（第二十轮 RC-20-3 追加，Lead 裁决）。
///
/// 同一 card 出现 ≥2 条 `reviewed_at` 相等的事件时，它们的重放先后**由文件行序
/// 决定**（缺 `elapsed_days` 的按下一条回推的间隔会因此不同），换个行序可能得出
/// 不同摘要。这条边界此前只写在 `API.md` 的确定性条款里，而 `replay --json` 的
/// 使用者不会去读 API.md —— 他看的是 stdout 与 stderr。
///
/// 所以这里把三件事一次给到用户可见面：
///   1. stderr 诊断（每张卡一条，按 card_id 升序）；
///   2. `--json` 里的机读字段 `same_timestamp_groups`（有同刻才写，无则不写键）；
///   3. 人读表格**不变**（stdout 数据段一个字节都不动）。
///
/// 判据「同刻」= 同一 card 内相邻两条（稳定排序后）时间戳相等，与 `by_card`
/// 的分组一致，也就是重放时真正互相影响的那一组。
fn rc20_json_tail(groups : Int32) -> String {
  if groups <= 0 {
    ""
  } else {
    ",\"same_timestamp_groups\":" + groups.to_string()
  }
}

///|
fn rc20_same_ts_warning(card_id : String, ties : Int32) -> String {
  "警告: 卡片 " +
  card_id +
  " 有 " +
  ties.to_string() +
  " 条同刻事件——其先后按文件行序决定，换序可能改变摘要（--json 的 same_timestamp_groups 会标出这类卡片）"
}

///|
/// 按 card_id 升序列出每张「有同刻事件」的卡片及其同刻组内的最大并列条数。
/// 纯函数，供 `cmd_replay` 与回归用例共用。
fn rc20_same_ts_messages(log : @lib.ReviewLog) -> Array[String] {
  let grouped = log.by_card()
  let ids : Array[String] = []
  for cid in grouped.keys() {
    ids.push(cid)
  }
  ids.sort_by(fn(a, b) { a.lexical_compare(b) })
  let out : Array[String] = []
  for cid in ids {
    let events = match grouped.get(cid) {
      Some(v) => v
      None => []
    }
    // 统计「并列条数」的最大值：同一时刻出现 n 条就报 n。
    let mut i = 0
    let mut worst = 0
    while i < events.length() {
      let mut j = i + 1
      while j < events.length() &&
            events[j].reviewed_at == events[i].reviewed_at {
        j = j + 1
      }
      let run = j - i
      if run > worst {
        worst = run
      }
      i = j
    }
    if worst >= 2 {
      out.push(rc20_same_ts_warning(cid, worst))
    }
  }
  out
}

///|
/// RC-32：`curve` 的同刻提示——同卡同刻事件的**文件行序**会改变哪些事件计入样本。
///
/// `retention_curve` 的样本来自 `review_interval(ev, prev)`：
///   - 同卡**首条** `elapsed_days == 0` 没有前驱 ⇒ 不计入；
///   - 紧随其后的同刻事件 `elapsed_days == 0` 有前驱 ⇒ 计入零间隔桶。
///
/// 于是同一份内容、只把两条同刻事件在文件里换个顺序，「哪一条的 grade 被计入」
/// 就变了。实测（`cmd/recall/curve_order_sensitivity_wbtest.mbt` 锁定）：
///
///   ```
///   Again 在前 -> 零间隔桶 100.00%，探针判词「曲线单调不增，符合遗忘规律」
///   Good  在前 -> 零间隔桶   0.00%，探针判词「曲线出现回升」
///   ```
///
/// 保持率与**单调性判词**整个翻转，而 `curve` 原本一个字都不说。所以只要日志
/// 里有同刻组，就在 stderr 给一条诊断（stdout 的表格一个字节不动）。
fn rc32_curve_order_hints(log : @lib.ReviewLog) -> Array[String] {
  let groups = rc20_same_ts_messages(log)
  if groups.length() == 0 {
    return []
  }
  [
    "提示: " +
    groups.length().to_string() +
    " 张卡有同刻事件——同卡、同一秒的多条事件由文件行序决定先后，换序会改变「哪一条计入样本」（同卡首条零间隔没有前驱、不计入；同刻重复的零间隔有前驱、计入），因此本曲线的保持率与单调性判词可能随行序改变。口径见 API.md §6。",
  ]
}

///|
fn cmd_replay(args : Args) -> Int32 {
  let path = args.get("log", "")
  if path.length() == 0 {
    fatal_diag("用法错误: replay 需要 --log FILE")
    return 2
  }
  let sched_name = args.get("scheduler", "fsrs")
  if !@lib.scheduler_name_valid(sched_name) {
    fatal_diag(
      "用法错误: 未知调度器 " +
      sched_name +
      "（可选 sm2 / fsrs / leitner）",
    )
    return 2
  }
  let log = match load_log(path) {
    Some(v) => v
    None => return 1
  }
  let s = @lib.AnyScheduler::by_name(sched_name)
  let res = @lib.replay(log, s)
  let conflict = replay_conflict_hint(args.flag("anki"), args.flag("json"))
  if conflict.length() > 0 {
    diag(conflict)
  }
  // 同刻事件告警：只走 stderr，数据出口（表格 / JSON / TSV）一个字节都不动。
  for msg in rc20_same_ts_messages(log) {
    diag(msg)
  }
  if args.flag("anki") {
    // Anki 文本导入格式（TSV）：File > Import 直接可用
    let states : Array[@lib.CardState] = []
    let ids : Array[String] = []
    for cid in res.final_states.keys() {
      ids.push(cid)
    }
    ids.sort_by(fn(a, b) { a.lexical_compare(b) })
    for cid in ids {
      match res.final_states.get(cid) {
        Some(st) => states.push(st)
        None => ()
      }
    }
    emit(@lib.export_anki_tsv(states, s.name()))
    return 0
  }
  if args.flag("json") {
    let ids : Array[String] = []
    for cid in res.final_states.keys() {
      ids.push(cid)
    }
    ids.sort_by(fn(a, b) { a.lexical_compare(b) })
    let sb = StringBuilder()
    sb.write_string("{\"scheduler\":\"")
    sb.write_string(s.name())
    sb.write_string("\",\"cards\":")
    sb.write_string(res.final_states.length().to_string())
    sb.write_string(",\"total_reviews\":")
    sb.write_string(res.total_reviews.to_string())
    sb.write_string(",\"total_lapses\":")
    sb.write_string(res.total_lapses.to_string())
    sb.write_string(",\"interval_error_days\":")
    sb.write_string(fmt_json_number(res.interval_error_days, 4))
    sb.write_string(",\"signed_interval_error_days\":")
    sb.write_string(fmt_json_number(res.signed_interval_error_days, 4))
    sb.write_string(",\"late_review_ratio\":")
    sb.write_string(fmt_json_number(res.late_review_ratio, 4))
    // 有同刻事件才写这个键（无则保持第十九轮的 JSON 形状，老消费者不受影响）。
    sb.write_string(rc20_json_tail(res.same_timestamp_groups))
    sb.write_string(",\"final_intervals\":{")
    let mut first = true
    for cid in ids {
      let iv = match res.final_states.get(cid) {
        Some(st) => st.interval_days
        None => 0.0
      }
      if !first {
        sb.write_string(",")
      }
      first = false
      // R2 修复：card_id 直接拼接会产生非法 JSON —— id 含引号（a"b）时
      // 输出 {"a"b":1.00}。用 core 的 Json::string 做正确转义，它产出的
      // 字符串自带引号，直接作为键写入。
      sb.write_string(Json::string(cid).stringify())
      sb.write_string(":")
      sb.write_string(fmt_json_number(iv, 2))
    }
    sb.write_string("}}")
    emit(sb.to_string())
  } else {
    emit("调度器: " + s.name())
    emit("日志:   " + path + " (" + log.length().to_string() + " 个事件)")
    emit("卡片:   " + res.final_states.length().to_string() + " 张")
    emit("复习:   " + res.total_reviews.to_string() + " 次")
    emit("遗忘:   " + res.total_lapses.to_string() + " 次")
    emit(
      "平均间隔偏差: " + fmt_float(res.interval_error_days, 2) + " 天",
    )
    // 第十九轮 RC-19-2：绝对值偏差看不出方向，补两行（逾期为正 / 提前为负）。
    emit(
      "带符号偏差:   " +
      fmt_float(res.signed_interval_error_days, 2) +
      " 天（逾期为正 / 提前为负）",
    )
    emit("逾期复习占比: " + fmt_pct(res.late_review_ratio))
    emit("")
    emit(
      pad_right("卡片", 12) +
      pad_left("间隔(天)", 12) +
      pad_left("稳定性", 12) +
      pad_left(
        if sched_name == "sm2" {
          "EF"
        } else if sched_name == "leitner" {
          "盒号"
        } else {
          "难度"
        },
        9,
      ) +
      pad_left("复习", 7) +
      pad_left("遗忘", 7) +
      "  阶段",
    )
    emit(hr(72))
    let ids : Array[String] = []
    for cid in res.final_states.keys() {
      ids.push(cid)
    }
    ids.sort_by(fn(a, b) { a.lexical_compare(b) })
    for cid in ids {
      let st = match res.final_states.get(cid) {
        Some(v) => v
        None => continue
      }
      emit(
        pad_right(cid, 12) +
        pad_left(fmt_float(st.interval_days, 2), 12) +
        pad_left(fmt_float(st.stability, 2), 12) +
        pad_left(fmt_float(st.difficulty, 2), 9) +
        pad_left(st.reps.to_string(), 7) +
        pad_left(st.lapses.to_string(), 7) +
        "  " +
        st.phase.label(),
      )
    }
  }
  0
}

// ---------------------------------------------------------------------------
// 子命令：compare
// ---------------------------------------------------------------------------

///|
fn cmd_compare(args : Args) -> Int32 {
  let path = args.get("log", "")
  if path.length() == 0 {
    fatal_diag("用法错误: compare 需要 --log FILE")
    return 2
  }
  let a_name = args.get("a", "sm2")
  let b_name = args.get("b", "fsrs")
  if !@lib.scheduler_name_valid(a_name) {
    fatal_diag("用法错误: 未知调度器 --a " + a_name)
    return 2
  }
  if !@lib.scheduler_name_valid(b_name) {
    fatal_diag("用法错误: 未知调度器 --b " + b_name)
    return 2
  }
  let log = match load_log(path) {
    Some(v) => v
    None => return 1
  }
  let a = @lib.AnyScheduler::by_name(a_name)
  let b = @lib.AnyScheduler::by_name(b_name)
  let c = @lib.compare(log, a, b)
  emit("对比: " + c.a_name + "  vs  " + c.b_name)
  emit(
    "日志: " +
    path +
    "  (" +
    log.length().to_string() +
    " 事件 / " +
    c.per_card.length().to_string() +
    " 卡片)",
  )
  emit("")
  emit(
    pad_right("指标", 22) +
    " " +
    pad_left(c.a_name, 14) +
    " " +
    pad_left(c.b_name, 14) +
    " " +
    pad_left("差值", 14),
  )
  emit(hr(68))
  emit(
    pad_right("最终间隔总和(天)", 22) +
    " " +
    pad_left(fmt_float(c.a_total_interval, 1), 14) +
    " " +
    pad_left(fmt_float(c.b_total_interval, 1), 14) +
    " " +
    pad_left(fmt_float(c.b_total_interval - c.a_total_interval, 1), 14),
  )
  emit(
    pad_right("遗忘次数", 22) +
    " " +
    pad_left(c.a_lapses.to_string(), 14) +
    " " +
    pad_left(c.b_lapses.to_string(), 14) +
    " " +
    pad_left((c.b_lapses - c.a_lapses).to_string(), 14),
  )
  let n = c.per_card.length()
  let a_avg = if n == 0 { 0.0 } else { c.a_total_interval / n.to_double() }
  let b_avg = if n == 0 { 0.0 } else { c.b_total_interval / n.to_double() }
  emit(
    pad_right("平均间隔(天)", 22) +
    " " +
    pad_left(fmt_float(a_avg, 1), 14) +
    " " +
    pad_left(fmt_float(b_avg, 1), 14) +
    " " +
    pad_left(fmt_float(b_avg - a_avg, 1), 14),
  )
  // 「触及间隔上限」的卡数：这是判断指标是否可比的**前提**。
  // interval_days 一旦顶到 max_interval_days()（100 年），说明该算法认为
  // 这张卡 100 年后才需要复习 —— 在真实场景里等价于「永远不再复习」。
  // 这类卡会把 total_interval 拉到失真的量级，导致「间隔总和越大越好」的
  // 直觉彻底失效（SM-2 就常常这样失控，而 FSRS 不会）。
  let cap = @lib.max_interval_days()
  let mut a_at_cap = 0
  let mut b_at_cap = 0
  for row in c.per_card {
    if row.1 >= cap {
      a_at_cap = a_at_cap + 1
    }
    if row.2 >= cap {
      b_at_cap = b_at_cap + 1
    }
  }
  emit(
    pad_right("触及上限(100年)卡数", 22) +
    " " +
    pad_left(a_at_cap.to_string(), 14) +
    " " +
    pad_left(b_at_cap.to_string(), 14) +
    " " +
    pad_left((b_at_cap - a_at_cap).to_string(), 14),
  )
  emit("")
  emit("逐卡对比")
  emit(
    pad_right("卡片", 14) +
    " " +
    pad_left(c.a_name, 14) +
    " " +
    pad_left(c.b_name, 14) +
    " " +
    pad_left("差值", 14),
  )
  emit(hr(60))
  for row in c.per_card {
    emit(
      pad_right(row.0, 14) +
      " " +
      pad_left(fmt_float(row.1, 1), 14) +
      " " +
      pad_left(fmt_float(row.2, 1), 14) +
      " " +
      pad_left(fmt_float(row.2 - row.1, 1), 14),
    )
  }
  let ratio = if c.a_total_interval > 0.0 {
    c.b_total_interval / c.a_total_interval
  } else {
    1.0
  }
  if n > 0 && c.a_total_interval > 0.0 {
    emit("")
    emit(
      "→ " +
      c.b_name +
      " 的最终间隔是 " +
      c.a_name +
      " 的 " +
      fmt_float(ratio, 2) +
      " 倍",
    )
  }
  // --- 解读提示：只在"有卡顶到上限"或"比值极端"时才出现 ---
  // 目的不是评判算法，而是阻止"间隔总和越大 = 算法越好"这个错误推断。
  let a_capped = a_at_cap > 0
  let b_capped = b_at_cap > 0
  if a_capped || b_capped {
    diag("")
    diag("⚠ 指标解读")
    if a_capped {
      diag(
        "  " +
        c.a_name +
        " 有 " +
        a_at_cap.to_string() +
        "/" +
        n.to_string() +
        " 张卡触及 100 年上限：该算法认为它们 100 年后才需复习，",
      )
      diag(
        "  在真实场景中等价于「永远不再复习」。这些卡把间隔总和拉得很大，",
      )
      diag(
        "  因此「间隔总和/平均间隔」在此**不能**直接当作优劣比较。",
      )
    }
    if b_capped {
      diag(
        "  " +
        c.b_name +
        " 有 " +
        b_at_cap.to_string() +
        "/" +
        n.to_string() +
        " 张卡触及 100 年上限，同样不可直接比较。",
      )
    }
    diag(
      "  更可比的指标是「触及上限卡数」（越少越好）与「遗忘次数」。",
    )
  } else if ratio > 10.0 || ratio < 0.1 {
    diag("")
    diag(
      "⚠ 两侧间隔相差超过 10 倍，总量指标可能被少数极端卡主导，",
    )
    diag("  建议结合逐卡对比与遗忘次数一起看。")
  }
  0
}

// ---------------------------------------------------------------------------
// 子命令：simulate
// ---------------------------------------------------------------------------

///|
fn cmd_simulate(args : Args) -> Int32 {
  let sched_name = args.get("scheduler", "fsrs")
  if !@lib.scheduler_name_valid(sched_name) {
    fatal_diag("用法错误: 未知调度器 " + sched_name)
    return 2
  }
  let policy = args.get("policy", "realistic")
  if !@lib.grade_policy_valid(policy) {
    fatal_diag(
      "用法错误: 未知评分策略 " +
      policy +
      "（可选 optimistic / realistic / pessimistic）",
    )
    return 2
  }
  // 数值参数区分「未提供」（用默认）与「提供了但不是数字」（用法错误）。
  // 旧实现把 --days abc 静默当作 90 天跑完并 exit 0——用户以为模拟的是
  // 自己要的时间窗口，实际不是。
  let days = match args.get_opt("days") {
    None => cli_days_default()
    Some(v) =>
      match parse_int_loose(v) {
        Some(n) => n
        None => {
          fatal_diag(
            "用法错误: --days 需要一个整数，得到 '\{echo_field(v)}'",
          )
          return 2
        }
      }
  }
  let new_per_day = match args.get_opt("new-per-day") {
    None => cli_per_day_default()
    Some(v) =>
      match parse_int_loose(v) {
        Some(n) => n
        None => {
          fatal_diag(
            "用法错误: --new-per-day 需要一个整数，得到 '\{echo_field(v)}'",
          )
          return 2
        }
      }
  }
  let review_limit = match args.get_opt("review-limit") {
    None => cli_review_limit_default()
    Some(v) =>
      match parse_int_loose(v) {
        Some(n) => n
        None => {
          fatal_diag(
            "用法错误: --review-limit 需要一个整数，得到 '\{echo_field(v)}'",
          )
          return 2
        }
      }
  }
  let target_retention = match args.get_opt("retention") {
    None => 0.9
    Some(v) =>
      match parse_double_loose(v) {
        Some(n) => n
        None => {
          fatal_diag(
            "用法错误: --retention 需要一个小数，得到 '\{echo_field(v)}'",
          )
          return 2
        }
      }
  }
  let seed = match args.get_opt("seed") {
    None => cli_seed_default()
    Some(v) =>
      match parse_int64_loose(v) {
        Some(n) => n
        None => {
          fatal_diag(
            "用法错误: --seed 需要一个整数，得到 '\{echo_field(v)}'",
          )
          return 2
        }
      }
  }
  // 量级守卫：负数与天文天数都在这里拦下
  let days_err = days_range_error(days)
  if days_err.length() > 0 {
    fatal_diag(days_err)
    return 2
  }
  if new_per_day < 0 {
    fatal_diag("用法错误: --new-per-day 必须非负")
    return 2
  }
  // **量级守卫**（N-3，2026-11-04 审计）。
  //
  // 旧实现只拦负数，于是 `--new-per-day 100000000` 让模拟器逐张 push
  // 一亿张卡，wasm 分配器直接放弃：
  //
  //     RuntimeError: unreachable
  //         at tlsf/growMemory ... at moonbit.gc.malloc
  //     exit 1
  //
  // 这不是「慢」，是**进程级崩溃**（wasm trap），而项目自己的注释
  // （main.mbt 的 `--buckets` 守卫）已经把这类情况定性为「应拦下而不是
  // unreachable 崩溃」。同类守卫一览（保持一致口径）：
  //   --days <= 100000（每次模拟的日数）
  //   --buckets <= 10000（分桶数）
  //   --new-per-day / --review-limit <= 100000（每张卡每天一条记录的量级）
  // 100000 张/天已远超任何真实学习场景（一年也才 3650 万张），不误伤。
  if new_per_day > cli_per_day_max() {
    fatal_diag(
      "用法错误: --new-per-day 必须 <= " +
      cli_per_day_max().to_string() +
      "（模拟器逐张建卡，超出会耗尽内存），得到 \{new_per_day}",
    )
    return 2
  }
  if review_limit < 0 {
    fatal_diag("用法错误: --review-limit 必须非负（0 表示不限）")
    return 2
  }
  if review_limit > cli_per_day_max() {
    fatal_diag(
      "用法错误: --review-limit 必须 <= " +
      cli_per_day_max().to_string() +
      "（模拟器逐张复习，超出会耗尽内存），得到 \{review_limit}",
    )
    return 2
  }
  // **乘积守卫**（2026-11-12 审计）。上面三条都是单轴阈值，而一次模拟的成本是
  // `days × new_per_day` 的乘积：实测（`moon 0.1.20261102`，`--review-limit 50`）
  //
  //     --days 2000  --new-per-day 20   4 万张    22 s
  //     --days 5000  --new-per-day 20  10 万张   159 s
  //     --days 100000 --new-per-day 200 2000 万张  两轴都在守卫内，60 s 无输出、不退出
  //
  // 最后一行才是问题：单轴全合法、进程不崩、也不报错——只是「看起来挂住」。
  // 上限取 100000 张（按实测曲线约 2.6 分钟），与已被接受的
  // `advice --review-limit 500` 的 136 s（API.md §5.1）同量级；边界值本身仍合法，
  // 所以比较用 `>`（`cli_hygiene_test.mbt` 的 N-3 用例锁的是 `days=1 × 100000`）。
  let total_cards_err = total_cards_error(days, new_per_day)
  if total_cards_err.length() > 0 {
    fatal_diag(total_cards_err)
    return 2
  }
  // **扫描量守卫**（2026-11-13 审计 D1）。上面那条管的是卡数（内存），
  // 而模拟器每天两趟全表扫描，扫描量是 `new_per_day × days² / 2`：
  // `--days 100000 --new-per-day 1` 卡数正好 10 万（旧守卫放行），实测
  // 300 s 零字节输出、进程不退出——与 A1（advice 的 days² 成本）同族，
  // 只是这侧当时只按 days 修了一半。
  let scan_err = simulate_scan_error(days, new_per_day)
  if scan_err.length() > 0 {
    fatal_diag(scan_err)
    return 2
  }
  let cfg : @lib.SimConfig = {
    days,
    new_per_day,
    review_limit,
    desired_retention: target_retention,
    grade_fn: @lib.grade_policy_with_seed(policy, seed),
    seed,
  }
  let s = @lib.AnyScheduler::by_name_with_retention(
    sched_name, target_retention,
  )
  // **第四道守卫：运行时工作预算**（2026-11-13 追加轮）。
  //
  // 前三道都是「启动时按三个参数算一个数」，它们算不出**积压**——积压是
  // 运行时涌现的。实测（native release，`--days 2000 --new-per-day 20`，
  // 只改 `--review-limit`）：rl=20 → 9.2 s、rl=50 → 7.0 s、rl=200 → 3.1 s、
  // rl=500/2000 → 0.3 s，而五组的扫描量完全相同（4e7）。所以主导项是
  // 「积压能不能被 rl 消化」，只能在使用时用累计工作量判定（与墙钟无关）。
  let outcome = @lib.simulate_with_budget(s, cfg, simulate_work_limit())
  let res = match outcome {
    @lib.Completed(r) => r
    @lib.Aborted(a) => {
      fatal_diag(simulate_budget_error(a, days, new_per_day, review_limit))
      return 2
    }
  }
  // R1 修复：retention 现在真正传给调度器。SM-2/Leitner 没有这个参数
  // （算法局限），此时如实告知而不是沉默地忽略。fsrs 越界被夹时，
  // 参数行打印**生效值**并附提示行——打印请求值会让用户以为 0.3 生效了。
  if sched_name != "fsrs" && target_retention != 0.9 {
    diag(
      "提示: " +
      sched_name +
      " 调度器没有目标保持率参数（算法局限），" +
      "--retention " +
      fmt_float(target_retention, 2) +
      " 未生效（仅 FSRS 支持）",
    )
  }
  let retention_hint_line = retention_hint(sched_name, target_retention)
  if retention_hint_line.length() > 0 {
    diag(retention_hint_line)
  }
  let effective_r = effective_retention(sched_name, target_retention)
  emit("模拟: " + s.name() + " / " + policy + " 策略")
  emit(
    "参数: " +
    days.to_string() +
    " 天, 每天新增 " +
    new_per_day.to_string() +
    " 张, 复习上限 " +
    (if review_limit == 0 { "不限" } else { review_limit.to_string() }) +
    ", 目标保持率 " +
    retention_field_text(sched_name, effective_r) +
    ", 种子 " +
    seed.to_string(),
  )
  emit("")
  emit(
    pad_right("天", 8) +
    pad_left("新卡", 8) +
    pad_left("到期", 8) +
    pad_left("已复习", 9) +
    pad_left("记住", 8) +
    pad_left("积压", 8) +
    "  积压趋势",
  )
  emit(hr(78))
  // 长模拟按步长抽样，避免 90 行刷屏；但首尾必出
  let step = if days <= 20 { 1 } else if days <= 45 { 3 } else { 7 }
  let max_b = if res.max_backlog == 0 { 1 } else { res.max_backlog }
  for d in res.days {
    let show = d.day == 0 || d.day == days - 1 || d.day % step == 0
    if show {
      emit(
        pad_right("#" + (d.day + 1).to_string(), 8) +
        pad_left(d.new_cards.to_string(), 8) +
        pad_left(d.due_cards.to_string(), 8) +
        pad_left(d.reviewed.to_string(), 9) +
        pad_left(d.retained.to_string(), 8) +
        pad_left(d.backlog.to_string(), 8) +
        "  " +
        bar(d.backlog.to_double(), max_b.to_double(), 20),
      )
    }
  }
  emit("")
  emit("总复习次数: " + res.total_reviews.to_string())
  emit("最大积压:   " + res.max_backlog.to_string() + " 张")
  emit("最终积压:   " + res.final_backlog.to_string() + " 张")
  if res.final_backlog > 0 {
    emit("")
    emit(
      "→ " +
      days.to_string() +
      " 天后仍有 " +
      res.final_backlog.to_string() +
      " 张卡在排队等待复习",
    )
  }
  0
}

// ---------------------------------------------------------------------------
// 子命令：stats
// ---------------------------------------------------------------------------

///|
fn cmd_stats(args : Args) -> Int32 {
  let path = args.get("log", "")
  if path.length() == 0 {
    fatal_diag("用法错误: stats 需要 --log FILE")
    return 2
  }
  let log = match load_log(path) {
    Some(v) => v
    None => return 1
  }
  let rows = @lib.compute_stats(log)
  let overall = @lib.overall_stats(rows)
  emit("统计: " + path)
  emit(
    "      " +
    log.length().to_string() +
    " 个事件 / " +
    overall.cards.to_string() +
    " 张卡片",
  )
  emit("")
  emit(
    pad_right("卡片", 14) +
    pad_left("复习", 8) +
    pad_left("遗忘", 8) +
    pad_left("均间隔", 10) +
    pad_left("最大间隔", 11) +
    pad_left("保持率", 10),
  )
  emit(hr(61))
  for r in rows {
    emit(
      pad_right(r.card_id, 14) +
      pad_left(r.reviews.to_string(), 8) +
      pad_left(r.lapses.to_string(), 8) +
      pad_left(fmt_float(r.mean_interval, 2), 10) +
      pad_left(fmt_float(r.max_interval, 2), 11) +
      pad_left(fmt_pct(r.retention_rate), 10),
    )
  }
  emit(hr(61))
  emit(
    pad_right("合计", 14) +
    pad_left(overall.reviews.to_string(), 8) +
    pad_left(overall.lapses.to_string(), 8) +
    pad_left(fmt_float(overall.mean_interval, 2), 10) +
    pad_left("", 11) +
    pad_left(fmt_pct(overall.retention_rate), 10),
  )
  0
}

// ---------------------------------------------------------------------------
// 子命令：curve
// ---------------------------------------------------------------------------

///|
fn cmd_curve(args : Args) -> Int32 {
  let path = args.get("log", "")
  if path.length() == 0 {
    fatal_diag("用法错误: curve 需要 --log FILE")
    return 2
  }
  // 数值参数区分「未提供」（用默认）与「提供了但不是数字」（用法错误），
  // 与 --days / --new-per-day 等保持同一模式。
  // 旧实现经 get_int 把非法值静默回退成默认 10 并 exit 0——
  // 用户以为画的是自己要的桶数，实际不是。
  let buckets = match args.get_opt("buckets") {
    None => cli_buckets_default()
    Some(v) =>
      match parse_int_loose(v) {
        Some(n) => n
        None => {
          fatal_diag(
            "用法错误: --buckets 需要一个整数，得到 '\{echo_field(v)}'",
          )
          return 2
        }
      }
  }
  if buckets < 1 {
    fatal_diag("用法错误: --buckets 必须 >= 1")
    return 2
  }
  // 上界 10000：retention_curve 会按桶数分配两个 Int 数组
  //（Array::make(n_buckets, 0)），--buckets 2000000000 这类值会让
  // wasm 分配直接 unreachable 崩溃（exit 1 + 栈回溯），而不是可读的
  // 用法错误。真实曲线用不到上万桶，超出即视为误输入。
  if buckets > cli_buckets_max() {
    fatal_diag(
      "用法错误: --buckets 必须 <= " +
      cli_buckets_max().to_string() +
      "，得到 \{buckets}",
    )
    return 2
  }
  let log = match load_log(path) {
    Some(v) => v
    None => return 1
  }
  // RC-32：同卡同刻事件的先后由文件行序决定，而曲线样本取自
  // `review_interval(ev, prev)`——换序会改变「哪一条计入样本」，保持率与
  // 单调性判词可以整个翻转。只在真有同刻组时提示一句，正常日志不加噪。
  for msg in rc32_curve_order_hints(log) {
    diag(msg)
  }
  let curve = @lib.retention_curve(log, buckets)
  emit("保持率曲线: " + path + "（" + buckets.to_string() + " 桶）")
  emit("")
  if curve.length() == 0 {
    // R5：空结果有两种原因，混在一句里会误导——「每卡只有一次复习」
    // 和「日志为空」是不同的问题。另外说明分桶语义：每个桶是左闭右开
    // `[lo, hi)`（最后一桶闭区间覆盖最大值），所以 elapsed 恰好等于
    // 桶下界的样本归入该桶。与 compute_stats（直接对事件算）数值不同
    // 的原因是按桶聚合，不是边界归属模糊。
    emit(
      "（保持率曲线为空：分桶需要同卡多次复习产生的正间隔样本；",
    )
    emit(
      "  日志为空、每卡仅一次复习时结果为空。桶为左闭右开 [lo, hi)，",
    )
    emit("  最后一桶为闭区间以覆盖最大间隔）")
    return 0
  }
  // 标签精度跟着桶宽走：桶宽 < 1 天时 1 位小数会把 [x, x+w) 打印成
  // 同一个数（如 10000 桶时每桶只有 0.018 天），看起来像标签写错。
  //
  // RC-31（2026-11-29 外部复审）：这个启发式本身不够——桶宽 **< 1e-4 天**
  // （8.6 秒）时 4 位小数仍会把上下界舍成同一串，于是含样本的桶被打成
  // `[0.0007, 0.0007)`：集合语义上是**空集**，桶里却有元素。所以基数之上
  // 再按「每一桶的 lo/hi 必须打印得出来」抬精度，见 `curve_label_digits`。
  let width0 = curve[0].1 - curve[0].0
  let base_digits : Int32 = if width0 >= 1.0 {
    1
  } else if width0 >= 0.1 {
    2
  } else if width0 >= 0.01 {
    3
  } else {
    4
  }
  let digits = curve_label_digits(curve, base_digits)
  let labels : Array[String] = []
  // 「全部样本都是零间隔」⇔ 曲线只有 (0,0) 这一行（max_elapsed==0 分支，
  // 或全部样本恰好为零间隔）。混入任何正间隔样本，curve 就会多出别的行。
  let only_zero = curve.length() == 1 && curve[0].1 == 0.0
  for i, row in curve {
    // 全零间隔的单桶 (0,0) 打成 "[0.0, 0.0)" 会是空区间记号
    if row.0 == 0.0 && row.1 == 0.0 {
      labels.push(zero_interval_label(row, only_zero))
    } else {
      // RB-A3（2026-11-10 审计）：**末桶是闭区间**——归桶时 elapsed 恰好
      // 等于最大间隔的样本落在最后一桶（count_curve 用 <= 上界），标签
      // 却打 `)` 会宣称最大值不在桶内，与样本归属自相矛盾。API.md §6
      // 与 DEMO §6 正文也都写明「最后一桶闭区间」。
      let is_last = i + 1 == curve.length()
      labels.push(curve_bucket_label(row.0, row.1, digits, is_last))
    }
  }
  let mut label_width = 16
  for label in labels {
    if label.length() + 1 > label_width {
      label_width = label.length() + 1
    }
  }
  emit(
    pad_right("间隔区间(天)", label_width) +
    pad_left("保持率", 10) +
    "  曲线",
  )
  emit(hr(62))
  for i, row in curve {
    let cells = (row.2 * 30.0).to_int()
    let sb = StringBuilder()
    let mut j = 0
    while j < cells {
      sb.write_string("#")
      j = j + 1
    }
    emit(
      pad_right(labels[i], label_width) +
      pad_left(fmt_pct(row.2), 10) +
      "  " +
      sb.to_string(),
    )
  }
  // 单调性自检
  let mut prev = 2.0
  let mut monotone = true
  for row in curve {
    if row.2 > prev {
      monotone = false
    }
    prev = row.2
  }
  emit("")
  if monotone {
    emit("→ 曲线单调不增，符合遗忘规律")
  } else {
    emit("→ 曲线出现回升（样本噪声，或分桶过细）")
  }
  0
}

// ---------------------------------------------------------------------------
// 子命令：advice（负载优化建议）
// ---------------------------------------------------------------------------

///|
/// `recall advice` — 搜索「窗口内积压不超标的最大每日新卡数」。
///
/// 从上界向下线性扫描（积压对 new_per_day 非单调，不能二分），
/// 每次 probe 是一次完整模拟，结果确定性可复现。
fn cmd_advice(args : Args) -> Int32 {
  let sched_name = args.get("scheduler", "fsrs")
  if !@lib.scheduler_name_valid(sched_name) {
    fatal_diag("用法错误: 未知调度器 " + sched_name)
    return 2
  }
  let policy = args.get("policy", "realistic")
  if !@lib.grade_policy_valid(policy) {
    fatal_diag("用法错误: 未知评分策略 " + policy)
    return 2
  }
  let days = match args.get_opt("days") {
    None => cli_days_default()
    Some(v) =>
      match parse_int_loose(v) {
        Some(n) => n
        None => {
          fatal_diag(
            "用法错误: --days 需要一个整数，得到 '\{echo_field(v)}'",
          )
          return 2
        }
      }
  }
  let review_limit = match args.get_opt("review-limit") {
    None => cli_review_limit_default()
    Some(v) =>
      match parse_int_loose(v) {
        Some(n) => n
        None => {
          fatal_diag(
            "用法错误: --review-limit 需要一个整数，得到 '\{echo_field(v)}'",
          )
          return 2
        }
      }
  }
  let target_retention = match args.get_opt("retention") {
    None => 0.9
    Some(v) =>
      match parse_double_loose(v) {
        Some(n) => n
        None => {
          fatal_diag(
            "用法错误: --retention 需要一个小数，得到 '\{echo_field(v)}'",
          )
          return 2
        }
      }
  }
  let seed = match args.get_opt("seed") {
    None => cli_seed_default()
    Some(v) =>
      match parse_int64_loose(v) {
        Some(n) => n
        None => {
          fatal_diag(
            "用法错误: --seed 需要一个整数，得到 '\{echo_field(v)}'",
          )
          return 2
        }
      }
  }
  let target_backlog = match args.get_opt("target-backlog") {
    None => 0
    Some(v) =>
      match parse_int_loose(v) {
        Some(n) => n
        None => {
          fatal_diag(
            "用法错误: --target-backlog 需要一个整数，得到 '\{echo_field(v)}'",
          )
          return 2
        }
      }
  }
  if days <= 0 {
    fatal_diag("用法错误: --days 必须为正")
    return 2
  }
  // advice 每次 probe 都是一整段完整模拟，而 `load_advice` 最多探测
  // `hi + 2` 次（hi = review_limit，0 时取固定 500）——**不是**「上限 100 次」，
  // 旧注释写错了量级。单轴守卫与 simulate 同阈值，乘积另由下面的
  // `advice_cost_error` 管。
  if days > cli_days_max() {
    fatal_diag(
      "用法错误: --days 必须 <= " +
      cli_days_max().to_string() +
      "（advice 每次探测都是完整模拟），得到 \{days}",
    )
    return 2
  }
  if review_limit < 0 {
    fatal_diag("用法错误: --review-limit 必须非负（0 表示不限）")
    return 2
  }
  // --review-limit 同时是 advice 的**扫描上界**（探测次数随它增长），
  // 所以它比 simulate 更敏感：`--review-limit 100000000` 会先在第一发探测
  // 里 wasm 分配崩溃（N-3）。守卫阈值与 simulate 对齐。
  if review_limit > cli_per_day_max() {
    fatal_diag(
      "用法错误: --review-limit 必须 <= " +
      cli_per_day_max().to_string() +
      "（它既是复习上限也是扫描上界，超出会耗尽内存），得到 \{review_limit}",
    )
    return 2
  }
  if target_backlog < 0 {
    fatal_diag("用法错误: --target-backlog 必须非负")
    return 2
  }
  // **成本守卫**（2026-11-12 遗留项 A1）。上面两条单轴守卫管不住乘积：
  // `--days 5000 --review-limit 200` 两轴都合法，实测 90 s 零字节输出、不退出。
  // advice 的成本形状与 simulate 不同（探测次数 × 单次模拟），所以另设阈值，
  // 依据见 `advice_cost_error` 的注释。放在单轴守卫之后，保证乘积不溢出。
  let advice_cost_err = advice_cost_error(days, review_limit)
  if advice_cost_err.length() > 0 {
    fatal_diag(advice_cost_err)
    return 2
  }
  let s = @lib.AnyScheduler::by_name_with_retention(
    sched_name, target_retention,
  )
  if sched_name != "fsrs" && target_retention != 0.9 {
    diag(
      "提示: " +
      sched_name +
      " 调度器没有目标保持率参数（算法局限），--retention 未生效（仅 FSRS 支持）",
    )
  }
  // fsrs 越界夹取的提示与 simulate 同一条路径；参数行打印生效值。
  let retention_hint_line = retention_hint(sched_name, target_retention)
  if retention_hint_line.length() > 0 {
    diag(retention_hint_line)
  }
  let effective_r = effective_retention(sched_name, target_retention)
  let req : @lib.AdviceRequest = {
    days,
    review_limit,
    desired_retention: target_retention,
    policy_factory: fn() { @lib.grade_policy_with_seed(policy, seed) },
    seed,
    target_backlog,
  }
  // **第四道守卫（运行时工作量预算），与 simulate 同一个判据**
  // （第十二轮审计 P2）：每次探测都走 `simulate_with_budget`，撞预算就中止并
  // exit 2，而不是把同一份「simulate 会拒绝」的模拟跑完再给建议。
  let r = match @lib.load_advice_with_budget(s, req, simulate_work_limit()) {
    @lib.AdviceCompleted(r) => r
    @lib.AdviceAborted(a) => {
      fatal_diag(advice_budget_error(a, days, review_limit))
      return 2
    }
  }
  emit("负载建议: " + s.name() + " / " + policy + " 策略")
  emit(
    "参数: " +
    days.to_string() +
    " 天窗口, 复习上限 " +
    (if review_limit == 0 { "不限" } else { review_limit.to_string() }) +
    ", 积压目标 " +
    target_backlog.to_string() +
    " 张, 目标保持率 " +
    retention_field_text(sched_name, effective_r) +
    ", 种子 " +
    seed.to_string(),
  )
  emit("")
  emit("→ 推荐每天新卡: " + r.new_per_day.to_string() + " 张")
  emit("")
  emit("依据（该速率下的模拟）:")
  emit(
    "  最终积压 " +
    r.final_backlog.to_string() +
    " 张（目标 ≤ " +
    target_backlog.to_string() +
    "）, 总复习 " +
    r.simulation.total_reviews.to_string() +
    " 次, 最大积压 " +
    r.simulation.max_backlog.to_string() +
    " 张",
  )
  match r.next_step_backlog {
    Some(nb) =>
      emit(
        "  每天多学 1 张 → 最终积压 " +
        nb.to_string() +
        " 张, 超出目标",
      )
    None => ()
  }
  emit("")
  emit(r.summary)
  // 附积压趋势摘要（首/中/尾三天）
  let dl = r.simulation.days
  if dl.length() >= 3 {
    let mid = dl[dl.length() / 2]
    emit("")
    emit(
      "积压轨迹: 首日 " +
      dl[0].backlog.to_string() +
      " → 中段 " +
      mid.backlog.to_string() +
      " → 末日 " +
      dl[dl.length() - 1].backlog.to_string() +
      " 张",
    )
  }
  0
}

// ---------------------------------------------------------------------------
// 值形参数的 flag 形态检查（2026-11-15 审计：三态一致性补全）
// ---------------------------------------------------------------------------

///|
/// 每个子命令里「**必须带值**」的参数键（布尔键除外）。
///
/// `parse_args` 对 `--key value` 的规则是「下一项以 `--` 开头就不当值」，
/// 于是 `simulate --days --review-limit 200` 会把 `--days` 收进 `flags`
/// —— 而值形参数的读取点用 `get_opt` 区分「未提供」（回退默认）与
/// 「提供了但非法」（exit 2），flag 形态恰好落进前者：**静默跑默认值
/// 且 exit 0**。三种「提供了但不对」的形态必须一致：
///
///     --days abc     → 数值解析失败，exit 2
///     --days=        → 空串解析失败，exit 2
///     --days --rl 5  → 修复前 exit 0 + 默认 90；修复后 exit 2
///
/// replay 的 `--json` / `--anki` 是真正的布尔参数（`Args::has` 消费），
/// 不在清单里，行为不变。
fn value_required_keys(sub : String) -> Array[String] {
  match sub {
    "replay" => ["log", "scheduler"]
    "compare" => ["log", "a", "b"]
    "simulate" =>
      [
        "scheduler", "days", "new-per-day", "review-limit", "policy", "seed", "retention",
      ]
    "advice" =>
      [
        "scheduler", "days", "review-limit", "target-backlog", "policy", "retention",
        "seed",
      ]
    "stats" => ["log"]
    "curve" => ["log", "buckets"]
    _ => []
  }
}

///|
/// 值形参数以 `--flag` 形态出现（键后没有跟值）时的用法错误消息。
/// 合法返回空串。多个违例全部列出（与未知键的报错口径一致）。
fn flag_shaped_value_error(sub : String, args : Args) -> String {
  let required = value_required_keys(sub)
  if required.length() == 0 {
    return ""
  }
  let bad : Array[String] = []
  for key, _ in args.flags {
    if required.contains(key) {
      bad.push("--" + key)
    }
  }
  if bad.length() == 0 {
    return ""
  }
  bad.sort_by(fn(a, b) { a.lexical_compare(b) })
  "用法错误: 参数 \{bad.join(", ")} 需要一个值（--key value 或 --key=value），不能只写键名"
}

///|
/// 裸 token（位置参数）出现时的用法错误消息。合法返回空串。
///
/// 第十二轮审计（P3）：`recall simulate 200` 曾经静默跑默认 90 天并 exit 0。
/// 已知的四种「提供了但不对」——未知键（N-5）、空值（`--days=`）、非法值
/// （`--days abc`）、值形参数的 flag 形态——都报 exit 2，只有裸 token 是静默的。
/// 用户拼错成 `days=10`（少两个减号）时拿到的是默认值的实验结果，退出码 0。
///
/// 注意：子命令本身是位置参数，但它在 `main` 里已经被取走，进到 `parse_args`
/// 的全是多余的 token，所以这里对所有子命令一视同仁地拒绝。
fn positional_args_error(sub : String, args : Args) -> String {
  if args.positionals.length() == 0 {
    return ""
  }
  let shown : Array[String] = []
  for t in args.positionals {
    // 裸 token 同样可能超长（整段粘贴进来的 JSON、路径、SQL），一律截头留尾
    shown.push("'" + echo_field(t) + "'")
  }
  "用法错误: \{sub} 不接受位置参数，多余的 \{shown.join(", ")}（参数一律写成 --key value 或 --key=value）"
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------

///|
fn usage_error(msg : String) -> Unit {
  fatal_diag("用法错误: " + msg)
  // 用法正文是**错误报告的一部分**，不是可丢的提示——与上面那行走同一个
  // 出口，否则机读模式下只剩一句「用法错误: x」而没有该看什么（RC-43-1）。
  fatal_diag("")
  fatal_diag(usage_text())
}

///|
/// 解析阶段**不属于某个子命令**的用法错误（全局参数、位置参数、未知子命令）。
///
/// 与 `usage_error` 的唯一区别是不附用法正文——这里报的错往往已经在正文里
/// 找不到对应项（`help --bogus`），把整篇用法再打一遍只会把真正的错误埋掉。
///
/// 两个出口都只走 `diag`：第十九轮 RC-19-1，`main` 在进入子命令之前有四处
/// 用法错误落在 stdout（`recall --bogus` / `recall zzzz` / `recall replay --log`
/// / `recall replay -- = 1`），与 `cmd_*` 里统一的 stderr 口径分裂：脚本
/// `recall stats --log x --json > out.json` 一旦拼错参数，out.json 就被用法
/// 正文写脏，退出码 2 又确实非零，读者只能靠肉眼判断这份文件是数据还是诊断。
fn parse_usage_error(msg : String) -> Unit {
  fatal_diag("用法错误: " + msg)
}

///|
/// `@env.args()` 前面有几个元素不属于本程序。
///
/// `@env.args()` 是**整个进程**的命令行。js 后端把解释器也算进去：`node` 是
/// `argv[0]`、编译产物的路径是 `argv[1]`，于是 `recall simulate ...` 到这里变成
/// `[node, recall.js, simulate, ...]`，从 1 开始跳过就多跳了一个 —— 实测
/// （`moonc v1.0.0-rc1`）同一个 `help` 在 wasm/wasm-gc 上是 2 个元素、在 js 上是 3 个。
/// 0.1.20261117 上也是同样的形状，所以这是 js 构建的性质，不是 1.0 引入的。
///
/// 两条 `#cfg` 声明：`#cfg` 只能挂在声明上，挂在语句上不通过解析。
#cfg(not(target="js"))
let argv_prefix : Int32 = 1

///|
#cfg(target="js")
let argv_prefix : Int32 = 2

///|
/// CLI 主体：吃**已经跳过程序名**的实参表，返回退出码。
///
/// 为什么把它从 `main` 里抽出来（copybook / bitnum 同形）：`@sys.exit` 之后的
/// 代码不可达，而「按 DEMO 里的一条命令真的跑一遍、逐行比对输出、再跑下一条」
/// 必须在**同一个进程里**继续下去。抽出之后 `main` 只负责取 argv 与退出，
/// 回放锁（`demo_replay_wbtest.mbt`）直接调本函数拿 (stdout, 诊断, 退出码)。
///
/// 凡是 `main` 里曾经 `@sys.exit(N)` 的位置，现在一律 `return N`——
/// **退出码语义一个都没变**（0 成功 / 1 数据错误 / 2 用法错误）。
fn run_cli(rest : Array[String]) -> Int32 {
  if rest.length() == 0 {
    // 无实参是用法错误（exit 2），用法正文属于错误报告（RC-43-1）。
    fatal_diag(usage_text())
    return 2
  }
  let sub = rest[0]
  let tail : Array[String] = []
  let mut j = 1
  while j < rest.length() {
    tail.push(rest[j])
    j = j + 1
  }
  let args = parse_args(tail)
  // wasm-gc 没有独立 stderr（`eprintln` 落回 stdout）。写机读正文时把诊断闸
  // 关掉，否则 `replay --json` 的文档中间会多出一行中文提示。
  diag_enabled.val = should_emit_diag(
    backend_has_stderr(),
    machine_output_from_args(tail),
  )
  // 全局层（不属于任何子命令）的第一道闸：`--help` / `-h` / `help` 直接出用法，
  // 任何多余的 token 都算用法错误。
  //
  // 在此之前这些分支排在「位置参数 / 未知参数 / 未知子命令」三条检查**之后**，
  // 于是同一类错法得到两种结果：`recall help extra` 报用法错误 exit 2，
  // 而 `recall help --bogus 1` 打用法正文 exit 0——用户明确给了一条本工具
  // 不认识的参数，却被当成"只是想看帮助"（第十九轮 RC-19-1 同族）。
  if sub == "--help" || sub == "-h" || sub == "help" {
    if args.positionals.length() > 0 {
      parse_usage_error(
        "help 不接受位置参数，多余的 " + args.positionals.join(", "),
      )
      return 2
    }
    let extra : Array[String] = []
    for key, _ in args.params {
      extra.push("--" + key)
    }
    for key, _ in args.flags {
      extra.push("--" + key)
    }
    if extra.length() > 0 {
      parse_usage_error("help 不接受参数，多余的 " + extra.join(", "))
      return 2
    }
    emit(usage_text())
    return 0
  }
  // **未知参数键报错，不静默忽略**（N-5，2026-11-04 审计）。
  //
  // 旧实现把任意 `--xxx` 收进 params/flags，谁也不校验，于是
  //
  //     recall simulate --days 3 --dys 10     ->  静默跑默认 90 天，exit 0
  //     recall simulate --bogus 1             ->  同上
  //
  // 拼错一个键名、或把别的子命令的键带过来，用户拿到的是一份**跑错了的
  // 实验结果**，而退出码是 0。对照同类输入：`--days abc` 报用法错误 exit 2、
  // `--days=`（空值）也 exit 2 —— 三种「提供了但不对」的形态里只有「键名
  // 不认识」是静默的，这是三态不一致（上一轮 R-D 只修了 `=` 切分）。
  //
  // 每个子命令的键清单来自它真正读取的那些（见各 `cmd_*`）。
  let allowed : Array[String] = match sub {
    "replay" => ["log", "scheduler", "json", "anki"]
    "compare" => ["log", "a", "b"]
    "simulate" =>
      [
        "scheduler", "days", "new-per-day", "review-limit", "policy", "seed", "retention",
      ]
    "advice" =>
      [
        "scheduler", "days", "review-limit", "target-backlog", "policy", "retention",
        "seed",
      ]
    "stats" => ["log"]
    "curve" => ["log", "buckets"]
    _ => []
  }
  // 裸 token（位置参数）：第五种「提供了但不对」的形态，必须报用法错误
  // （第十二轮审计，P3）。子命令本身是位置参数、main 已取走，所以这里
  // 剩下的全是多余的——`recall simulate 200` 以前跑默认 90 天并 exit 0。
  let positional_err = positional_args_error(sub, args)
  if positional_err.length() > 0 {
    fatal_diag(positional_err)
    return 2
  }
  if allowed.length() > 0 {
    let unknown : Array[String] = []
    for key, _ in args.params {
      if !allowed.contains(key) {
        unknown.push(key)
      }
    }
    for key, _ in args.flags {
      if !allowed.contains(key) {
        unknown.push(key)
      }
    }
    if unknown.length() > 0 {
      let unknown_text = unknown.join(", ")
      let allowed_text = allowed.join(", ")
      fatal_diag(
        "用法错误: 未知参数 \{unknown_text}（\{sub} 接受: \{allowed_text}）",
      )
      return 2
    }
    // 值形参数的 flag 形态：键写了但值位置是另一个 -- 开头的 token（或
    // 没有 token）。此时该参数会被归进 flags、读取点视同「未提供」而
    // 静默回退默认值 —— 与「--days abc / --days= 都 exit 2」三态不一致。
    let flag_err = flag_shaped_value_error(sub, args)
    if flag_err.length() > 0 {
      fatal_diag(flag_err)
      return 2
    }
  }
  let code = match sub {
    "replay" => cmd_replay(args)
    "compare" => cmd_compare(args)
    "simulate" => cmd_simulate(args)
    "advice" => cmd_advice(args)
    "stats" => cmd_stats(args)
    "curve" => cmd_curve(args)
    _ => {
      usage_error("未知子命令 " + sub)
      2
    }
  }
  code
}

///|
/// 跳过程序名后的实参表。`argv_prefix` 按后端不同（js 上还要跳 node）。
///
/// 抽成独立函数只为可测（第四轮变异测试 M04x-21）：`main` 本身不被任何
/// 用例执行，它里面的 `i < argv.length()` / `i = i + 1` 写错（`<=` 越界、
/// `- 1` 死循环）整套测试都看不见。行为与原先逐字一致。
fn argv_tail(argv : Array[String]) -> Array[String] {
  let rest : Array[String] = []
  let mut i = argv_prefix
  while i < argv.length() {
    rest.push(argv[i])
    i = i + 1
  }
  rest
}

///|
fn main {
  // argv[0] 是程序自身，跳过（js 上还要跳过 node，见 `argv_prefix`）
  let code = run_cli(argv_tail(@env.args()))
  if code != 0 {
    @sys.exit(code)
  }
}
