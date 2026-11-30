"""Tiny mouse and keyboard driver for the recording: CGEvent clicks with a smooth cursor, ⌘/⇧ clicks and key chords."""
import time, Quartz

# a private event source: the events never inherit the modifier keys held (or left behind) in the real session
SRC = Quartz.CGEventSourceCreate(Quartz.kCGEventSourceStatePrivate)

def _post(e): Quartz.CGEventPost(Quartz.kCGHIDEventTap, e)

def pos():
    p = Quartz.CGEventGetLocation(Quartz.CGEventCreate(None)); return p.x, p.y

def move(x, y, secs=0.5, steps=None):
    x0, y0 = pos(); steps = steps or max(8, int(secs * 60))
    for i in range(1, steps + 1):
        t = i / steps; t = t * t * (3 - 2 * t)
        _post(Quartz.CGEventCreateMouseEvent(SRC, Quartz.kCGEventMouseMoved, (x0 + (x - x0) * t, y0 + (y - y0) * t), 0))
        time.sleep(secs / steps)

def click(x, y, secs=0.5, flags=0, right=False):
    move(x, y, secs)
    down, up, btn = ((Quartz.kCGEventRightMouseDown, Quartz.kCGEventRightMouseUp, Quartz.kCGMouseButtonRight) if right
                     else (Quartz.kCGEventLeftMouseDown, Quartz.kCGEventLeftMouseUp, Quartz.kCGMouseButtonLeft))
    for kind in (down, up):
        e = Quartz.CGEventCreateMouseEvent(SRC, kind, (x, y), btn)
        if flags: Quartz.CGEventSetFlags(e, flags)
        _post(e); time.sleep(0.06)
    if flags & CMD: release_modifiers()

CMD, SHIFT, OPT, CTRL = (Quartz.kCGEventFlagMaskCommand, Quartz.kCGEventFlagMaskShift, Quartz.kCGEventFlagMaskAlternate, Quartz.kCGEventFlagMaskControl)

def key(code, flags=0):
    for down in (True, False):
        e = Quartz.CGEventCreateKeyboardEvent(SRC, code, down)
        Quartz.CGEventSetFlags(e, flags); _post(e); time.sleep(0.05)

def window(owner="Deckhand"):
    """(id, x, y, w, h) of the owner's biggest normal window (popovers are windows too)."""
    best = None
    for x in Quartz.CGWindowListCopyWindowInfo(Quartz.kCGWindowListOptionOnScreenOnly, 0):
        if x.get("kCGWindowOwnerName") == owner and x["kCGWindowLayer"] == 0:
            b = x["kCGWindowBounds"]
            if best is None or b["Width"] * b["Height"] > best[3] * best[4]:
                best = (x["kCGWindowNumber"], b["X"], b["Y"], b["Width"], b["Height"])
    return best

def type_text(s, delay=0.05):
    for ch in s:
        for down in (True, False):
            e = Quartz.CGEventCreateKeyboardEvent(SRC, 0, down)
            Quartz.CGEventKeyboardSetUnicodeString(e, len(ch), ch); _post(e)
        time.sleep(delay)

def drag(x0, y0, x1, y1, secs=1.0):
    """Press at (x0, y0), drag to (x1, y1), release: resizes a window from its corner."""
    move(x0, y0, 0.4)
    _post(Quartz.CGEventCreateMouseEvent(SRC, Quartz.kCGEventLeftMouseDown, (x0, y0), Quartz.kCGMouseButtonLeft)); time.sleep(0.1)
    steps = max(10, int(secs * 60))
    for i in range(1, steps + 1):
        t = i / steps; t = t * t * (3 - 2 * t)
        _post(Quartz.CGEventCreateMouseEvent(SRC, Quartz.kCGEventLeftMouseDragged, (x0 + (x1 - x0) * t, y0 + (y1 - y0) * t), Quartz.kCGMouseButtonLeft))
        time.sleep(secs / steps)
    _post(Quartz.CGEventCreateMouseEvent(SRC, Quartz.kCGEventLeftMouseUp, (x1, y1), Quartz.kCGMouseButtonLeft))


def release_modifiers():
    """A synthetic ⌘-click can leave ⌘ held for the rest of the session: send the key-ups that clear it."""
    for code in (55, 54, 56, 58, 59):
        e = Quartz.CGEventCreateKeyboardEvent(SRC, code, False); Quartz.CGEventSetFlags(e, 0); _post(e)
    time.sleep(0.15)
