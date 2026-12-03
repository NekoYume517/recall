"""生成 recall 的基准日志（10k / 100k / 1M 事件）。

与 `gen_reviews.py` 的区别：那个脚本为 DEMO 造「真实感」样本（评分由遗忘曲线
抽样），本脚本为**基准测试**造样本——目标只有一个：同样的字节量、同样的字段
形状，让 before/after 可以在同一份输入上逐毫秒比较。

硬约束（与 API.md §2 / §6 的口径一致）：

1. `elapsed_days` 必须**严格等于**相邻事件 `reviewed_at` 之差 / 86400。
   replay 用时间戳算间隔，curve/stats 用字段；两者算出不同数就会互相矛盾。
2. 确定性：固定 seed 的 LCG，同一 `--events` 永远产出同一份字节。
3. 字段形状与 `examples/reviews.jsonl` 一致（键序固定、数字不带指数）。

用法：
    python scripts/gen_bench_log.py --events 10000  --cards 1000  --out bench/data/log-10k.jsonl
    python scripts/gen_bench_log.py --events 100000 --cards 10000 --out bench/data/log-100k.jsonl
    python scripts/gen_bench_log.py --events 1000000 --cards 100000 --out bench/data/log-1m.jsonl
"""

import argparse
import os

SECONDS_PER_DAY = 86400
BASE = 1700000000


class LCG:
    def __init__(self, seed: int):
        self.state = seed & 0x7FFFFFFF

    def next(self) -> int:
        self.state = (self.state * 1103515245 + 12345) & 0x7FFFFFFF
        return self.state

    def unit(self) -> float:
        return self.next() / 2147483648.0


def grade_for(r: float) -> int:
    """与 gen_reviews.py 同一套采样：R 越高越容易给高分。"""
    if r < 0.35:
        return 0
    if r < 0.55:
        return 1
    if r < 0.80:
        return 3
    return 5


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--events", type=int, required=True)
    ap.add_argument("--cards", type=int, default=0)
    ap.add_argument("--seed", type=int, default=20240101)
    ap.add_argument(
        "--frac",
        action="store_true",
        help="间隔取 1 + (i %% 30000)/1000 的千分位步进（让 curve 的桶全部非空）",
    )
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    n = args.events
    cards = args.cards if args.cards > 0 else max(1, n // 10)
    rng = LCG(args.seed)

    last_ts = [BASE] * cards          # 每张卡上一次复习时刻
    seen = [0] * cards                # 每张卡已有事件数

    os.makedirs(os.path.dirname(os.path.abspath(args.out)) or ".", exist_ok=True)
    written = 0
    with open(args.out, "w", encoding="utf-8", newline="\n") as fh:
        for i in range(n):
            c = i % cards
            first = seen[c] == 0
            # 间隔按 1..30 天循环，另加 0.5 天的小数档（覆盖浮点格式化路径）
            gap_days = (1 + (rng.next() % 30)) + (0.5 if (i % 11) == 0 else 0.0)
            if args.frac:
                # 1/64 天的整数倍：k/64 在二进制浮点里**精确可表示**，且
                # k*1350 秒是整数 ⇒ `elapsed_days` 与时间戳差 / 86400 逐位相等
                # （硬约束 1 不能被这条模式破掉）。k ∈ [64, 2048] 即 1..32 天，
                # 1985 个不同取值，1000 桶时每桶都有样本。
                k = 64 + (i * 37) % 1985
                gap_days = k / 64.0
            if first:
                gap_days = 0.0
            reviewed_at = last_ts[c] + int(round(gap_days * SECONDS_PER_DAY))
            # due_at：计划值围绕「上次复习 + 半个间隔」抖动，可正可负，
            # 覆盖 replay 的 `planned > 0` 门槛与负计划事件。
            if first:
                due_at = reviewed_at
            else:
                planned = int(round(gap_days * SECONDS_PER_DAY * 0.5))
                due_at = last_ts[c] + planned + ((i % 5) - 2) * SECONDS_PER_DAY
            g = 0 if first else grade_for(rng.unit())
            elapsed = gap_days
            if elapsed == int(elapsed):
                elapsed_text = str(int(elapsed))
            else:
                # k/64 的小数位最多 6 位且可精确表示；写成最短形态，
                # 让 MoonBit 侧 round 回同一个 Double（无精度损失）。
                elapsed_text = ("%.6f" % elapsed).rstrip("0").rstrip(".")
            fh.write(
                '{"card_id":"c%d","reviewed_at":%d,"due_at":%d,"grade":%d,"elapsed_days":%s}\n'
                % (c, reviewed_at, due_at, g, elapsed_text)
            )
            last_ts[c] = reviewed_at
            seen[c] += 1
            written += 1

    size = os.path.getsize(args.out)
    print(
        "wrote %s: %d events, %d cards, %d bytes (%.1f MB)"
        % (args.out, written, cards, size, size / 1048576.0)
    )


if __name__ == "__main__":
    main()