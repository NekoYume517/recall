///|
fn main {
  // 穷举 0..2000：验证 "c"+n 的 String < 序 == 数值序
  let n = 2000
  let id = Array::make(n, "")
  for i in 0..<n {
    id[i] = "c" + i.to_string()
  }
  let mut bad = 0
  for i in 0..<n {
    for j in 0..<n {
      let lt = id[i] < id[j]
      let numeric = i < j
      if lt != numeric {
        if bad < 5 {
          println("DIFF i=\{i} j=\{j} lt=\{lt} num=\{numeric}")
        }
        bad = bad + 1
      }
    }
  }
  println("bad=" + bad.to_string())
}
