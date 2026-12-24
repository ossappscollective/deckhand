#!/bin/bash
# The checks, run inside the privileged Linux container (see ../README.md): mounts the server and exercises it.
# Environment: HOST, PORT (the server), MNT (mount point), TRUTH (the served folder, read only), OUT (log folder),
# PHASE (the phases to run, default all), EXPORT (the path to mount, default `/`; with a server started with --secret-path it is the
# `MOUNTPATH` it prints, and the default phase is then `secret`, a reduced run that also checks that other paths are refused),
# NAMEPATH (with --secret-path: the `MOUNTNAME` it prints, `/<digits>/<name>`, which is what the app mounts and what the whole run then
# goes through; the secret alone, `EXPORT`, must mount too, and every other name must be refused).
# Every check prints `PASS name` or `FAIL name: why`; the exit status is the number of failures.
set -u
HOST=${HOST:-192.168.139.3}; PORT=${PORT:-20490}; MNT=${MNT:-/mnt/d}; TRUTH=${TRUTH:-/truth}; OUT=${OUT:-/logs}; EXPORT=${EXPORT:-/}; NAMEPATH=${NAMEPATH:-}; SRC=${NAMEPATH:-$EXPORT}
OPTS="vers=3,proto=tcp,port=$PORT,mountport=$PORT,nolock,soft,timeo=100,retrans=3,rsize=1048576,wsize=1048576"
fails=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1: $2"; fails=$((fails + 1)); }
check() { local name=$1; shift; local out; if out=$("$@" 2>&1); then pass "$name"; else fail "$name" "$(echo "$out" | tail -3 | tr '\n' ' ')"; fi; }
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "got '$2' want '$3'"; fi; }
sha() { sha256sum | cut -d' ' -f1; }
tree_hash() { (cd "$1" && find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16); }
mount_it() { mkdir -p "$MNT"; mount -t nfs -o "$OPTS${1:+,$1}" "$HOST:$SRC" "$MNT"; }
now() { date +%s.%N; }
elapsed() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.2f", b - a }'; }
section() { echo "=== $1"; }
# The server uploads a file a little after its last write (idle flush, 2 s by default): wait for the served folder to catch up.
settle() { sync; sleep "${SETTLE:-3.5}"; }

