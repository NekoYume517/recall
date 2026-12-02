// 测试写文件的两条纪律（TEST-TMP，2026-12-03 审计）
//
// ## 现象
//
// `moon test` 的当前工作目录是**仓库根目录**，而两个用例把 fixture 写成了
// **裸文件名**：
//
//   cmd/recall/jsonl_documented_behaviors_wbtest.mbt : "__rc21b_" + name + ".jsonl"
//   cmd/recall/malformed_input_no_panic_wbtest.mbt   : "__rc21_"  + name + ".jsonl"
//
// 两个都写完就 `remove_file`。后果与 copybook CB-34（2026-11-30 第二轮）逐字
// 同型：**测试在越权改用户的工作区**——用户若在仓库根目录恰好有同名文件，跑一次
// `moon test` 就会被覆盖、然后被删掉。用例自己也知道会脏：
// `rc21_cleanup` 的注释写着「否则 moon test 会在仓库根目录留下十几个
// `__rc21_*.jsonl`，git status 立刻变脏——这是本轮实测踩到的」。知道脏却仍然
// 写在仓库根目录，等于把「清理跑到了没有」当成正确性的前提：任何一条断言在
// 中途失败，`cleanup` 就永远不执行，fixture 留在树里。
//
// 更糟的是 `rc21_write_tmp` 的注释说「落在系统临时目录里
// （`recall_rc21_<name>.jsonl`），不污染仓库」——**实现从来没写过系统临时目录**，
// 那是句假话，而且文件名也与注释不符。同一份文档里紧邻的两个函数，一个说
// 「不污染仓库」、一个说「会留下十几个文件」，读者只能得出「这段没人读过」。
//
// ## 处置
//
// 1. 唯一入口 `test_tmp_path(name)`：所有测试 fixture 都落在
//    `_build/recall_test_tmp/` 下（`_build/` 已被 `.gitignore` 忽略，
//    与 copybook 的 `_build/copybook_demo_replay/`、lincheck 的
//    `_build/lincheck_cli_test/` 同一套做法）；
// 2. 两个老用例改走它，注释改成事实；
// 3. 回归用例走**生产代码路径**（`rc21b_write` / `rc21_write_tmp`）验一遍
//    「fixture 不出现在仓库根目录」——判据是行为，不是注释。

///|
/// 测试 fixture 的唯一根目录。
///
/// 为什么是 `_build/` 下的固定路径而不是系统临时目录：本仓的 `moonbitlang/x/fs`
/// **没有** `mkdtemp` / `getcwd`，拼系统临时目录要么加依赖、要么读环境变量
/// （wasm 后端不保证有）。`_build/` 已被 `.gitignore` 忽略，放这里天然不会
/// 污染 `git status`，且固定路径可重现、CI 上可清理。
fn test_tmp_dir() -> String {
  "_build/recall_test_tmp"
}

///|
/// 测试 fixture 的统一路径：`_build/recall_test_tmp/<name>`。
///
/// 目录不存在时创建（`moonbitlang/x/fs` 的 `create_dir` 不支持嵌套，
/// 而 `_build` 由 `moon test` 自己保证存在，所以这里只建一层）。
/// 创建失败不 abort——写入方会拿到 IO 错误并各自按既有约定处置。
fn test_tmp_path(name : String) -> String {
  let dir = test_tmp_dir()
  if !@fs.path_exists(dir) {
    let _ = @fs.create_dir(dir) catch { _ => () }
  }
  dir + "/" + name
}

///|
/// 路径的最后一段（`/` 与 `\` 都认）。
///
/// 判据要问的是「这个名字有没有出现在仓库根目录」，所以必须比**文件名**，
/// 不能比整条路径（`_build/.../x.jsonl` 当然不会等于根目录里的 `x.jsonl`，
/// 那样比就永远通过，等于没判）。
fn test_tmp_basename(path : String) -> String {
  let mut last = -1
  let mut i = 0
  while i < path.length() {
    let c = path[i]
    if c == '/' || c == '\\' {
      last = i
    }
    i = i + 1
  }
  path[last + 1:].to_owned()
}

///|
/// 仓库根目录里有没有这个名字。
fn test_root_has(name : String) -> Bool {
  let entries = @fs.read_dir(".") catch { _ => [] }
  entries.to_owned().contains(name)
}

///|
/// 辅助函数自证：路径确实落在 `_build/` 下、确实可写、确实**不**在根目录。
///
/// 这一条不依赖上面那些老用例——它自己走一遍 `test_tmp_path`，
/// 于是「helper 被改成返回裸文件名」时直接红。
test "TEST-TMP: fixture 路径落在 _build/ 下且不出现在仓库根目录" {
  let path = test_tmp_path("self_check.jsonl")
  assert_true(path.has_prefix("_build/"))
  let base = test_tmp_basename(path)
  assert_eq(base, "self_check.jsonl")
  let wrote : Unit? = Some(@fs.write_string_to_file(path, "{}\n")) catch {
    _ => None
  }
  assert_true(wrote is Some(_))
  assert_true(@fs.path_exists(path))
  assert_false(test_root_has(base))
  let _ = @fs.remove_file(path) catch { _ => () }
  assert_false(@fs.path_exists(path))
}

///|
/// 回归：两个写文件的用例不许把 fixture 落在仓库根目录。
///
/// 走的是它们**真正用的**构造路径（`rc21b_write` / `rc21_write_tmp`），
/// 不是另写一份等价代码——否则把实现改回裸文件名时这条不会红。
/// 先清理再断言：断言失败不许把 fixture 留在树里。
test "TEST-TMP-REGRESSION: 既有两个写文件用例的 fixture 不在仓库根目录" {
  let body = "{\"card_id\":\"c1\",\"reviewed_at\":1,\"due_at\":1,\"grade\":3,\"elapsed_days\":0}\n"
  let polluted : Array[String] = []
  match rc21b_write("test_tmp_reg", body) {
    Some(p) => {
      if test_root_has(test_tmp_basename(p)) {
        polluted.push(p)
      }
      rc21b_cleanup(p)
    }
    None => ()
  }
  let p2 = rc21_write_tmp("test_tmp_reg", body)
  if test_root_has(test_tmp_basename(p2)) {
    polluted.push(p2)
  }
  rc21_cleanup(p2)
  if polluted.length() > 0 {
    fail(
      "这些 fixture 落在仓库根目录（会覆盖、随后删除用户的同名文件）：\{polluted.join(", ")}",
    )
  }
}
