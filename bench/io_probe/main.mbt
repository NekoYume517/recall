///|
#cfg(not(target="js"))
let argv_prefix : Int32 = 1

///|
#cfg(target="js")
let argv_prefix : Int32 = 2

///|
fn main {
  let argv = @env.args()
  let rest : Array[String] = []
  let mut i = argv_prefix
  while i < argv.length() {
    rest.push(argv[i])
    i = i + 1
  }
  if rest.length() == 0 {
    println("用法: io_probe <file>")
    return
  }
  let path = rest[0]
  // A: read_file_to_string
  let t0 = @cbench.monotonic_clock_start()
  let s = Some(@fs.read_file_to_string(path)) catch { _ => None }
  let a = @cbench.monotonic_clock_end(t0) / 1000.0
  // B: read_file_to_bytes
  let t1 = @cbench.monotonic_clock_start()
  let bts = Some(@fs.read_file_to_bytes(path)) catch { _ => None }
  let b = @cbench.monotonic_clock_end(t1) / 1000.0
  // C: bytes + utf8.decode_lossy
  let t2 = @cbench.monotonic_clock_start()
  let dec = match bts {
    Some(v) => @utf8.decode_lossy(v)
    None => ""
  }
  let c = @cbench.monotonic_clock_end(t2) / 1000.0
  let slen = match s {
    Some(v) => v.length()
    None => -1
  }
  println(
    "IO\tstring_ms=" +
    fmt(a) +
    "\tbytes_ms=" +
    fmt(b) +
    "\tdecode_ms=" +
    fmt(c) +
    "\tstring_len=" +
    slen.to_string() +
    "\tdecoded_len=" +
    dec.length().to_string(),
  )
}

///|
fn fmt(x : Double) -> String {
  let scaled = @math.round(x * 1000.0).to_int64()
  (scaled / 1000L).to_string() + "." + pad3(scaled % 1000L)
}

///|
fn pad3(v : Int64) -> String {
  let s = v.to_string()
  if s.length() == 1 {
    "00" + s
  } else if s.length() == 2 {
    "0" + s
  } else {
    s
  }
}
