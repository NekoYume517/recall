// 上游性能缺陷的可执行反例（2026-12-03 性能审计）
//
// 这个文件不是测试，是**证据**。它证明 `moonbitlang/x@0.5.5 / 0.5.6` 的
// wasm 后端读文件比 js 慢 1000 倍以上，从而把五个仓库的 CLI 在大输入上
// 全部拖到「不可用」。没有它，下一轮的人只会看到「recall 很慢」，
// 然后去优化解析器 —— 那是白费力气（解析只占 1.7%）。
//
//   moon run --release --target wasm bench/io_probe -- <file>
//   moon run --release --target js   bench/io_probe -- <file>
//
// 实测（8,080,000 B 的 JSONL）：
//   wasm  string_ms≈8257  bytes_ms≈8840  decode_ms≈3
//   js    string_ms≈ 791  bytes_ms≈   5  decode_ms≈4
//
// 三条结论，逐条都能被上面两行复现：
//
// 1. **慢的是 FFI，不是解码。** `decode_ms` 两个后端都是 3–4 ms（用
//    `core/encoding/utf8` 的 `decode_lossy`）；而 `read_file_to_bytes`
//    在 wasm 上要 8840 ms、在 js 上只要 5 ms。也就是说：字节拿回来之后
//    的处理几乎免费，时间全花在「把字节从宿主搬进 wasm 线性内存」。
//
// 2. **根因是逐字节 FFI。** `x/fs` 的 `fs_wasm.mbt`：
//        fn byte_array_from_extern(e) {
//          let handle = begin_read_byte_array(e)
//          while true {
//            let ch = byte_array_read_byte(handle)   // ← 每字节一次 FFI
//            ...
//            buf.push(ch.to_byte())
//          }
//        }
//    8 MB 就是 800 万次跨边界调用 + 800 万次 `Array[Byte].push`。
//    js 后端直接 `extern "js" fn content(self) -> Bytes`，一次拿到，
//    所以 5 ms。
//
// 3. **换 API 绕不过去。** `read_file_to_string` 内部就是
//    `to_utf8_string(read_file_to_bytes(...))`，两条路都走同一个
//    `byte_array_from_extern`。实测 string 8257 vs bytes 8840 —— 差异在
//    噪声范围内，`read_file_to_string` 甚至略快（少一次中间 `Bytes` 的
//    分配）。**本仓无法在自己的代码里消除它**，只能记录 + 上报。
//
// 影响面：copybook / recall / lincheck / bitnum / ltcode 五个 CLI 的所有
// 读文件路径。凡是输入超过约 1 MB 的用法，wasm 后端都比 js 慢一个数量级
// 以上；而 `preferred_target = "wasm"` 写在五个 `moon.mod` 里。
//
// 可行绕行（不改上游）：需要处理大输入时用 `--target js` 跑；或等上游把
// `byte_array_from_extern` 改成批量拷贝（`XExternByteArray` 已经有
// `finish_create_byte_array` 这类批量原语，缺的只是反向的那一个）。