phase_read() {
  section "read the seeded tree"
  T=$MNT/seed
  check "ls -laR runs" bash -c "ls -laR '$T' > $OUT/lsR.txt"
  eq "find count == truth" "$(find "$T" | wc -l)" "$(find "$TRUTH/seed" | wc -l)"
  eq "find -type f count" "$(find "$T" -type f | wc -l)" "$(find "$TRUTH/seed" -type f | wc -l)"
  eq "find -type d count" "$(find "$T" -type d | wc -l)" "$(find "$TRUTH/seed" -type d | wc -l)"
  eq "find -type l count" "$(find "$T" -type l | wc -l)" "$(find "$TRUTH/seed" -type l | wc -l)"
  eq "sha256 of every file == truth" "$(tree_hash "$T")" "$(tree_hash "$TRUTH/seed")"
  (cd "$T" && find . -printf '%p\t%y\t%s\t%m\t%T@\n' | sort) > $OUT/meta-client.txt
  (cd "$TRUTH/seed" && find . -printf '%p\t%y\t%s\t%m\t%T@\n' | sort) > $OUT/meta-truth.txt
  if diff <(cut -f1-4 $OUT/meta-client.txt) <(cut -f1-4 $OUT/meta-truth.txt) > $OUT/meta.diff; then pass "name/type/size/mode of every entry == truth"; else fail "metadata differs from truth" "$(head -3 $OUT/meta.diff | tr '\n' ' ')"; fi
  eq "mtime (whole seconds) of every entry == truth" "$(cut -f1,5 $OUT/meta-client.txt | sed 's/\.[0-9]*$//' | sha256sum)" "$(cut -f1,5 $OUT/meta-truth.txt | sed 's/\.[0-9]*$//' | sha256sum)"
  eq "readlink link-to-file" "$(readlink $T/special/link-to-file)" "../tree/d1/e1/file-1.bin"
  eq "readlink dangling" "$(readlink $T/special/dangling)" "/does/not/exist"
  eq "stat sparse-1g size" "$(stat -c %s $T/special/sparse-1g)" 1073741824
  eq "stat empty size" "$(stat -c %s $T/special/empty)" 0
  eq "stat empty mode" "$(stat -c %a $T/special/empty)" 600
  eq "read of sparse hole file" "$(sha < $T/special/sparse-hole)" "$(sha < $TRUTH/seed/special/sparse-hole)"
  eq "sparse-1g reads as zeros (sha)" "$(sha < $T/special/sparse-1g)" "$(head -c 1073741824 /dev/zero | sha)"
  eq "read zero-length file" "$(cat $T/special/empty | wc -c)" 0
  eq "dd past EOF returns nothing" "$(dd if=$T/tree/d1/e1/file-1.bin bs=4096 skip=10 2>/dev/null | wc -c)" 0
  eq "python pread past EOF" "$(python3 -c "
import os; fd=os.open('$T/tree/d1/e1/file-1.bin', os.O_RDONLY); print(len(os.pread(fd, 100, 1)), len(os.pread(fd, 100, 5)), len(os.pread(fd, 100, 1<<40)))")" "0 0 0"
  eq "pread straddling EOF" "$(python3 -c "
import os; fd=os.open('$T/tree/d0/e2/file-4097.bin', os.O_RDONLY); print(len(os.pread(fd, 100, 4090)))" 2>&1)" "7"
  section "20000 entries"
  eq "ls -f of big == truth" "$(ls -f $T/big | wc -l)" "$(ls -f $TRUTH/seed/big | wc -l)"
  eq "ls -f names unique" "$(ls -f $T/big | sort -u | wc -l)" "$(ls -f $T/big | wc -l)"
  eq "big names sha == truth" "$(ls -f $T/big | sort | sha)" "$(ls -f $TRUTH/seed/big | sort | sha)"
  eq "ls -l big count (READDIRPLUS)" "$(ls -l $T/big | tail -n +2 | wc -l)" 20000
  eq "sum of sizes of big entries" "$(find $T/big -type f -printf '%s\n' | awk '{s+=$1} END {print s}')" "$(find $TRUTH/seed/big -type f -printf '%s\n' | awk '{s+=$1} END {print s}')"
  eq "python scandir count" "$(python3 -c "import os; print(sum(1 for _ in os.scandir('$T/big')))")" 20000
  eq "cat of 2000 files sha == truth" "$(cd $T/big && ls | head -2000 | xargs cat | sha)" "$(cd $TRUTH/seed/big && ls | head -2000 | xargs cat | sha)"
  section "odd names"
  eq "names listed == truth" "$(ls -f $T/names | sort | sha)" "$(ls -f $TRUTH/seed/names | sort | sha)"
  eq "255-byte name readable" "$(cat $T/names/$(printf 'n%.0s' $(seq 255)))" "longest"
  eq "name with newline readable" "$(cat "$T/names/new
line")" "newline"
  eq "name with emoji readable" "$(cat $T/names/emoji-😀-🎉.txt)" "emoji"
  eq "lookup of a missing name fails" "$(cat $T/names/nothing 2>&1 | grep -c 'No such file')" 1
  eq "256-byte name refused" "$(cat $T/names/$(printf 'n%.0s' $(seq 256)) 2>&1 | grep -c 'File name too long')" 1
}

phase_dirpaging() {
  section "READDIR paging with small transfers"
  umount "$MNT"; mount_it "rsize=4096,wsize=4096"
  eq "rsize 4096 negotiated" "$(grep -o 'rsize=[0-9]*' /proc/mounts | head -1)" "rsize=4096"
  eq "ls -f of big (small pages) == truth" "$(ls -f $MNT/seed/big | wc -l)" "$(ls -f $TRUTH/seed/big | wc -l)"
  eq "ls -l big (small pages, READDIRPLUS)" "$(ls -l $MNT/seed/big | tail -n +2 | wc -l)" 20000
  umount "$MNT"; mount_it "nordirplus"
  eq "ls -f big (READDIR, no plus)" "$(ls -f $MNT/seed/big | wc -l)" "$(ls -f $TRUTH/seed/big | wc -l)"
  eq "ls -l big (READDIR then GETATTR each)" "$(ls -l $MNT/seed/big | tail -n +2 | wc -l)" 20000
  umount "$MNT"; mount_it "rsize=1024,wsize=1024"
  eq "ls -f big (rsize 1024)" "$(ls -f $MNT/seed/big | wc -l)" "$(ls -f $TRUTH/seed/big | wc -l)"
  eq "ls -f big names (rsize 1024) == truth" "$(ls -f $MNT/seed/big | sort | sha)" "$(ls -f $TRUTH/seed/big | sort | sha)"
  umount "$MNT"; mount_it
}

