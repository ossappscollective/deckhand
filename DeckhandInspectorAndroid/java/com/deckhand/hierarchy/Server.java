package com.deckhand.hierarchy;

import android.app.UiAutomation;
import android.graphics.Rect;
import android.util.SparseArray;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;
import java.io.BufferedReader;
import java.io.File;
import java.io.FileDescriptor;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStreamReader;
import java.io.PrintStream;
import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.List;

/**
 * Answers `dump` with the accessibility tree of the screen, in the format `uiautomator dump` writes, for as long as it runs.
 * `uiautomator dump` starts a process and waits for the screen to be still on every call, which is two seconds; this connects
 * once. Run by Deckhand with `app_process` as the shell user, with /system/framework/uiautomator.jar on the class path (the
 * classes of the tool are the ones that write the format). It ends when its input does, which is when adb goes.
 *
 * Every window is in the answer (a popup, a menu or a dialog is a window of its own), bottom to top, each in a
 * `<window layer="N">` inside the one `<hierarchy>`: what is on top of what is known to whoever reads it.
 *
 * Talks in lines: `ready` when it has connected, or `failed <reason>`; for each `dump` the XML and then `---END---`, or
 * `error <reason>` and `---END---`; `quit` ends it. Only one program can use Android's UI automation at a time: while this runs,
 * `uiautomator dump` and test runners cannot.
 */
public final class Server {
    private static final String END = "---END---";

    public static void main(String[] args) throws Exception {
        PrintStream out = new PrintStream(new FileOutputStream(FileDescriptor.out), false, "UTF-8");
        Object wrapper;
        UiAutomation automation;
        Class<?> wrapperClass;
        Method dump;
        Method windowsOnAllDisplays = null;
        try {
            wrapperClass = Class.forName("com.android.uiautomator.core.UiAutomationShellWrapper");
            wrapper = wrapperClass.getDeclaredConstructor().newInstance();
            wrapperClass.getMethod("connect").invoke(wrapper);
            // views that are not important for accessibility are the ones apps that draw their own put their text on
            wrapperClass.getMethod("setCompressedLayoutHierarchy", boolean.class).invoke(wrapper, false);
            automation = (UiAutomation) wrapperClass.getMethod("getUiAutomation").invoke(wrapper);
            Class<?> dumper = Class.forName("com.android.uiautomator.core.AccessibilityNodeInfoDumper");
            dump = dumper.getMethod("dumpWindowToFile", AccessibilityNodeInfo.class, File.class, int.class, int.class, int.class);
            try {
                windowsOnAllDisplays = UiAutomation.class.getMethod("getWindowsOnAllDisplays");
            } catch (Throwable unavailable) {
                // before Android 11 there is the window in front only
            }
        } catch (Throwable error) {
            out.print("failed " + describe(error) + "\n");
            out.flush();
            return;
        }
        File file = new File("/data/local/tmp/deckhand-hierarchy-" + android.os.Process.myPid() + ".xml");
        out.print("ready\n");
        out.flush();

        BufferedReader in = new BufferedReader(new InputStreamReader(System.in));
        String line;
        while ((line = in.readLine()) != null) {
            if (line.equals("quit")) break;
            if (!line.equals("dump")) continue;
            try {
                List<AccessibilityWindowInfo> windows = windows(automation, windowsOnAllDisplays);
                StringBuilder body = new StringBuilder();
                int[] screen = new int[2];
                int written = 0;
                if (windows.isEmpty()) {
                    AccessibilityNodeInfo root = automation.getRootInActiveWindow();
                    if (root != null) written += add(body, dump, root, file, 0, screen);
                } else {
                    for (AccessibilityWindowInfo window : windows) {
                        AccessibilityNodeInfo root = window.getRoot();
                        if (root != null) written += add(body, dump, root, file, window.getLayer(), screen);
                    }
                }
                if (written == 0) {
                    out.print("error no window is in front\n" + END + "\n");
                } else {
                    // the screen is the display, and not a window: with a menu open the only window may be the menu's
                    int[] display = display();
                    if (display != null) {
                        screen[0] = display[0];
                        screen[1] = display[1];
                    }
                    out.print("<?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation=\"" + (display == null ? 0 : display[2])
                        + "\" width=\"" + screen[0] + "\" height=\"" + screen[1] + "\">");
                    out.print(body);
                    out.print("</hierarchy>\n" + END + "\n");
                }
            } catch (Throwable error) {
                out.print("error " + describe(error) + "\n" + END + "\n");
            }
            out.flush();
        }
        file.delete();
        try {
            wrapperClass.getMethod("disconnect").invoke(wrapper);
        } catch (Throwable ignored) {
        }
    }

