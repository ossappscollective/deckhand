# NFS harness

Dev only, never shipped. It serves a throwaway folder through Deckhand's own `NFSServer` and lets a **Linux** NFS client (the kernel
of an OrbStack container) mount it and check everything it does, because a wrong reply can crash the macOS in-kernel client. The
Mac's own NFS client is never involved: do not run `mount_nfs` here.

```
Benchmarks/NFSHarness/
  Package.swift, Sources/NFSHarness/   the server: a folder of this Mac as a DeviceFileSystem, served by NFSServer
  docker/Dockerfile                    the client image (debian, nfs-common, tcpdump, tshark, fio, rsync)
  scripts/seed.py                      the tree that is read: odd names, sparse files, links, a folder of 20000 entries
  scripts/suite.sh                     the checks (inside the container): read, dirpaging, copy, ops, data, stress, bulk, stats
  scripts/wire.sh, decode.sh, lengths.py   tcpdump of the whole suite, decoded by tshark
  scripts/failure.sh                   kills, freezes and stops the server under a client
```

The server binds one interface address through `NFSServer(testOnlyBindAddress:testOnlyBindPort:)`, which production code never
passes (it listens on 127.0.0.1 only), never `0.0.0.0`. The harness refuses to serve anything outside its
allowed root: `--allowed-root DIR`, else `$NFSHARNESS_ALLOWED_ROOT`, else `.scratch` here (git-ignored).

By default the server answers MOUNT for `/`, so any client mounts (the suite and the hermetic tests expect that). `--secret-path` makes
it answer only for a random path of 32 hex digits, the way the app's server does: it prints `MOUNTPATH /<digits>` after `READY`, and a
client has to mount `ADDRESS:/<digits>` (`address:/` and every other path are refused). The app mounts `/<digits>/<name>`, because Finder
and the mount table call a network volume by the last component of its source: the harness serves that too (`--volume-name`, default
`Deckhand Test`, printed as `MOUNTNAME /<digits>/<name>`), and refuses every other name. Run the container with `EXPORT=/<digits>` and
`NAMEPATH=/<digits>/<name>` (the `secret` phase of `suite.sh`: a reduced suite through the name path, the secret alone mounting too, and
the paths that must be refused).

## Run it

All of this is on the Mac, in this folder. `S` is the scratch folder (below `.scratch`, which the harness serves from by default; a
reboot wipes `/private/tmp`, so it is not there). Use other folders if you like, and pass their parent as `--allowed-root`.

```sh
cd Benchmarks/NFSHarness
S=$PWD/.scratch/linux; B=$PWD/.scratch/build
mkdir -p $S/serve $S/staging $S/logs

# 1. build the server, seed the served folder, build the client image (once)
swift build -c release --scratch-path $B
python3 scripts/seed.py $S/serve
docker build -t dh-nfs-client docker

# 2. the address the container can reach: the Mac side of OrbStack's bridge (bridge100, 192.168.139.x)
ifconfig bridge100 | grep 'inet '          # 192.168.139.3 here
docker run --rm alpine ping -c1 -W1 192.168.139.3   # must answer

# 3. serve (keep it running in this terminal, or add &)
$B/release/NFSHarness --root $S/serve --address 192.168.139.3 --port 20490 --staging $S/staging

# 4. in another terminal: the client container, then the suite, or the suite under tcpdump with a tshark report
docker run -d --privileged --name dhnfs \
  -v $PWD/scripts:/scripts:ro -v $S/serve:/truth:ro -v $S/logs:/logs dh-nfs-client sleep infinity
docker exec dhnfs /scripts/suite.sh                  # PASS/FAIL lines, exit status = number of failures
docker exec dhnfs /scripts/wire.sh                   # the same under tcpdump, then tshark's report (about 10 minutes, 6 GB)
docker exec -e PHASE="read ops" dhnfs /scripts/suite.sh   # some phases only
docker exec -e EXPORT=/<digits> -e NAMEPATH=/<digits>/<name> dhnfs /scripts/suite.sh   # --secret-path: the reduced run and the refusals

# 5. what the client does when the server dies or freezes (starts and kills its own harness on the port: stop step 3 first)
./scripts/failure.sh                                 # uses .scratch/linux and .scratch/build; set SCRATCH and HARNESS to change

# clean up
docker rm -f dhnfs; pkill -TERM -f release/NFSHarness
```

The mount options are in `suite.sh` (`vers=3,proto=tcp,port,mountport,nolock,soft,timeo=100,rsize=1048576,wsize=1048576`). The
container needs `--privileged` to mount; its kernel is Linux's, so a bad reply there cannot hurt the Mac. Files the suite makes
appear in `$S/serve` (`ops/`, `data/`, `bulk/`, `stress/`...): delete them before a new run (the seed stays).

Notes on reading the results:

- The server uploads a file about two seconds after its last write, so a check of the served folder waits (`settle`).
- `.hidden`, `.DS_Store`, `._*` and the like are never listed (`MacJunk`), by design.
- The backing folder is APFS, which treats NFC and NFD spellings of a name as one name: that check only prints `INFO`.
- Symlinks, hard links and special files cannot be created (`NFS3ERR_NOTSUPP`, which Linux shows as "Unknown error 524"): by design,
  Android's sync protocol has none.
- tshark's TCP expert items (window full, spurious retransmission) come from the bridge's flow control, not from NFS. What matters
  is that no NFS, RPC or MOUNT item and no `Malformed Packet` appears: `decode.sh` prints the expert summary and the frames.

## Hermetic tests

`swift test --package-path DeckhandCore --filter DriveNFSTests` needs none of this; every defect found here has a test there.