phase_copy() {
  section "copy out and in"
  rm -rf /tmp/out /tmp/rs-out; mkdir -p /tmp/out
  check "cp -a out of the mount" cp -a $MNT/seed/tree /tmp/out/
  eq "copied-out tree == truth" "$(tree_hash /tmp/out/tree)" "$(tree_hash $TRUTH/seed/tree)"
  mkdir -p $MNT/in
  check "cp -a into the mount" cp -a /tmp/out/tree $MNT/in/
  settle
  eq "copied-in tree == local (client view)" "$(tree_hash $MNT/in/tree)" "$(tree_hash /tmp/out/tree)"
  eq "copied-in tree == local (server folder)" "$(tree_hash $TRUTH/in/tree)" "$(tree_hash /tmp/out/tree)"
  eq "copied-in mtimes preserved" "$(cd $TRUTH/in/tree && find . -type f -printf '%p %T@\n' | sed 's/\.[0-9]*$//' | sort | sha)" "$(cd /tmp/out/tree && find . -type f -printf '%p %T@\n' | sed 's/\.[0-9]*$//' | sort | sha)"
  eq "copied-in modes preserved" "$(cd $TRUTH/in/tree && find . -type f -printf '%p %m\n' | sort | sha)" "$(cd /tmp/out/tree && find . -type f -printf '%p %m\n' | sort | sha)"
  section "rsync"
  check "rsync -a in" rsync -a /tmp/out/tree/ $MNT/rsync-in/
  settle
  eq "rsync second pass transfers nothing" "$(rsync -a --itemize-changes /tmp/out/tree/ $MNT/rsync-in/ | wc -l)" 0
  eq "rsync-in == local" "$(tree_hash $TRUTH/rsync-in)" "$(tree_hash /tmp/out/tree)"
  check "rsync -a out" rsync -a $MNT/rsync-in/ /tmp/rs-out/
  eq "rsync-out == local" "$(tree_hash /tmp/rs-out)" "$(tree_hash /tmp/out/tree)"
  check "rsync --inplace --checksum update" bash -c "echo changed > /tmp/out/tree/d1/e1/file-1.bin; rsync -a --inplace --checksum /tmp/out/tree/ $MNT/rsync-in/"
  settle
  eq "rsync inplace update visible" "$(cat $TRUTH/rsync-in/d1/e1/file-1.bin)" changed
  check "rsync --delete" bash -c "rm -rf /tmp/out/tree/many; rsync -a --delete /tmp/out/tree/ $MNT/rsync-in/"
  eq "rsync --delete removed the folder" "$(ls $MNT/rsync-in | tr '\n' ' ')" "d0 d1 d2 d3 "
  eq "rsync --delete on server folder" "$(ls $TRUTH/rsync-in | tr '\n' ' ')" "d0 d1 d2 d3 "
  rm -rf /tmp/out /tmp/rs-out
}

