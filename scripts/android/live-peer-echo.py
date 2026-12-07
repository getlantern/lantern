"""Echo on emulator-host loopback or verify the completed wire evidence."""
import argparse
import itertools
import json
import re
import socketserver
import threading


connection_ids = itertools.count(1)
log_lock = threading.Lock()


def record(**fields):
    with log_lock:
        print(json.dumps(fields), flush=True)


class Echo(socketserver.StreamRequestHandler):
    def handle(self):
        connection = next(connection_ids)
        self.request.settimeout(180)
        while line := self.rfile.readline(513):
            if len(line) > 512 or not line.endswith(b"\n"):
                return
            nonce = line.decode("ascii").rstrip("\n")
            record(connection=connection, port=self.client_address[1], nonce=nonce)
            self.wfile.write(line)


def verify(path):
    phases = {}
    with open(path) as evidence:
        for row in map(json.loads, evidence):
            if "nonce" not in row:
                continue
            match = re.fullmatch(r"(.+)-([0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})", row["nonce"])
            if not match or match[1] in phases:
                raise ValueError(f"unexpected or duplicate nonce: {row}")
            phases[match[1]] = row["connection"]
    required = {"before-consent", "vpn-up", "cellular-vpn-up", "wifi-restored-vpn-up", "vpn-down"}
    missing = required - phases.keys()
    if missing:
        raise ValueError(f"missing authenticated handover probes: {sorted(missing)}")
    for before, after in [("ongoing-before-consent", "ongoing-vpn-up"),
                          ("ongoing-restored-wifi-before-vpn-down", "ongoing-vpn-down")]:
        first, last = phases[before], phases[after]
        if first != last:
            raise ValueError(f"{before} and {after} used different TCP connections: {first}, {last}")
        print(f"Host verified TCP connection {first} for {before} and {after}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--verify", metavar="JSONL")
    args = parser.parse_args()
    if args.verify:
        verify(args.verify)
    else:
        with socketserver.ThreadingTCPServer(("127.0.0.1", 19397), Echo) as server:
            record(ready=True)
            server.serve_forever()
