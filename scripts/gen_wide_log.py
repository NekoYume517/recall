"""生成「宽分布」基准日志：间隔覆盖 1..10000 天（步进 1/64 天）。

为什么需要它：`bench/data/log-*.jsonl` 的间隔只有 1..30 天，于是
`retention_curve` 的 max_elapsed ≈ 30，桶宽 30/n——10000 桶时每桶 0.003 天，
绝大多数桶是空的。宽分布让**每个桶都有样本**，从而把「归桶 + 末桶上界 +
标签精度」全部走到。

硬约束（与 gen_bench_log.py 相同）：
1. `elapsed_days` 严格等于相邻事件时间戳差 / 86400。为此间隔取 k/64 天——
   k/64 在二进制浮点里精确可表示，且 k*1350 秒是整数。
2. 确定性（无随机）。
"""

import argparse
import os

BASE = 1700000000


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--events", type=int, default=120000)
    ap.add_argument("--cards", type=int, default=2000)
    ap.add_argument("--max-days-k", type=int, default=640000, help="间隔上界 ×64")
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    cards = args.cards
    last = [BASE] * cards
    seen = [0] * cards
    os.makedirs(os.path.dirname(os.path.abspath(args.out)) or ".", exist_ok=True)
    with open(args.out, "w", encoding="utf-8", newline="\n") as fh:
        for i in range(args.events):
            c = i % cards
            first = seen[c] == 0
            k = 0 if first else 64 + (i * 7) % args.max_days_k
            gap = k / 64.0
            ts = last[c] + int(round(gap * 86400))
            due = ts if first else last[c] + int(round(gap * 86400 * 0.5))
            g = 0 if first else (0 if (i % 9) == 0 else 3)
            if gap == int(gap):
                txt = str(int(gap))
            else:
                txt = ("%.6f" % gap).rstrip("0").rstrip(".")
            fh.write(
                '{"card_id":"c%d","reviewed_at":%d,"due_at":%d,"grade":%d,"elapsed_days":%s}\n'
                % (c, ts, due, g, txt)
            )
            last[c] = ts
            seen[c] += 1
    size = os.path.getsize(args.out)
    print("wrote %s: %d events, %d bytes (%.1f MB)" % (args.out, args.events, size, size / 1048576.0))


if __name__ == "__main__":
    main()
