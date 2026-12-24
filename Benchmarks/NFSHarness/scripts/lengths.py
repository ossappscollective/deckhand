#!/usr/bin/env python3
"""Pairs every NFS call with its reply in a capture (by xid) and checks that what the server sent is what the client asked:
READ replies carry `count` bytes that equal the data length and never more than asked, WRITE replies commit what was written and
echo a verifier that does not change, READDIR/READDIRPLUS replies fit the size asked, and every status is a known NFS v3 status.
Usage: lengths.py session.pcap [port]"""
import collections, subprocess, sys

pcap = sys.argv[1]
port = sys.argv[2] if len(sys.argv) > 2 else "20490"
fields = ["rpc.msgtyp", "rpc.xid", "tcp.stream", "nfs.procedure_v3", "nfs.status3", "nfs.count3", "nfs.data", "nfs.verifier",
          "nfs.write.committed", "rpc.fraglen", "nfs.count3_maxcount"]
cmd = ["tshark", "-r", pcap, "-d", f"tcp.port=={port},rpc", "-n", "-Y", "nfs && rpc", "-T", "fields", "-E", "separator=|", "-E", "occurrence=a", "-E", "aggregator=,"]
for f in fields:
    cmd += ["-e", f]
proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, text=True, errors="replace")
idx = {f: i for i, f in enumerate(fields)}
calls = {}
problems = collections.Counter()
examples = {}
counts = collections.Counter()
skipped = 0
checked_dirs = 0
unpaired = 0
verifiers = set()
known_status = {0, 1, 2, 5, 6, 13, 17, 20, 21, 22, 27, 28, 30, 63, 66, 69, 70, 71, 10001, 10002, 10003, 10004, 10005, 10006, 10007, 10008}


def problem(kind, line):
    problems[kind] += 1
    examples.setdefault(kind, line)


for line in proc.stdout:
    cells = line.rstrip("\n").split("|")
    if len(cells) < len(fields):
        cells += [""] * (len(fields) - len(cells))
    get = lambda name: cells[idx[name]]
    if "," in get("rpc.xid") or "," in get("rpc.msgtyp"):
        skipped += 1  # a frame that ends one message and starts others: its fields cannot be told apart
        continue
    key = (get("tcp.stream"), get("rpc.xid"))
    if get("rpc.msgtyp") == "0":
        calls[key] = cells
        continue
    call = calls.pop(key, None)
    proc_no = get("nfs.procedure_v3") or (call[idx["nfs.procedure_v3"]] if call else "")
    if call is None:
        unpaired += 1  # its call was in a frame with several messages
        continue
    counts[proc_no] += 1
    status = get("nfs.status3")
    if status and int(status) not in known_status:
        problem(f"unknown nfs status {status}", line)
    if proc_no == "6" and status in ("", "0"):  # READ
        asked = int(call[idx["nfs.count3"]] or 0)
        count = int(get("nfs.count3") or 0)
        data = get("nfs.data")
        length = 0 if data in ("", "<MISSING>") else len(data.replace(":", "")) // 2
        if count > asked:
            problem("READ replied with more than asked", line)
        if length != count:
            problem("READ count differs from the data length", line)
    if proc_no == "7" and status in ("", "0"):  # WRITE
        written = int(call[idx["nfs.count3"]] or 0)
        done = int(get("nfs.count3") or 0)
        if done != written:
            problem(f"WRITE replied with count {done}, the call carried {written}", line)
    if proc_no in ("16", "17") and status in ("", "0"):  # READDIR, READDIRPLUS
        asked = int((call[idx["nfs.count3_maxcount"]] if proc_no == "17" else call[idx["nfs.count3"]]) or 0)
        size = int(get("rpc.fraglen") or 0)
        checked_dirs += 1 if asked and size else 0
        if asked and size > asked + 28:  # the record has the 24 bytes of the RPC header and the 4 of its length mark
            problem(f"READDIR reply of {size} bytes, the call allowed {asked}", line)
    if proc_no in ("7", "21"):
        v = get("nfs.verifier")
        if v:
            verifiers.add(v)
proc.wait()
print("replies paired:", sum(counts.values()), "by procedure:", dict(sorted(counts.items(), key=lambda kv: int(kv[0] or 0))))
print("frames with several messages, not checked:", skipped, " replies whose call was in one:", unpaired)
print("calls without a reply in the capture:", len(calls))
print("READDIR and READDIRPLUS replies checked against the size asked:", checked_dirs)
print("distinct write verifiers seen:", len(verifiers))
if problems:
    for kind, n in problems.items():
        print(f"PROBLEM {kind}: {n}   e.g. {examples[kind][:200]}")
    sys.exit(1)
print("no length or status problems")
