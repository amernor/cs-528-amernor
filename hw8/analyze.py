#!/usr/bin/env python3
"""
Turns one failover-test.sh run into the numbers for the report.

Reads <run-dir>/client.csv (one row per client request), events.csv
(kill / start / listening, epoch seconds taken on the victim VM) and
health.csv (what the LB reported, polled ~every 2s), and prints:

  - requests per zone while both VMs were up (the ratio)
  - failover:  errors seen after the kill; time from the kill to the last
               error = how long clients were hurt until the LB rerouted
  - recovery:  time from `systemctl start` (and from the moment the server
               was listening) to the first response from the victim zone
  - the same transitions as reported by the LB's own health state

The client sends 1 request/s and the LB picks a backend per connection, so
the client-side times have ~1-2 s resolution.

Usage: python3 analyze.py <run-dir> --victim-zone us-central1-a
"""
import argparse
import csv
import datetime
import os
from collections import Counter


def hms(epoch):
    return datetime.datetime.fromtimestamp(epoch, datetime.timezone.utc).strftime("%H:%M:%S.%f")[:-3]


def ratio(rows, label):
    ok = [r for r in rows if r["status"] != "ERR"]
    errs = len(rows) - len(ok)
    counts = Counter(r["zone"] for r in ok)
    print(f"{label}: {len(rows)} requests, {errs} errors")
    for zone, n in sorted(counts.items()):
        print(f"    {zone:<15} {n:5d}  ({n / len(ok):.1%} of successful)")
    return counts


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("run_dir")
    ap.add_argument("--victim-zone", required=True)
    args = ap.parse_args()
    victim = args.victim_zone

    with open(os.path.join(args.run_dir, "client.csv")) as f:
        rows = [dict(r, epoch=float(r["epoch"])) for r in csv.DictReader(f)]
    with open(os.path.join(args.run_dir, "events.csv")) as f:
        ev = {r["event"]: float(r["epoch"]) for r in csv.DictReader(f) if r["epoch"]}
    health = []
    hpath = os.path.join(args.run_dir, "health.csv")
    if os.path.exists(hpath):
        with open(hpath) as f:
            health = [dict(r, epoch=float(r["epoch"])) for r in csv.DictReader(f)]

    kill, start = ev["kill"], ev["start"]
    listening = ev.get("listening")
    victim_vm = "hw8-web-" + victim.rsplit("-", 1)[-1]

    print(f"Run {os.path.basename(args.run_dir.rstrip('/'))}   victim {victim_vm} ({victim})")
    print(f"  kill (systemctl stop returned)  {hms(kill)} UTC")
    print(f"  start (systemctl start issued)  {hms(start)} UTC")
    if listening:
        print(f"  server listening again          {hms(listening)} UTC  (+{listening - start:.1f} s)")
    print()

    # --- ratio while both are healthy ---
    before = [r for r in rows if r["epoch"] < kill]
    ratio(before, "Both VMs up, before the kill")
    first_back = next((r for r in rows if r["epoch"] >= start and r["zone"] == victim), None)
    if first_back:
        after = [r for r in rows if r["epoch"] >= first_back["epoch"]]
        ratio(after, "Both VMs up, after recovery")
        ratio(before + after, "Both VMs up, combined")
    print()

    # --- failover ---
    down = [r for r in rows if kill <= r["epoch"] < start]
    errs = [r for r in down if r["status"] == "ERR"]
    to_victim = [r for r in down if r["zone"] == victim]
    print("FAILOVER (victim down)")
    ratio(down, "  while down")
    if errs:
        print(f"  first error {hms(errs[0]['epoch'])}  (+{errs[0]['epoch'] - kill:.1f} s after kill)")
        print(f"  last error  {hms(errs[-1]['epoch'])}  (+{errs[-1]['epoch'] - kill:.1f} s after kill)")
        nxt = next((r for r in down if r["epoch"] > errs[-1]["epoch"]), None)
        if nxt:
            print(f"  from {hms(nxt['epoch'])} (+{nxt['epoch'] - kill:.1f} s) every request "
                  f"was served by {nxt['zone']}")
        print(f"  => clients saw errors for up to {errs[-1]['epoch'] - kill:.1f} s after the kill "
              f"({len(errs)} failed requests)")
        kinds = Counter(r["error"].split(":")[0] for r in errs)
        print("     error types: " + ", ".join(f"{k} x{v}" for k, v in kinds.items()))
    else:
        print("  => no client errors after the kill")
    if to_victim:
        print(f"  WARNING: {len(to_victim)} responses still came from {victim} after the kill")

    # --- recovery ---
    print("\nRECOVERY (victim restarted)")
    if first_back:
        print(f"  first response from {victim}  {hms(first_back['epoch'])}")
        print(f"  => {first_back['epoch'] - start:.1f} s after systemctl start", end="")
        if listening:
            print(f", {first_back['epoch'] - listening:.1f} s after the server was listening", end="")
        print()
    else:
        print(f"  => no response from {victim} after the restart")

    # --- what the LB itself reported ---
    vh = [h for h in health if h["instance"] == victim_vm]
    if vh:
        print("\nLB HEALTH STATE (gcloud get-health, polled ~2 s)")
        unhealthy = next((h for h in vh if h["epoch"] >= kill and h["state"] != "HEALTHY"), None)
        healthy = next((h for h in vh if h["epoch"] >= start and h["state"] == "HEALTHY"), None)
        if unhealthy:
            print(f"  {victim_vm} first reported {unhealthy['state']} at {hms(unhealthy['epoch'])} "
                  f"(+{unhealthy['epoch'] - kill:.1f} s after kill)")
        if healthy:
            print(f"  {victim_vm} first reported HEALTHY at {hms(healthy['epoch'])} "
                  f"(+{healthy['epoch'] - start:.1f} s after start"
                  + (f", +{healthy['epoch'] - listening:.1f} s after listening" if listening else "")
                  + ")")

    print("\nOverall")
    ratio(rows, "  whole run")


if __name__ == "__main__":
    main()
