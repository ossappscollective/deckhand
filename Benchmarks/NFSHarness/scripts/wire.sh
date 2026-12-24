#!/bin/bash
# Runs the whole suite while tcpdump records the session, then decodes the capture with tshark's NFS, MOUNT and RPC dissectors.
# Inside the privileged container. Environment as in suite.sh, plus IFACE (default eth0).
set -u
PORT=${PORT:-20490}; OUT=${OUT:-/logs}; IFACE=${IFACE:-eth0}
PCAP=$OUT/session.pcap
rm -f "$PCAP"
tcpdump -i "$IFACE" -B 1048576 -s 0 -w "$PCAP" "tcp port $PORT" 2> "$OUT/tcpdump.err" &
DUMP=$!
sleep 1
/scripts/suite.sh | tee "$OUT/suite-wire.txt"
status=${PIPESTATUS[0]}
sleep 1
kill -INT "$DUMP"; wait "$DUMP" 2>/dev/null
tail -3 "$OUT/tcpdump.err"
ls -la "$PCAP"
/scripts/decode.sh "$PCAP"
exit "$status"