phase_ops() {
  section "namespace operations"
  D=$MNT/ops; rm -rf $D; mkdir $D
  check "mkdir" mkdir $D/a
  check "mkdir -p deep" mkdir -p $D/p/q/r/s
  eq "mkdir existing fails EEXIST" "$(mkdir $D/a 2>&1 | grep -c 'File exists')" 1
  check "touch creates" touch $D/a/f
  eq "touch created empty" "$(stat -c %s $D/a/f)" 0
  check "touch -d sets mtime" touch -d '2020-01-02 03:04:05 UTC' $D/a/f
  eq "mtime set" "$(stat -c %Y $D/a/f)" 1577934245
  settle
  eq "mtime on server" "$(stat -c %Y $TRUTH/ops/a/f)" 1577934245
  check "chmod 640" chmod 640 $D/a/f
  eq "mode 640" "$(stat -c %a $D/a/f)" 640
  settle
  eq "mode 640 on server" "$(stat -c %a $TRUTH/ops/a/f)" 640
  check "chmod 755 dir" chmod 755 $D/a
  echo -n "hello world" > $D/a/g
  check "truncate shrink" truncate -s 5 $D/a/g
  eq "shrunk content" "$(cat $D/a/g)" hello
  check "truncate grow" truncate -s 20 $D/a/g
  eq "grown size" "$(stat -c %s $D/a/g)" 20
  eq "grown content is zero padded" "$(head -c 20 $D/a/g | od -An -tx1 | tr -d ' \n')" "68656c6c6f000000000000000000000000000000"
  settle
  eq "grown size on server" "$(stat -c %s $TRUTH/ops/a/g)" 20
  check "truncate to zero" truncate -s 0 $D/a/g
  eq "zero size" "$(stat -c %s $D/a/g)" 0
  check "rename file" mv $D/a/f $D/a/f2
  eq "old name gone" "$([ -e $D/a/f ] && echo yes || echo no)" no
  eq "new name there" "$([ -e $D/a/f2 ] && echo yes || echo no)" yes
  echo old > $D/old; echo new > $D/new
  check "rename over existing file" mv -f $D/new $D/old
  eq "rename over existing: content" "$(cat $D/old)" new
  eq "rename over existing on server" "$(cat $TRUTH/ops/old)" new
  check "rename a directory" mv $D/p $D/p2
  eq "rename dir: contents follow" "$([ -d $D/p2/q/r/s ] && echo yes || echo no)" yes
  mkdir $D/e1 $D/e2
  check "rename dir over empty dir" mv -T $D/e1 $D/e2
  check "move across directories" mv $D/old $D/a/moved
  eq "moved content" "$(cat $D/a/moved)" new
  check "rmdir empty" rmdir $D/e2
  eq "rmdir non-empty fails ENOTEMPTY" "$(rmdir $D/a 2>&1 | grep -c 'not empty')" 1
  check "unlink" rm $D/a/moved
  eq "rm -r of a tree" "$(rm -rf $D/p2 && [ -e $D/p2 ] && echo left || echo gone)" gone
  eq "unlink missing fails" "$(rm $D/nothing 2>&1 | grep -c 'No such file')" 1
  # not supported by design: report what the client sees
  echo "INFO symlink creation: $(ln -s target $D/sym 2>&1 | tail -1) (rc=$?)"
  echo x > $D/h1; echo "INFO hard link: $(ln $D/h1 $D/h2 2>&1 | tail -1)"
  echo "INFO mknod fifo: $(mknod $D/fifo p 2>&1 | tail -1)"
  echo "INFO chown: $(chown 1234:1234 $D/h1 2>&1 | tail -1)"
  section "names created through the mount"
  N=$MNT/ops/names; mkdir -p $N
  L=$(printf 'L%.0s' $(seq 255))
  check "create 255-byte name" bash -c "echo long > $N/$L"
  eq "255-byte name listed" "$(ls $N | grep -c "^$L\$")" 1
  eq "256-byte name refused" "$( (echo x > $N/${L}L) 2>&1 | grep -c 'File name too long')" 1
  check "create odd names" python3 - "$N" <<'PY'
import sys
d = sys.argv[1]
for name, text in (("日本語.txt", "a"), ("émoji-😀.txt", "b"), ("with space.txt", "c"), ("-dash", "d"), ("nl\nname", "z"), ("a'b\"c;d&e", "q")):
    open(d + "/" + name, "w").write(text)
PY
  eq "odd names read back" "$(cat $N/日本語.txt $N/émoji-😀.txt "$N/with space.txt" $N/-dash | tr -d '\n')" abcd
  eq "odd names on server" "$(cat $TRUTH/ops/names/日本語.txt)" a
  echo "INFO NFC and NFD spellings of one name (APFS, behind the harness, treats them as one name): $(python3 -c "
import os,unicodedata
d='$N'; a=unicodedata.normalize('NFC','é'); b=unicodedata.normalize('NFD','é')
open(d+'/'+a,'w').write('c'); open(d+'/'+b,'w').write('d')
print(sorted(open(d+'/'+x).read() for x in os.listdir(d) if x in (a,b)))")"
  eq "500 creates then listing" "$(for i in $(seq 500); do : > $N/c$i; done; ls $N | grep -c '^c[0-9]*$')" 500
  eq "500 unlinks" "$(for i in $(seq 500); do rm $N/c$i; done; ls $N | grep -c '^c[0-9]*$')" 0
}

