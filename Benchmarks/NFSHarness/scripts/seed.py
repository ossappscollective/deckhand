#!/usr/bin/env python3
"""Fills the served folder with the tree the validation reads: nested folders, odd names, empty and sparse files, links, and a
folder of 20000 entries. Usage: seed.py SERVED_DIR"""
import os, random, shutil, sys, unicodedata

root = os.path.join(sys.argv[1], "seed")
rng = random.Random(7)
shutil.rmtree(root, ignore_errors=True)
os.makedirs(root)


def put(rel, data):
    path = os.path.join(root, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)


# a nested tree of random files, with the sizes at block and transfer size borders
sizes = [0, 1, 2, 511, 512, 513, 4095, 4096, 4097, 65535, 65536, 65537, 262143, 262144, 262145, 1048575, 1048576, 1048577, 3 * 1048576 + 17]
for i, size in enumerate(sizes):
    put(f"tree/d{i % 4}/e{i % 3}/file-{size}.bin", rng.randbytes(size))
for i in range(60):
    put(f"tree/many/f{i:03}.txt", rng.randbytes(rng.randint(0, 20000)))

# names
put("names/with space.txt", b"space\n")
put("names/" + "n" * 255, b"longest\n")
put("names/" + "é" * 127, b"long unicode (254 bytes)\n")
put("names/" + unicodedata.normalize("NFC", "café-é.txt"), b"nfc\n")
put("names/日本語のファイル.txt", b"cjk\n")
put("names/emoji-😀-🎉.txt", b"emoji\n")
put("names/-leading-dash", b"dash\n")
put("names/back\\slash", b"backslash\n")
put("names/new\nline", b"newline\n")
put("names/.dotfile", b"hidden\n")
put("names/...", b"dots\n")
put("names/trailing space ", b"trailing\n")
put("names/semi;colon&amp'quote\"", b"shell\n")

# empty and sparse files, links
put("special/empty", b"")
with open(os.path.join(root, "special", "sparse-1g"), "wb") as f:
    f.truncate(1 << 30)
with open(os.path.join(root, "special", "sparse-hole"), "wb") as f:
    f.write(b"head")
    f.seek(100 * 1048576)
    f.write(b"tail")
os.symlink("../tree/d1/e1/file-1.bin", os.path.join(root, "special", "link-to-file"))
os.symlink("/does/not/exist", os.path.join(root, "special", "dangling"))
os.chmod(os.path.join(root, "special", "empty"), 0o600)
os.makedirs(os.path.join(root, "special", "empty-dir"), exist_ok=True)

# a big folder, to page READDIR and READDIRPLUS (names of different lengths)
big = os.path.join(root, "big")
os.makedirs(big, exist_ok=True)
for i in range(20000):
    name = f"entry-{i:05}" + ("x" * (i % 37))
    with open(os.path.join(big, name), "wb") as f:
        f.write(b"%d\n" % i)
print("seeded", root)
