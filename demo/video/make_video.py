#!/usr/bin/env python3
"""Turns the raw take of record_demo.py into the website video and stills.

  make_video.py <take.mp4> <lights-source.png> <out dir>

What it does, in this order, on the original timeline:
  - paints over the rows of the sidebar that are not demo devices, in the seconds the sidebar is on screen
    (the raw take shows whatever else the recording Mac has: never publish it unmasked);
  - replaces the screen recording indicator that ScreenCaptureKit draws over the traffic lights with the lights themselves
    (lights-source.png is a screenshot of the same window at 2880x1620);
  - trims the start and the end, adds a caption strip under the window and encodes the H.264 file for the web.
The mask windows and the chapters are the times printed by record_demo.py and found by looking at the take: update them with it.
"""
import subprocess, sys, os
from PIL import Image, ImageDraw, ImageFont, ImageChops

take, lights_src, out = sys.argv[1], sys.argv[2], sys.argv[3]
os.makedirs(out, exist_ok=True)
W, H, STRIP = 2880, 1620, 140
START, END = 0.3, 46.2

SIDEBAR_SHOWN = [(0.0, 7.3), (9.5, 10.55)]             # seconds of the take where the sidebar is on screen and still
CUTS = [(7.25, 7.75), (9.05, 9.55), (10.5, 11.0)]      # the sidebar sliding in or out: its rows move, so those frames are cut
MASKS = [(16, 292, 608, 224), (16, 736, 608, 152), (16, 912, 608, 220)]   # x, y, w, h: rows that are not demo devices
CHAPTERS = [
    (0.8, 6.4, "⌘-click devices in the sidebar to put them side by side"),
    (6.6, 11.4, "Close the sidebar: four devices, one window"),
    (11.8, 18.4, "Logs from every device in one list. Click a chip to isolate one."),
    (18.8, 30.0, "Every request in one list, striped in the colour of its device"),
    (30.6, 37.4, "Tools act on all four at once: dark mode everywhere"),
    (37.9, 46.0, "Close a panel or resize the window and the layout follows"),
]

def font(size):
    f = ImageFont.truetype("/System/Library/Fonts/SFNS.ttf", size)
    try: f.set_variation_by_name("Semibold")
    except Exception: pass
    return f

# the three traffic lights, cut out of the screenshot with a round alpha
shot = Image.open(lights_src).convert("RGB")
lights = Image.new("RGBA", (200, 100), (0, 0, 0, 0))
for cx in (52, 98, 144):
    sprite = shot.crop((cx - 16, 52 - 16, cx + 16, 52 + 16)).convert("RGBA")
    big = Image.new("L", (256, 256), 0)
    ImageDraw.Draw(big).ellipse((4, 4, 252, 252), fill=255)
    sprite.putalpha(big.resize((32, 32), Image.LANCZOS))
    lights.alpha_composite(sprite, (cx - 16, 52 - 16))
lights.save(f"{out}/lights.png")

# caption strips: one transparent PNG per chapter, laid over the dark band under the window
for i, (_, _, text) in enumerate(CHAPTERS):
    img = Image.new("RGBA", (W, STRIP), (0, 0, 0, 0))
    d = ImageDraw.Draw(img); f = font(56)
    box = d.textbbox((0, 0), text, font=f)
    d.text(((W - (box[2] - box[0])) / 2, (STRIP - (box[3] - box[1])) / 2 - box[1]), text, font=f, fill=(238, 241, 248, 255))
    img.save(f"{out}/caption{i}.png")

shown = "+".join(f"between(t,{a},{b})" for a, b in SIDEBAR_SHOWN)
chain = []
cur = "0:v"
for k, (x, y, w, h) in enumerate(MASKS):
    chain.append(f"[{cur}]delogo=x={x}:y={y}:w={w}:h={h}:enable='{shown}'[m{k}]"); cur = f"m{k}"
chain.append(f"[{cur}]delogo=x=22:y=22:w=156:h=62[d]")
chain.append("[d][1:v]overlay=0:0[w]")

def stills_chain():
    return ";".join(chain)

def run(cmd): subprocess.run(cmd, check=True)

# stills for the site: full resolution, masked, no captions. Output seeking keeps the take's own timestamps for `enable`.
STILLS = {"split-4up": 11.4, "split-logs": 14.0, "split-network": 26.0, "split-dark": 33.8, "split-sidebar": 4.0}
for name, t in STILLS.items():
    run(["ffmpeg", "-v", "error", "-y", "-i", take, "-i", f"{out}/lights.png", "-filter_complex", stills_chain() + ";[w]null[o]",
         "-map", "[o]", "-ss", str(t), "-frames:v", "1", f"{out}/{name}.png"])

# the video
inputs = ["-i", take, "-i", f"{out}/lights.png"]
for i in range(len(CHAPTERS)):
    inputs += ["-loop", "1", "-framerate", "30", "-t", "80", "-i", f"{out}/caption{i}.png"]
graph = stills_chain() + f";[w]pad={W}:{H + STRIP}:0:0:color=0x0b1020[p0]"
for i, (a, b, _) in enumerate(CHAPTERS):
    graph += f";[{i + 2}:v]format=rgba,fade=t=in:st={a}:d=0.35:alpha=1,fade=t=out:st={b - 0.35}:d=0.35:alpha=1[c{i}]"
    graph += f";[p{i}][c{i}]overlay=0:{H}:enable='between(t,{a},{b})':eof_action=pass[p{i + 1}]"
gone = "".join(f"*not(between(t,{a},{b}))" for a, b in CUTS)
graph += f";[p{len(CHAPTERS)}]fps=30,select='gte(t,{START})*lte(t,{END}){gone}',setpts=N/(30*TB),scale=1920:1174:flags=lanczos,format=yuv420p[o]"
run(["ffmpeg", "-v", "error", "-y", *inputs, "-filter_complex", graph, "-map", "[o]", "-an",
     "-c:v", "libx264", "-preset", "slow", "-crf", "24", "-movflags", "+faststart", f"{out}/split-view.mp4"])
run(["ffmpeg", "-v", "error", "-y", "-ss", "20", "-i", f"{out}/split-view.mp4", "-frames:v", "1", "-q:v", "3", f"{out}/split-view-poster.jpg"])
print("done", out)
