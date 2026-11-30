// 直接锁定公开间隔函数在最大 repetitions 时仍采用成熟卡的几何分支。

///|
test "SM-2 最大 repetitions 仍走成熟卡间隔分支" {
  assert_eq(sm2_next_interval(100.0, 2.5, 2147483647, Grade::Good), 250.0)
}
