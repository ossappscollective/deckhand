"""Drives the Deckhand window through the split view story while window-recorder films it.
Needs: the demo build of Deckhand open on an empty hub window, the four demo devices running with the demo apps,
the Accessibility and Screen Recording permissions. Usage: record_demo.py <window-recorder> <out.mp4>"""
import subprocess, sys, time, os
import drive
from drive import click, CMD

recorder, out = sys.argv[1], sys.argv[2]
stop = out + ".stop"
n, wx, wy, w, h = drive.window()
def at(x, y, **kw): click(wx + x, wy + y, **kw)
T0 = None
def mark(name): print(f'{time.time() - T0:6.1f}s  {name}', flush=True)

drive.click(wx + 700, wy + 26, 0.3); time.sleep(0.4)      # make Deckhand the active app, off camera
drive.move(wx + 760, wy + 420, 0.3)
p = subprocess.Popen([recorder, str(n), out, stop], stdout=subprocess.PIPE, text=True)
print(p.stdout.readline().strip()); T0 = time.time(); time.sleep(1.2)

# one device, then three more with ⌘-click
time.sleep(1.0)
mark('first device'); at(92, 127, secs=0.9);                time.sleep(2.2)    # Demo iPhone 17 Pro
at(75, 349, secs=0.8, flags=CMD);     time.sleep(1.5)    # Demo_Pixel_9
at(81, 89,  secs=0.7, flags=CMD);     time.sleep(1.5)    # Demo iPhone 16
at(75, 311, secs=0.7, flags=CMD);     time.sleep(2.0)    # Demo_Pixel_8
mark('sidebar closes'); at(293, 26, secs=0.8);                time.sleep(2.6)    # close the sidebar: four phones, one window
mark('sidebar opens'); at(114, 26, secs=0.7);                time.sleep(2.2)    # open it again (its button moves when it is closed)
at(293, 26, secs=0.5);                time.sleep(2.0)    # and close

# logs of all four in one list (right panel opens, phones go 2x2)
mark('logs'); at(1337, 26, secs=0.8);               time.sleep(5.0)
at(768, 457, secs=0.8);               time.sleep(2.6)    # one device alone
at(768, 457, secs=0.4);               time.sleep(1.6)    # all again

# network: start every device capturing from its chip
mark('network'); at(634, 426, secs=0.8);               time.sleep(1.2)
for x in (710, 836, 972, 1097):
    at(x, 457, secs=0.45);            time.sleep(0.35)
time.sleep(7.0)

# tools for all devices at once: dark, then light
mark('tools for all'); at(1341, 78, secs=0.9);               time.sleep(1.0)    # Focused | All
at(553, 278, secs=0.5);               time.sleep(1.2)    # Display & Developer
mark('dark'); at(665, 308, secs=0.6);               time.sleep(4.0)    # Dark
mark('light'); at(739, 308, secs=0.5);               time.sleep(3.5)    # Light

# close the right panel: 2x2 becomes 4x1; then narrow the window and widen it again
mark('right panel closes'); at(1411, 26, secs=0.8);               time.sleep(3.0)
n2, x2, y2, w2, h2 = drive.window()
mark('window narrows'); drive.drag(x2 + w2 + 1, y2 + h2 // 2, x2 + w2 - 700, y2 + h2 // 2, 1.8); time.sleep(2.2)
mark('window widens'); drive.drag(x2 + w2 - 699, y2 + h2 // 2, x2 + w2 + 1, y2 + h2 // 2, 1.8); time.sleep(2.5)

mark("end"); open(stop, "w").close(); print(p.stdout.read().strip()); p.wait(); os.remove(stop)
print(drive.window())
