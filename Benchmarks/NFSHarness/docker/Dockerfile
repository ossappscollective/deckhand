# The Linux NFS client the harness is checked with. Run it with --privileged (it mounts).
FROM debian:stable-slim
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    nfs-common iproute2 tcpdump tshark fio rsync procps python3 coreutils findutils util-linux kmod ca-certificates \
    && rm -rf /var/lib/apt/lists/*
