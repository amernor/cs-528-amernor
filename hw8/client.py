#!/usr/bin/env python3
"""
HW8 client: sends the same requests as the HW3 http-client and prints the
X-Zone header each response carries (the zone of the VM that served it).

Requests match what the provided client sends (captured in HW5):
  GET /pages/<0..max-index>.html  with headers
  X-country, X-client-IP, X-gender, X-age, X-income, X-time

One request per --interval seconds (default 1). Every request opens a NEW
TCP connection: the passthrough load balancer picks a backend per
connection, so reusing one connection would pin every request to one VM.

Output, one line per request:
  2026-11-19T15:04:05.123Z  #12  200  us-central1-a   41 ms  /pages/77.html
  2026-11-19T15:04:06.120Z  #13  ERR  -               3 ms   ConnectionRefusedError: ...
With --csv, the same rows go to a CSV file (used by analyze.py). Ctrl-C (or
SIGTERM, or --count reached) prints the requests per zone.

Stdlib only:  python3 client.py --host <LB_IP> [--port 8080] [--csv out.csv]
"""
import argparse
import csv
import datetime
import http.client
import random
import signal
import sys
import time
from collections import Counter

COUNTRIES = [
    "Afghanistan", "Albania", "Algeria", "Andorra", "Angola", "Antigua and Barbuda",
    "Argentina", "Armenia", "Australia", "Austria", "Azerbaijan", "Bahamas", "Bahrain",
    "Bangladesh", "Barbados", "Belarus", "Belgium", "Belize", "Benin", "Bhutan",
    "Bolivia", "Bosnia and Herzegovina", "Botswana", "Brazil", "Brunei", "Bulgaria",
    "Burkina Faso", "Burundi", "Cabo Verde", "Cambodia", "Cameroon", "Canada",
    "Central African Republic", "Chad", "Chile", "China", "Colombia", "Comoros",
    "Congo, Democratic Republic of the", "Congo, Republic of the", "Costa Rica",
    "Cote dIvoire", "Croatia", "Cuba", "Cyprus", "Czechia", "Denmark", "Djibouti",
    "Dominica", "Dominican Republic", "Ecuador", "Egypt", "El Salvador",
    "Equatorial Guinea", "Eritrea", "Estonia", "Eswatini", "Ethiopia", "Fiji",
    "Finland", "France", "Gabon", "Gambia", "Georgia", "Germany", "Ghana", "Greece",
    "Grenada", "Guatemala", "Guinea", "Guinea-Bissau", "Guyana", "Haiti", "Honduras",
    "Hungary", "Iceland", "India", "Indonesia", "Iran", "Iraq", "Ireland", "Israel",
    "Italy", "Jamaica", "Japan", "Jordan", "Kazakhstan", "Kenya", "Kiribati", "Kosovo",
    "Kuwait", "Kyrgyzstan", "Laos", "Latvia", "Lebanon", "Lesotho", "Liberia", "Libya",
    "Liechtenstein", "Lithuania", "Luxembourg", "Madagascar", "Malawi", "Malaysia",
    "Maldives", "Mali", "Malta", "Marshall Islands", "Mauritania", "Mauritius",
    "Mexico", "Micronesia", "Moldova", "Monaco", "Mongolia", "Montenegro", "Morocco",
    "Mozambique", "Myanmar", "Namibia", "Nauru", "Nepal", "Netherlands",
    "New Zealand", "Nicaragua", "Niger", "Nigeria", "North Korea", "North Macedonia",
    "Norway", "Oman", "Pakistan", "Palau", "Palestine", "Panama", "Papua New Guinea",
    "Paraguay", "Peru", "Philippines", "Poland", "Portugal", "Qatar", "Romania",
    "Russia", "Rwanda", "Saint Kitts and Nevis", "Saint Lucia",
    "Saint Vincent and the Grenadines", "Samoa", "San Marino",
    "Sao Tome and Principe", "Saudi Arabia", "Senegal", "Serbia", "Seychelles",
    "Sierra Leone", "Singapore", "Slovakia", "Slovenia", "Solomon Islands", "Somalia",
    "South Africa", "South Korea", "South Sudan", "Spain", "Sri Lanka", "Sudan",
    "Suriname", "Sweden", "Switzerland", "Syria", "Taiwan", "Tajikistan", "Tanzania",
    "Thailand", "Timor-Leste", "Togo", "Tonga", "Trinidad and Tobago", "Tunisia",
    "Turkey", "Turkmenistan", "Tuvalu", "Uganda", "Ukraine",
    "United Arab Emirates (UAE)", "United Kingdom", "United States of America (USA)",
    "Uruguay", "Uzbekistan", "Vanuatu", "Vatican City (Holy See)", "Venezuela",
    "Vietnam", "Yemen", "Zambia", "Zimbabwe",
]
GENDERS = ["Male", "Female"]
AGES = ["0-16", "17-25", "26-35", "36-45", "46-55", "56-65", "66-75", "76+"]
INCOMES = ["0-10k", "10k-20k", "20k-40k", "40k-60k", "60k-100k", "100k-150k",
           "150k-250k", "250k+"]