phase_data() {
  section "writes at odd offsets and sizes"
  D=$MNT/data; mkdir -p $D; rm -f $D/*
  python3 - "$D" <<'PY'
import os, random, sys, hashlib
d = sys.argv[1]
rng = random.Random(11)
for name, ops in (("odd", 400), ("sync", 120)):
    path = f"{d}/{name}.bin"
    model = bytearray()
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
    for i in range(ops):
        size = rng.choice([1, 2, 3, 7, 511, 4095, 4096, 4097, 65537, 300000, 1048577])
        offset = rng.randint(0, max(0, len(model) + (3000000 if i % 9 == 0 else 100)))
        data = rng.randbytes(size)
        os.pwrite(fd, data, offset)
        if len(model) < offset:
            model.extend(bytes(offset - len(model)))
        model[offset:offset + size] = data
        if name == "sync" and i % 7 == 0:
            os.fsync(fd)
        if i % 25 == 0:
            back = b""
            pos = 0
            while True:
                chunk = os.pread(fd, 1 << 20, pos)
                if not chunk:
                    break
                back += chunk
                pos += len(chunk)
            assert back == bytes(model), f"{name}: read-after-write mismatch at op {i}, got {len(back)} want {len(model)}"
    os.fsync(fd)
    os.close(fd)
    with open(path + ".sha", "w") as f:
        f.write(hashlib.sha256(model).hexdigest())
    with open(path, "rb") as f:
        assert f.read() == bytes(model), f"{name}: final mismatch"
print("ok")
PY
  eq "random pwrite/fsync model matches (client)" "$?" 0
  settle
  for n in odd sync; do
    eq "model $n matches on the server folder" "$(sha < $TRUTH/data/$n.bin)" "$(cat $D/$n.bin.sha)"
  done
  section "fsync, append, O_TRUNC"
  python3 - $D <<'PY'
import os, sys
d = sys.argv[1]
fd = os.open(d + "/app", os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
for i in range(200):
    os.write(fd, b"line %d\n" % i)
os.fsync(fd)
os.close(fd)
fd = os.open(d + "/app", os.O_WRONLY | os.O_APPEND)
os.write(fd, b"tail\n")
os.fdatasync(fd)
os.close(fd)
open(d + "/trunc", "w").write("a" * 100000)
fd = os.open(d + "/trunc", os.O_WRONLY | os.O_TRUNC)
os.write(fd, b"short")
os.close(fd)
PY
  eq "append lines" "$(wc -l < $D/app)" 201
  eq "O_TRUNC then write" "$(cat $D/trunc)" short
  settle
  eq "append on server" "$(wc -l < $TRUTH/data/app)" 201
  eq "trunc on server" "$(cat $TRUTH/data/trunc)" short
  section "a file replaced or removed while open"
  python3 - $D <<'PY'
import os, sys
d = sys.argv[1]
with open(d + "/rep", "w") as f:
    f.write("A" * 5000)
fd = os.open(d + "/rep", os.O_RDONLY)
assert os.read(fd, 10) == b"A" * 10
with open(d + "/rep.new", "w") as f:
    f.write("B" * 7000)
os.rename(d + "/rep.new", d + "/rep")
try:
    data = os.pread(fd, 100, 0)
    print("INFO read of a file replaced while open returned", len(data), "bytes of", data[:1])
except OSError as e:
    print("INFO read of a file replaced while open failed:", e)
os.close(fd)
assert open(d + "/rep").read() == "B" * 7000
# unlink while open: the client renames it to .nfsXXXX and removes it on close
with open(d + "/gone", "w") as f:
    f.write("C" * 3000)
fd = os.open(d + "/gone", os.O_RDWR)
os.unlink(d + "/gone")
os.pwrite(fd, b"D" * 10, 0)
assert os.pread(fd, 20, 0) == b"D" * 10 + b"C" * 10
print("INFO unlink-while-open works, silly files:", sorted(x for x in os.listdir(d) if x.startswith(".nfs")))
os.close(fd)
import time
for _ in range(30):
    if not [x for x in os.listdir(d) if x.startswith(".nfs")]:
        break
    time.sleep(0.1)
assert not [x for x in os.listdir(d) if x.startswith(".nfs")], "silly rename file left behind"
print("ok")
PY
  eq "replaced/unlinked while open" "$?" 0
  eq "no .nfs file left on server" "$(ls -A $TRUTH/data | grep -c '^\.nfs')" 0
}

phase_bulk() {
  section "256 MiB dd write and read"
  D=$MNT/bulk; mkdir -p $D
  [ -f /tmp/rnd256 ] || dd if=/dev/urandom of=/tmp/rnd256 bs=1M count=256 status=none
  local want; want=$(sha < /tmp/rnd256)
  local t0 t1
  t0=$(now)
  check "dd 256 MiB write (conv=fsync)" dd if=/tmp/rnd256 of=$D/big256 bs=1M conv=fsync status=none
  t1=$(now); echo "INFO write 256 MiB: $(elapsed $t0 $t1) s"
  eq "size after write" "$(stat -c %s $D/big256)" 268435456
  echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
  t0=$(now)
  eq "read back sha256 == written" "$(sha < $D/big256)" "$want"
  t1=$(now); echo "INFO read 256 MiB: $(elapsed $t0 $t1) s"
  eq "server folder sha256 == written" "$(sha < $TRUTH/bulk/big256)" "$want"
  section "other block sizes and direct io"
  check "dd bs=4k write" dd if=/tmp/rnd256 of=$D/bs4k bs=4k count=2000 status=none
  eq "bs=4k content" "$(sha < $D/bs4k)" "$(head -c 8192000 /tmp/rnd256 | sha)"
  check "dd oflag=direct bs=1M" dd if=/tmp/rnd256 of=$D/direct bs=1M count=64 oflag=direct status=none
  eq "direct write content" "$(sha < $D/direct)" "$(head -c 67108864 /tmp/rnd256 | sha)"
  eq "dd iflag=direct read" "$(dd if=$D/direct bs=1M iflag=direct status=none | sha)" "$(head -c 67108864 /tmp/rnd256 | sha)"
  section "parallel writers and readers"
  for i in 1 2 3 4 5 6; do dd if=/tmp/rnd256 of=$D/par$i bs=1M count=48 skip=$i conv=fsync status=none & done; wait
  for i in 1 2 3 4 5 6; do
    eq "parallel writer $i content" "$(sha < $D/par$i)" "$(dd if=/tmp/rnd256 bs=1M count=48 skip=$i status=none | sha)"
  done
  for i in 1 2 3 4 5 6; do (sha < $D/par$i > /tmp/par$i.sum) & done; wait
  for i in 1 2 3 4 5 6; do
    eq "parallel reader $i" "$(cat /tmp/par$i.sum)" "$(dd if=/tmp/rnd256 bs=1M count=48 skip=$i status=none | sha)"
  done
  section "fio"
  check "fio randwrite + verify, 4 jobs" fio --name=w --directory=$D --size=64m --bs=64k --rw=randwrite --numjobs=4 --ioengine=psync \
      --verify=crc32c --do_verify=1 --fsync_on_close=1 --group_reporting --output=$OUT/fio-write.txt
  check "fio mixed randrw, 8 jobs, 15 s" fio --name=m --directory=$D --size=32m --bs=16k --rw=randrw --rwmixread=60 --numjobs=8 --ioengine=psync \
      --time_based --runtime=15 --group_reporting --output=$OUT/fio-mixed.txt
  check "fio libaio direct read, queue depth 16" fio --name=r --directory=$D --size=64m --bs=256k --rw=read --numjobs=2 --ioengine=libaio --iodepth=16 --direct=1 \
      --group_reporting --output=$OUT/fio-aio.txt
  grep -E 'WRITE:|READ:' $OUT/fio-write.txt $OUT/fio-mixed.txt $OUT/fio-aio.txt | sed 's/^/INFO /'
  rm -f /tmp/par*.sum
}

phase_stress() {
  section "many clients of one mount at once"
  D=$MNT/stress; rm -rf $D; mkdir -p $D
  for i in 1 2 3 4 5 6 7 8; do (cp -a $MNT/seed/tree $D/copy$i) & done; wait
  settle
  for i in 1 2 3 4 5 6 7 8; do
    eq "parallel cp -a $i == truth" "$(tree_hash $D/copy$i)" "$(tree_hash $TRUTH/seed/tree)"
  done
  eq "parallel copies on the server folder" "$(for i in 1 2 3 4 5 6 7 8; do tree_hash $TRUTH/stress/copy$i; done | sort -u | wc -l)" 1
  for i in 1 2 3 4 5 6 7 8; do (ls -f $MNT/seed/big | wc -l > /tmp/ls$i.n) & done; wait
  eq "8 parallel listings of the big folder" "$(cat /tmp/ls[1-8].n | sort -u | tr '\n' ' ')" "20002 "
  eq "tar | tar of the tree" "$(mkdir -p $D/tar && tar -C $MNT/seed -cf - tree | tar -C $D/tar -xf - && settle && tree_hash $TRUTH/stress/tar/tree)" "$(tree_hash $TRUTH/seed/tree)"
  eq "xargs -P8 stat of every file of big" "$(find $MNT/seed/big -type f | sort | head -5000 | xargs -P8 -n100 stat -c %s | awk '{s+=$1} END {print s}')" "$(find $TRUTH/seed/big -type f | sort | head -5000 | xargs -n100 stat -c %s | awk '{s+=$1} END {print s}')"
  eq "parallel create, write and delete of 2000 files in 8 shells" "$(for j in 1 2 3 4 5 6 7 8; do (mkdir $D/p$j; for i in $(seq 250); do echo $i > $D/p$j/f$i; done; for i in $(seq 2 2 250); do rm $D/p$j/f$i; done) & done; wait; find $D -path '*/p[0-9]/*' | wc -l)" 1000
  rm -rf $D
}

phase_stats() {
  section "client counters"
  nfsstat -c > $OUT/nfsstat-c.txt 2>&1
  head -8 $OUT/nfsstat-c.txt
  grep -E '^(rpc|proc3)' /proc/net/rpc/nfs
  python3 - <<'PY'
import re
txt = open('/proc/self/mountstats').read()
for block in txt.split('\n\n'):
    if 'mounted on /mnt/d' in block:
        m = re.search(r'xprt:\s+tcp\s+(.*)', block)
        print('xprt:', m.group(1) if m else '?')
        for op in re.findall(r'^\s+(\w+): (\d+) ops (\d+) ntrans (\d+) timeouts (\d+) bytes sent (\d+) bytes recv (\d+) queue (\d+) rtt (\d+)', block, re.M):
            if int(op[1]):
                print('  %-12s ops=%s ntrans=%s timeouts=%s sent=%s recv=%s avg_rtt_ms=%.2f' % (op[0], op[1], op[2], op[3], op[4], op[5], int(op[8]) / int(op[1])))
PY
  dmesg 2>/dev/null | tail -n +$((BASE_DMESG + 1)) | grep -iE 'nfs|rpc|not responding|stale' | tail -20 > $OUT/dmesg-nfs.txt; echo "dmesg nfs lines: $(wc -l < $OUT/dmesg-nfs.txt)"
  eq "no 'not responding' in dmesg" "$(grep -ci 'not responding' $OUT/dmesg-nfs.txt)" 0
  eq "no 'stale' in dmesg" "$(grep -ci stale $OUT/dmesg-nfs.txt)" 0
  eq "no RPC retransmissions" "$(( $(awk '/^rpc/ {print $3}' /proc/net/rpc/nfs) - BASE_RETRANS ))" 0
  grep -o 'rsize=[0-9]*,wsize=[0-9]*' /proc/mounts | head -1
  nfsstat -m 2>/dev/null | tr -s '\n' | head -6
}

# A server with a secret mount path: the mount path is the only thing that tells it a client may mount. A reduced run of the suite
# through that path (reading, copying in and out, a 64 MiB write and read, 20000 entries), and the paths that must be refused.
phase_secret() {
  section "secret mount path: mounted at $SRC"
  T=$MNT/seed
  check "ls -laR runs" bash -c "ls -laR '$T' > $OUT/lsR-secret.txt"
  eq "find count == truth" "$(find "$T" | wc -l)" "$(find "$TRUTH/seed" | wc -l)"
  eq "sha256 of every file == truth" "$(tree_hash "$T")" "$(tree_hash "$TRUTH/seed")"
  eq "ls -f of big == truth" "$(ls -f $T/big | sort | sha)" "$(ls -f $TRUTH/seed/big | sort | sha)"
  eq "ls -l big count (READDIRPLUS)" "$(ls -l $T/big | tail -n +2 | wc -l)" 20000
  rm -rf /tmp/out; mkdir -p /tmp/out
  check "cp -a out of the mount" cp -a $T/tree /tmp/out/
  eq "copied-out tree == truth" "$(tree_hash /tmp/out/tree)" "$(tree_hash $TRUTH/seed/tree)"
  mkdir -p $MNT/in-secret
  check "cp -a into the mount" cp -a /tmp/out/tree $MNT/in-secret/
  settle
  eq "copied-in tree == local (client view)" "$(tree_hash $MNT/in-secret/tree)" "$(tree_hash /tmp/out/tree)"
  eq "copied-in tree == local (server folder)" "$(tree_hash $TRUTH/in-secret/tree)" "$(tree_hash /tmp/out/tree)"
  head -c 67108864 /dev/urandom > /tmp/big64.bin
  check "dd write 64 MiB" dd if=/tmp/big64.bin of=$MNT/in-secret/big64.bin bs=1M conv=fsync
  settle
  eq "64 MiB read back == local (client view)" "$(dd if=$MNT/in-secret/big64.bin bs=1M 2>/dev/null | sha)" "$(sha < /tmp/big64.bin)"
  eq "64 MiB on the server folder == local" "$(sha < $TRUTH/in-secret/big64.bin)" "$(sha < /tmp/big64.bin)"
  rm -rf /tmp/out /tmp/big64.bin
  umount "$MNT" && pass "unmount" || fail unmount ""
  section "secret mount path: other paths are refused"
  local good=${EXPORT#/} wrong
  local wrongs=("/" "/$(printf '0%.0s' $(seq 32))" "/${good:0:31}" "/${good}0" "/${good^^}" "${EXPORT}/seed" "/seed" "/${good:0:16}")
  if [ -n "$NAMEPATH" ]; then
    local name=${NAMEPATH#"$EXPORT"/}
    wrongs+=("${EXPORT}/${name}x" "${EXPORT}/x${name}" "${EXPORT}/${name:0:3}" "${EXPORT}/${name}/seed" "${EXPORT}/${name}/${name}" "${EXPORT}/${name^^}"
             "/${name}" "/${good:0:31}/${name}" "/${good}0/${name}" "/$(printf '0%.0s' $(seq 32))/${name}" "${EXPORT}/.." "${EXPORT}/.")
  fi
  for wrong in "${wrongs[@]}"; do
    mkdir -p /mnt/bad
    if timeout 60 mount -t nfs -o "$OPTS" "$HOST:$wrong" /mnt/bad > $OUT/bad-mount.txt 2>&1; then
      fail "mount of $wrong is refused" "it mounted"; umount /mnt/bad
    else
      pass "mount of $wrong is refused ($(tr '\n' ' ' < $OUT/bad-mount.txt | cut -c1-70))"
    fi
  done
  mount_it && pass "the path to mount ($SRC) still mounts afterwards" || fail "the path to mount ($SRC) still mounts afterwards" ""
  if [ -n "$NAMEPATH" ]; then
    # the secret alone mounts too, to the same files
    mkdir -p /mnt/alone
    if mount -t nfs -o "$OPTS" "$HOST:$EXPORT" /mnt/alone; then
      pass "the secret alone ($EXPORT) mounts"
      eq "the secret alone shows the same files" "$(ls -f /mnt/alone/seed | sort | sha)" "$(ls -f $MNT/seed | sort | sha)"
      umount /mnt/alone
    else
      fail "the secret alone ($EXPORT) mounts" ""
    fi
  fi
}

# the kernel's counters are for the whole life of the container: the checks are about what this run added
BASE_RETRANS=$(awk '/^rpc/ {print $3}' /proc/net/rpc/nfs 2>/dev/null || echo 0); BASE_DMESG=$(dmesg 2>/dev/null | wc -l)
mount_it || { echo "FAIL mount"; exit 99; }
pass "mount"
if [ "$EXPORT" = "/" ]; then DEFAULT_PHASES="read dirpaging copy ops data stress bulk stats"; else DEFAULT_PHASES="secret"; fi
for p in ${PHASE:-$DEFAULT_PHASES}; do phase_$p; done
umount "$MNT" && pass "unmount" || fail unmount ""
echo "=== done: $fails failure(s)"
exit $fails
