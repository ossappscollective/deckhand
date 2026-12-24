#!/bin/bash
# What a Linux client does when the server dies or freezes under it (safe: the client is a container, never this Mac's kernel).
# Run on the Mac, from Benchmarks/NFSHarness, with the container up (docker run `dhnfs`, see ../README.md).
# Starts and kills its own harness on the port, so nothing else may be serving it.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
# the same folders as the README's `S` and `B` (all below .scratch, which the harness serves from by default)
SCRATCH=${SCRATCH:-$PWD/.scratch/linux}
HARNESS=${HARNESS:-$PWD/.scratch/build/release/NFSHarness}
ADDRESS=${ADDRESS:-192.168.139.3}; PORT=${PORT:-20490}; NAME=${NAME:-dhnfs}
LOGS=$SCRATCH/logs; mkdir -p "$LOGS" "$SCRATCH/staging"
MOUNT="mount -t nfs -o vers=3,proto=tcp,port=$PORT,mountport=$PORT,nolock,soft,timeo=50,retrans=2,rsize=1048576,wsize=1048576 $ADDRESS:/ /mnt/d"
HP=0
c() { docker exec "$NAME" bash -c "$*"; }

start() {
  "$HARNESS" --root "$SCRATCH/serve" --address "$ADDRESS" --port "$PORT" --staging "$SCRATCH/staging" > "$LOGS/failure-harness.out" 2>> "$LOGS/failure-harness.err" &
  HP=$!
  for _ in $(seq 50); do grep -q READY "$LOGS/failure-harness.out" 2>/dev/null && return; sleep 0.2; done
  echo "harness did not start"; exit 1
}
now() { python3 -c 'import time; print(time.time())'; }

# a paced writer (scripts/slowwriter.py) is certainly in the middle of its file when the server is killed or frozen
writer() { c "rm -f /tmp/$1.out; (python3 /scripts/slowwriter.py /mnt/d/crash/$1 $2 > /tmp/$1.out 2>&1 &) "; }
result() { for _ in $(seq 150); do c "test -s /tmp/$1.out" 2>/dev/null && break; sleep 1; done; c "cat /tmp/$1.out"; }

echo "=== 1. kill -9 of the server in the middle of a write (a paced writer for 60 s, server killed after 2 s)"
: > "$LOGS/failure-harness.out"; start
c "umount -f /mnt/d 2>/dev/null; mkdir -p /mnt/d; $MOUNT && mkdir -p /mnt/d/crash"
writer w1 60; sleep 2; T0=$(date +%s); kill -9 $HP; wait $HP 2>/dev/null; echo "server killed (SIGKILL)"
echo "writer: $(result w1)   (ran $(( $(date +%s) - T0 )) s after the kill)"
echo "--- a new server on the same port (new instance, new handles)"
: > "$LOGS/failure-harness.out"; start
echo "old root handle: $(c 'ls /mnt/d 2>&1 | head -2 | tr "\n" " "')"
echo "stat of an old file: $(c 'stat /mnt/d/seed 2>&1 | head -2 | tr "\n" " "')"
echo "cd into an old directory: $(c 'cd /mnt/d/crash 2>&1')"
c "umount /mnt/d 2>&1 || umount -l /mnt/d"
c "$MOUNT" && echo "remounted: $(c 'ls /mnt/d | tr "\n" " "')"
echo "the partial file on the served folder: $(ls -la "$SCRATCH/serve/crash/" 2>&1 | grep ' w1' | tr -s ' ')"
echo "can write again: $(c 'echo ok > /mnt/d/crash/after && cat /mnt/d/crash/after')"

echo "=== 2. kill -9 of the server in the middle of a read of a 1 GiB file"
c "rm -f /tmp/r.status; (dd if=/mnt/d/seed/special/sparse-1g of=/dev/null bs=1M iflag=direct 2> /tmp/r.err; echo \$? > /tmp/r.status) >/dev/null 2>&1 &"
sleep 0.15; kill -9 $HP; wait $HP 2>/dev/null
for _ in $(seq 120); do c "test -f /tmp/r.status" 2>/dev/null && break; sleep 1; done
echo "dd exit status: $(c 'cat /tmp/r.status')  said: $(c 'tail -1 /tmp/r.err')"
: > "$LOGS/failure-harness.out"; start
echo "old handle after restart: $(c 'ls /mnt/d/seed 2>&1 | head -1')"
c "umount /mnt/d 2>&1 || umount -l /mnt/d"; c "$MOUNT" && echo "remounted: $(c 'ls /mnt/d | tr "\n" " "')"

echo "=== 3. server frozen (SIGSTOP) 40 s in the middle of a write (soft mount, timeo=5 s, retrans=2), then resumed"
writer w3 60; sleep 2; kill -STOP $HP; echo "server stopped"
sleep 40
echo "writer after 40 s frozen: $(c 'cat /tmp/w3.out')"
kill -CONT $HP; sleep 3
echo "after resume, the mount: $(c 'ls /mnt/d 2>&1 | head -3 | tr "\n" " "')"
echo "write again: $(c 'dd if=/dev/zero of=/mnt/d/crash/again bs=1M count=8 conv=fsync 2>&1 | tail -1')"
echo "a writer that was frozen and resumed within the timeout (10 s): $(writer w3b 12; sleep 2; kill -STOP $HP; sleep 6; kill -CONT $HP; result w3b)"

echo "=== 4. graceful stop (SIGTERM) in the middle of a write"
writer w4 60; sleep 2; kill -TERM $HP; wait $HP 2>/dev/null; echo "server stopped"
echo "writer: $(result w4)"
echo "harness said: $(tail -3 "$LOGS/failure-harness.err" | tr '\n' ' ')"
echo "the file on the served folder: $(ls -la "$SCRATCH/serve/crash/" 2>&1 | grep ' w4' | tr -s ' ')"
: > "$LOGS/failure-harness.out"; start
c "umount /mnt/d 2>&1 || umount -l /mnt/d"; c "$MOUNT" && echo "remounted: $(c 'ls /mnt/d | tr "\n" " "')"
kill -TERM $HP; wait $HP 2>/dev/null
c "umount /mnt/d 2>&1 || umount -l /mnt/d"
echo "=== done"
