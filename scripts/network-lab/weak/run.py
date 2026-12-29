# /// script
# requires-python = ">=3.11"
# dependencies = ["aioquic==1.2.0"]
# ///
import argparse
import asyncio
import csv
import json
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True
from network import Edge, certificates

from build import build

CASES = [
    "normal",
    "home",
    "fanout",
    "rtt500",
    "rtt1000",
    "rtt1500",
    "loss1",
    "loss3",
    "loss5",
    "loss10",
    "burst1000",
    "burst3000",
    "burst5000",
    "down",
    "both-down",
    "stall",
    "both-stall",
    "slow-origin",
    "stale",
    "partial",
    "flip",
    "typing",
    "cancel",
    "idle",
]
POLICIES = [
    "current",
    "short:2000",
    "short:3000",
    "short:5000",
    "hedge:500",
    "hedge:1000",
    "hedge:1500",
    "hedge:2000",
    "adaptive",
    "reuse",
    "fresh",
    "switch",
    "both",
]
CROSS_CASES = ["cross-normal", "cross-drop"]
EXTRA = [
    "interactive",
    "no-retry",
    "single",
    "post",
    "range",
    "distinct",
    "leader",
    "split",
    "limit-one",
    "no-pipewait",
    "budget:2000",
    "budget:3000",
    "budget:5000",
]


def followup():
    for case in CROSS_CASES:
        for policy in ("current", "split", "limit-one", "no-pipewait"):
            yield case, policy
    for case in ("stale", "flip"):
        for policy in ("current", "distinct", "hedge:1000", "leader"):
            yield case, policy


def campaign():
    for case in CASES:
        yield case, "current"
        if case in ("normal", "stall", "down", "slow-origin", "rtt1500"):
            for policy in POLICIES[1:9]:
                yield case, policy
        if case in ("stale", "stall"):
            for policy in POLICIES[9:]:
                yield case, policy
        if case in (
            "partial",
            "both-stall",
            "flip",
            "both-down",
            "typing",
            "burst3000",
            "loss10",
            "fanout",
            "cancel",
            "stale",
        ):
            for policy in ("short:2000", "hedge:1000", "adaptive"):
                yield case, policy


async def trial(exe, config, case, policy, seed):
    loop = asyncio.get_running_loop()
    clock = {}
    edges = [Edge(label, case, seed, clock, config) for label in "AB"]
    try:
        for edge in edges:
            await loop.create_datagram_endpoint(lambda endpoint=edge: endpoint, local_addr=("127.0.0.1", 0))
        proc = await asyncio.create_subprocess_exec(
            exe,
            exe.parent / "ca.pem",
            *[str(e.port) for e in edges],
            case,
            policy,
            stdout=asyncio.subprocess.PIPE,
        )
        try:
            output, _ = await asyncio.wait_for(proc.communicate(), timeout=100)
        finally:
            if proc.returncode is None:
                proc.kill()
                await proc.wait()
        if proc.returncode:
            raise RuntimeError(f"{case}/{policy}: probe exited {proc.returncode}")
        run = json.loads(output)
        results = run["requests"]
        received = [r for edge in edges for r in edge.received]
        for m in results:
            expected_cancel = (
                case == "typing"
                and m["id"] in ("q0", "q1", "q2")
                or case == "cancel"
                and m["id"].startswith("q")
            )
            if expected_cancel != (m["outcome"] == "cancelled"):
                raise ValueError(f"{case}/{policy}: unexpected cancellation result: {m}")
            if m["outcome"] in ("A", "B"):
                if not any(r.startswith(m["id"] + ":" + m["outcome"]) for r in received):
                    raise ValueError(f"Missing server trace: {m}, {received}")
            elif m["id"] == "warm" or case in ("normal", "home", "fanout"):
                raise ValueError(f"{case}/{policy}: healthy control failed: {m}")
            if case == "both-down" and (received or m["outcome"] not in ("timedOut", "curlTimeout")):
                raise ValueError(f"{case}/{policy}: expected pre-request timeout: {m}, {received}")
            if policy == "interactive":
                attempts = m["attempts"]
                if len(attempts) > 2 or len(set(attempts)) != len(attempts):
                    raise ValueError(f"Exceeded autocomplete request budget or repeated address: {m}")
                if (
                    case in ("early-503", "late-503", "stall", "down", "flip", "stale")
                    and m["id"] == "q0"
                    and (m["outcome"] != "B" or attempts != ["A", "B"])
                ):
                    raise ValueError(f"{case}: backup did not recover the request: {m}")
                if case == "flip" and m["id"] == "after" and (m["outcome"] != "A" or attempts != ["B", "A"]):
                    raise ValueError(f"Reversed endpoints not recovered: {m}")
                if case == "slow-origin" and m["outcome"] != "A":
                    raise ValueError(f"Healthy slow primary interrupted: {m}")
            if policy in ("range", "post", "no-retry") and case == "slow-origin" and m["attempts"] != ["A"]:
                raise ValueError(f"Unexpected competing request: {m}")
            if (
                policy == "single" and case == "stale" and m["id"] == "q0"
                and (m["outcome"] != "A" or m["attempts"] != ["A", "A"] or "q0:A2" not in received)
            ):
                raise ValueError(f"Stale connection was not replaced: {m}, {received}")
            if (
                policy == "single" and case == "stale" and m["id"] == "after"
                and (m["outcome"] != "A" or m["attempts"] != ["A"] or "after:A2" not in received)
            ):
                raise ValueError(f"Stale connection selected again: {m}, {received}")
            if policy == "post" and case == "stall" and (m["attempts"] != ["A"] or len(received) != 1):
                raise ValueError(f"POST replayed after sending: {m}, {received}")
            if case == "deadline" and (m["outcome"] != "timedOut" or m["ms"] > 2000):
                raise ValueError(f"Deadline cancellation failed: {m}")
            if case == "both-stall" and (not received or m["outcome"] != "timedOut"):
                raise ValueError(f"{case}/{policy}: expected response timeout: {m}, {received}")
        return {
            "case": case,
            "policy": policy,
            "seed": seed,
            "requests": " ".join(
                f"{m['id']}:{m['outcome']}:{m['ms']}:{''.join(m['attempts'])}" for m in results
            ),
            "received": " ".join(received),
            "connections": sum(e.connections for e in edges),
            "packets": sum(e.packets for e in edges),
            "dropped": sum(e.drops for e in edges),
            "udp_bytes": sum(e.wire_bytes for e in edges),
            "cpu_ms": run["cpuMs"],
        }
    finally:
        for edge in edges:
            if hasattr(edge, "transport"):
                edge.server.close()


