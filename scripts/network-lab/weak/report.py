"""Aggregate lab trials; count failures in deadlines, never as successful latency samples."""

import argparse
import csv
import math
import sys
from collections import defaultdict
from statistics import median


def percentile(values, p):
    if not values:
        return ""
    return sorted(values)[math.ceil(p * len(values)) - 1]


def summarize(rows):
    times, success = [], []
    submitted = received = 0
    for row in rows:
        for item in row["requests"].split():
            name, outcome, ms, attempts = item.split(":")
            if name == "warm" or outcome == "cancelled":
                continue
            times.append(int(ms))
            submitted += len(attempts)
            received += sum(r.startswith(name + ":") for r in row["received"].split())
            if outcome in ("A", "B"):
                success.append(int(ms))
    return dict(
        trials=len(rows),
        n=len(times),
        ok=len(success),
        **{f"within_{s}s": sum(ms <= 1000 * s for ms in success) for s in (1, 3, 5)},
        end_ms=median(times),
        ok_ms=median(success) if success else "",
        p95_ms=percentile(success, 0.95),
        p99_ms=percentile(success, 0.99),
        attempts=submitted,
        server_requests=received,
        **{k: round(median(float(r[k]) for r in rows), 2) for k in ("connections", "udp_bytes", "cpu_ms")},
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("csv", type=argparse.FileType())
    parser.add_argument("--cases", nargs="+")
    parser.add_argument("--policies", nargs="+")
    parser.add_argument(
        "--request", help="filter logical requests (q0, q1, after); CPU/bytes still cover the full trial"
    )
    args = parser.parse_args()
    groups = defaultdict(list)
    for row in csv.DictReader(args.csv):
        if args.cases and row["case"] not in args.cases:
            continue
        if args.policies and row["policy"] not in args.policies:
            continue
        if args.request:
            row["requests"] = " ".join(
                item for item in row["requests"].split() if item.startswith(args.request + ":")
            )
            if not row["requests"] or args.request == "warm" or ":cancelled:" in row["requests"]:
                continue
        groups[row["case"], row["policy"]].append(row)
    if not groups:
        parser.error("No matching samples")
    writer = None
    for (case, policy), rows in sorted(groups.items()):
        result = dict(case=case, policy=policy, **summarize(rows))
        if writer is None:
            writer = csv.DictWriter(sys.stdout, fieldnames=result.keys(), lineterminator="\n")
            writer.writeheader()
        writer.writerow(result)


if __name__ == "__main__":
    main()
