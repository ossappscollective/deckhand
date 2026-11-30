"""Drives the Deckhand window through the split view story while window-recorder films it.
Needs: the demo build of Deckhand open on an empty hub window, the four demo devices running with the demo apps and set up
for capture, the Accessibility and Screen Recording permissions. Usage: record_demo.py <window-recorder> <out.mp4>
Prints the time of each step (use them for make_video.py) and the real ones of the sidebar come from looking at the take."""
import subprocess, sys, time, os
import Quartz
import drive
from drive import click, CMD

recorder, out = sys.argv[1], sys.argv[2]
stop = out + ".stop"
n, wx, wy, w, h = drive.window()
def at(x, y, **kw): click(wx + x, wy + y, **kw)
T0 = None
def mark(name): print(f'{time.time() - T0:6.1f}s  {name}', flush=True)
def plain():
    """A plain click only isolates a chip when ⌘ is not held: make sure of it, a synthetic ⌘-click can leave it down."""
    drive.release_modifiers()
    flags = Quartz.CGEventSourceFlagsState(Quartz.kCGEventSourceStateCombinedSessionState)
    assert not flags & CMD, "⌘ is held"

drive.click(wx + 700, wy + 26, 0.3); time.sleep(0.4)      # make Deckhand the active app, off camera
drive.move(wx + 760, wy + 420, 0.3)
p = subprocess.Popen([recorder, str(n), out, stop], stdout=subprocess.PIPE, text=True)
print(p.stdout.readline().strip()); T0 = time.time(); time.sleep(0.5)

# one device, then three more with ⌘-click
mark('first device');         at(92, 127, secs=0.45);             time.sleep(0.9)
at(75, 349, secs=0.35, flags=CMD);                                time.sleep(0.8)    # Demo_Pixel_9
at(81, 89,  secs=0.3,  flags=CMD);                                time.sleep(0.8)    # Demo iPhone 16
at(75, 311, secs=0.3,  flags=CMD);                                time.sleep(1.1)    # Demo_Pixel_8
mark('sidebar closes');       at(293, 26, secs=0.45);             time.sleep(1.2)
mark('sidebar opens');        at(114, 26, secs=0.4);              time.sleep(1.0)
mark('sidebar closes again'); at(293, 26, secs=0.3);              time.sleep(1.1)

# logs of all four in one list (the right panel opens, phones go 2x2); a chip isolates a device
mark('logs');                 at(1337, 26, secs=0.4);             time.sleep(3.0)
plain(); mark('logs chip');   at(768, 457, secs=0.4);             time.sleep(1.6)    # Demo_Pixel_9 alone
at(768, 457, secs=0.25);                                          time.sleep(0.7)    # all again

# network: start every device capturing from its chip, then isolate one
mark('network');              at(634, 426, secs=0.35);            time.sleep(0.4)
for x in (710, 836, 972, 1097):
    at(x, 457, secs=0.25);                                        time.sleep(0.15)
time.sleep(5.0)
plain(); mark('network chip'); at(790, 457, secs=0.35);           time.sleep(1.7)    # Demo_Pixel_9 alone
at(790, 457, secs=0.25);                                          time.sleep(0.7)    # all again

# tools for all devices at once: dark, then light
mark('tools for all');        at(1341, 78, secs=0.4);             time.sleep(0.5)    # Focused | All
at(553, 278, secs=0.3);                                           time.sleep(0.7)    # Display & Developer
mark('dark');                 at(665, 308, secs=0.35);            time.sleep(2.2)
mark('light');                at(739, 308, secs=0.3);             time.sleep(1.8)

# close the right panel: 2x2 becomes 4x1; narrow the window and the phones go back to 2x2; widen it again
mark('right panel closes');   at(1411, 26, secs=0.4);             time.sleep(1.6)
n2, x2, y2, w2, h2 = drive.window()
mark('window narrows');       drive.drag(x2 + w2 + 1, y2 + h2 // 2, x2 + 466, y2 + h2 // 2, 0.9); time.sleep(1.8)
n3, x3, y3, w3, h3 = drive.window()
mark('window widens');        drive.drag(x3 + w3 + 1, y3 + h3 // 2, x2 + w2 + 1, y3 + h3 // 2, 0.9); time.sleep(1.5)

mark("end"); open(stop, "w").close(); print(p.stdout.read().strip()); p.wait(); os.remove(stop)
print(drive.window())