    /** The size of the display as it is turned now, and its rotation, or null where the device does not say. */
    private static int[] display() {
        try {
            Class<?> displays = Class.forName("android.hardware.display.DisplayManagerGlobal");
            Object manager = displays.getMethod("getInstance").invoke(null);
            Object display = displays.getMethod("getRealDisplay", int.class).invoke(manager, 0);
            android.graphics.Point size = new android.graphics.Point();
            display.getClass().getMethod("getRealSize", android.graphics.Point.class).invoke(display, size);
            int rotation = (Integer) display.getClass().getMethod("getRotation").invoke(display);
            if (size.x > 0 && size.y > 0) return new int[] {size.x, size.y, rotation};
        } catch (Throwable unavailable) {
            // the biggest window will do
        }
        return null;
    }

    /** The windows of every display, the lowest first. */
    @SuppressWarnings("unchecked")
    private static List<AccessibilityWindowInfo> windows(UiAutomation automation, Method onAllDisplays) throws Exception {
        List<AccessibilityWindowInfo> all = new ArrayList<>();
        if (onAllDisplays == null) return all;
        SparseArray<List<AccessibilityWindowInfo>> displays = (SparseArray<List<AccessibilityWindowInfo>>) onAllDisplays.invoke(automation);
        if (displays == null) return all;
        for (int i = 0; i < displays.size(); i++) {
            List<AccessibilityWindowInfo> windows = displays.valueAt(i);
            if (windows != null) all.addAll(windows);
        }
        Collections.sort(all, new Comparator<AccessibilityWindowInfo>() {
            @Override
            public int compare(AccessibilityWindowInfo a, AccessibilityWindowInfo b) {
                return Integer.compare(a.getLayer(), b.getLayer());
            }
        });
        return all;
    }

    /** Writes one window's nodes, inside a `window` that says its layer. Returns 1 when there were nodes. */
    private static int add(StringBuilder text, Method dump, AccessibilityNodeInfo root, File file, int layer, int[] screen) throws Exception {
        // the size is what the tool leaves nodes outside of out: the window's own
        Rect bounds = new Rect();
        root.getBoundsInScreen(bounds);
        screen[0] = Math.max(screen[0], bounds.right);
        screen[1] = Math.max(screen[1], bounds.bottom);
        dump.invoke(null, root, file, 0, Math.max(bounds.right, 1), Math.max(bounds.bottom, 1));
        String xml = read(file);
        int start = xml.indexOf("<hierarchy");
        int open = start < 0 ? -1 : xml.indexOf('>', start);
        int end = xml.lastIndexOf("</hierarchy>");
        if (open < 0 || end < open) return 0;
        text.append("<window layer=\"").append(layer).append("\">").append(xml, open + 1, end).append("</window>");
        return 1;
    }

    private static String read(File file) throws Exception {
        StringBuilder text = new StringBuilder();
        try (BufferedReader reader = new BufferedReader(new InputStreamReader(new FileInputStream(file), "UTF-8"))) {
            String row;
            while ((row = reader.readLine()) != null) text.append(row).append('\n');
        }
        return text.toString();
    }

    private static String describe(Throwable error) {
        Throwable cause = error.getCause() != null ? error.getCause() : error;
        return (cause.getClass().getSimpleName() + ": " + cause.getMessage()).replace('\n', ' ');
    }
}