async def experiment(args, tmp):
    exe = await asyncio.to_thread(build, tmp)
    config = certificates(tmp)
    slots = asyncio.Semaphore(args.jobs)
    if args.campaign:
        pairs = list(campaign())
    elif args.followup:
        pairs = list(followup())
    else:
        pairs = [(c, p) for c in args.cases for p in args.policies]
    # A failed TLS control must stop the run before any fault cases are scheduled.
    control = await trial(exe, config, "normal", "current", args.seed)
    with args.output.open("x", newline="") as out:
        writer = csv.DictWriter(out, fieldnames=control.keys(), lineterminator="\n")
        writer.writeheader()

        async def one(case, policy, seed):
            async with slots:
                row = await trial(exe, config, case, policy, seed)
                writer.writerow(row)
                out.flush()
                print(case, policy, seed, row["requests"], row["received"], flush=True)

        async with asyncio.TaskGroup() as group:
            for rep in range(args.repeats):
                for case, policy in pairs[:: 1 if rep % 2 == 0 else -1]:
                    group.create_task(one(case, policy, args.seed + rep))
    print(f"{len(pairs) * args.repeats} trials saved to {args.output}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Loopback HTTP/3 fault lab for Pixiv NativeCurl")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument(
        "--cases", nargs="+", choices=CASES + CROSS_CASES + ["deadline", "early-503", "late-503"],
        default=["normal", "stall", "partial"],
    )
    parser.add_argument(
        "--policies", nargs="+", choices=POLICIES + EXTRA, default=["current", "short:2000", "hedge:1000"]
    )
    matrix = parser.add_mutually_exclusive_group()
    matrix.add_argument(
        "--campaign", action="store_true", help="use the prepared matrix instead of --cases/--policies"
    )
    matrix.add_argument(
        "--followup", action="store_true", help="measure endpoint selection and cross-origin queueing"
    )
    parser.add_argument("--repeats", type=int, default=1)
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--seed", type=int, default=2026)
    args = parser.parse_args()
    if args.output.exists() or not 1 <= args.jobs <= 16 or args.repeats < 1:
        parser.error("Use a new output path, 1..16 jobs and at least one repeat")
    with tempfile.TemporaryDirectory(prefix="h3-lab-") as folder:
        asyncio.run(experiment(args, Path(folder)))
