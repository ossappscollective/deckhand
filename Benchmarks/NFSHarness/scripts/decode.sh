#!/bin/bash
# Decodes a capture of the NFS server (default port 20490) with tshark and reports what a strict dissector thinks of it.
# Usage: decode.sh session.pcap     Writes its findings next to the capture.
set -u
PCAP=$1; PORT=${PORT:-20490}; OUT=$(dirname "$PCAP")
T="tshark -r $PCAP -d tcp.port==$PORT,rpc -n"

echo "=== frames"
$T -q -z io,stat,0 2>/dev/null | grep -E 'Frames|\|  *[0-9]' | head -4

echo "=== expert info summary (every severity)"
$T -q -z expert 2>/dev/null | tee "$OUT/expert.txt" | head -60

echo "=== malformed packets and anything an expert marks warn or worse"
$T -Y '_ws.malformed || _ws.expert.severity >= 0x00600000' -T fields -e frame.number -e _ws.col.info -e _ws.expert.message 2>/dev/null | tee "$OUT/bad-frames.txt" | head -20
echo "bad frames: $(wc -l < "$OUT/bad-frames.txt")"

echo "=== rpc and nfs procedure statistics"
$T -q -z rpc,programs 2>/dev/null | head -12
$T -q -z nfs,srt,3 2>/dev/null | head -40
$T -q -z mount,srt,3 2>/dev/null | head -14

echo "=== rpc replies that are not accepted-success"
$T -Y 'rpc.msgtyp == 1 && (rpc.replystat != 0 || rpc.state_accept != 0)' -T fields -e frame.number -e rpc.xid -e rpc.replystat -e rpc.state_accept 2>/dev/null | head
echo "non-success rpc replies: $($T -Y 'rpc.msgtyp == 1 && (rpc.replystat != 0 || rpc.state_accept != 0)' 2>/dev/null | wc -l)"

echo "=== nfs status of every reply (count by procedure and status)"
$T -Y 'rpc.msgtyp == 1 && nfs.status3' -T fields -e nfs.procedure_v3 -e nfs.status3 2>/dev/null | sort | uniq -c | sort -rn | head -40

echo "=== reply length versus what was asked (python over tshark fields)"
python3 /scripts/lengths.py "$PCAP" "$PORT"

echo "=== tcp health"
$T -Y 'tcp.analysis.retransmission || tcp.analysis.fast_retransmission || tcp.analysis.lost_segment || tcp.analysis.reset' 2>/dev/null | wc -l | sed 's/^/tcp retransmissions, lost segments, resets: /'
$T -Y 'tcp.flags.reset == 1' -T fields -e frame.number -e ip.src 2>/dev/null | head -5