CSV_FIELDS = ["seq", "time_iso", "epoch", "status", "zone", "latency_ms", "path", "error"]


def make_request(rng, max_index):
    day = datetime.date.today().isoformat()
    path = f"/pages/{rng.randint(0, max_index)}.html"
    headers = {
        "X-country": rng.choice(COUNTRIES),
        "X-client-IP": ".".join(str(rng.randint(1, 254)) for _ in range(4)),
        "X-gender": rng.choice(GENDERS),
        "X-age": rng.choice(AGES),
        "X-income": rng.choice(INCOMES),
        "X-time": f"{day} {rng.randint(0, 23):02d}:00:00",
    }
    return path, headers


def send(host, port, path, headers, timeout):
    """One request on a fresh connection -> (status, zone, error)."""
    conn = http.client.HTTPConnection(host, port, timeout=timeout)
    try:
        conn.request("GET", path, headers={**headers, "Connection": "close"})
        resp = conn.getresponse()
        resp.read()
        return resp.status, resp.getheader("X-Zone", "-"), ""
    except Exception as e:  # refused / reset / timeout while a backend is down
        return "ERR", "-", f"{type(e).__name__}: {e}"
    finally:
        conn.close()


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--host", required=True, help="load balancer IP (or any server)")
    ap.add_argument("--port", type=int, default=8080)
    ap.add_argument("--interval", type=float, default=1.0, help="seconds between requests")
    ap.add_argument("--count", type=int, default=0, help="stop after N requests (0 = until Ctrl-C)")
    ap.add_argument("--timeout", type=float, default=2.0, help="per-request timeout, seconds")
    ap.add_argument("--max-index", type=int, default=11999, help="highest page number requested")
    ap.add_argument("--seed", type=int, default=None)
    ap.add_argument("--csv", help="also write every request to this CSV file")
    args = ap.parse_args()

    rng = random.Random(args.seed)
    zones, statuses = Counter(), Counter()
    out = None
    if args.csv:
        out = open(args.csv, "w", newline="")
        writer = csv.DictWriter(out, fieldnames=CSV_FIELDS)
        writer.writeheader()

    stop = False

    def on_signal(*_):
        nonlocal stop
        stop = True

    signal.signal(signal.SIGINT, on_signal)
    signal.signal(signal.SIGTERM, on_signal)

    print(f"Sending 1 request every {args.interval:g}s to http://{args.host}:{args.port} "
          f"(Ctrl-C to stop)", flush=True)
    start = time.monotonic()
    seq = 0
    while not stop and (args.count == 0 or seq < args.count):
        seq += 1
        path, headers = make_request(rng, args.max_index)
        sent_at = time.time()
        t0 = time.monotonic()
        status, zone, error = send(args.host, args.port, path, headers, args.timeout)
        latency = (time.monotonic() - t0) * 1000
        iso = datetime.datetime.fromtimestamp(sent_at, datetime.timezone.utc) \
            .isoformat(timespec="milliseconds").replace("+00:00", "Z")

        zones[zone if status != "ERR" else "ERROR"] += 1
        statuses[status] += 1
        detail = error if error else path
        print(f"{iso}  #{seq:<4} {status!s:<4} {zone:<15} {latency:5.0f} ms  {detail}", flush=True)
        if out:
            writer.writerow({"seq": seq, "time_iso": iso, "epoch": f"{sent_at:.3f}",
                             "status": status, "zone": zone, "latency_ms": f"{latency:.1f}",
                             "path": path, "error": error})
            out.flush()

        # keep a fixed 1/s schedule even when a request times out
        next_at = start + seq * args.interval
        while not stop and (left := next_at - time.monotonic()) > 0:
            time.sleep(min(0.05, left))

    if out:
        out.close()
    total = sum(zones.values())
    print(f"\n{total} requests", flush=True)
    for zone, n in sorted(zones.items()):
        print(f"  {zone:<15} {n:5d}  ({n / total:.1%})", flush=True)
    print("  status codes: " + ", ".join(f"{k}={v}" for k, v in sorted(statuses.items(), key=str)))


if __name__ == "__main__":
    sys.exit(main())
