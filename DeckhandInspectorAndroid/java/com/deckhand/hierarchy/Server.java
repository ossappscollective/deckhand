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
import java.util.List;

/**
 * Answers `dump` with the accessibility tree of the window in front, as `uiautomator dump` writes it, for as long as it runs.
 * `uiautomator dump` starts a process and waits for the screen to be still on every call, which is two seconds; this connects
 * once. Run by Deckhand with `app_process` as the shell user, with /system/framework/uiautomator.jar on the class path (the
 * classes of the tool are the ones that write the format). It ends when its input does, which is when adb goes.
 *
 * Talks in lines: `ready` when it has connected; for each `dump` the XML and then `---END---`, or `error <reason>` and
 * `---END---`; `quit` ends it. Only one program can use Android's UI automation at a time: while this runs, `uiautomator dump`
 * and test runners cannot.
 */
public final class Server {
    private static final String END = "---END---";

    public static void main(String[] args) throws Exception {
        PrintStream out = new PrintStream(new FileOutputStream(FileDescriptor.out), false, "UTF-8");
        Object wrapper;
        UiAutomation automation;
        Class<?> wrapperClass;
        Method dump;
        // all the windows, as `uiautomator dump` does: a popup, a dialog or a menu is a window of its own, and the one in front is
        // not always the app's. Not there on every version, and then the window in front is what there is.
        Method dumpWindows = null;
        Method windowsOnAllDisplays = null;
        Object displays = null;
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
                Class<?> displaysClass = Class.forName("android.hardware.display.DisplayManagerGlobal");
                displays = displaysClass.getMethod("getInstance").invoke(null);
                dumpWindows = dumper.getMethod("dumpWindowsToFile", SparseArray.class, File.class, displaysClass);
                windowsOnAllDisplays = UiAutomation.class.getMethod("getWindowsOnAllDisplays");
            } catch (Throwable unavailable) {
                dumpWindows = null;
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
                if (dumpWindows != null) {
                    SparseArray<List<AccessibilityWindowInfo>> windows =
                        (SparseArray<List<AccessibilityWindowInfo>>) windowsOnAllDisplays.invoke(automation);
                    if (windows != null && windows.size() > 0) {
                        dumpWindows.invoke(null, windows, file, displays);
                        out.print(read(file));
                        out.print("\n" + END + "\n");
                        out.flush();
                        continue;
                    }
                }
                AccessibilityNodeInfo root = automation.getRootInActiveWindow();
                if (root == null) {
                    out.print("error no window is in front\n" + END + "\n");
                } else {
                    // the size is what the tool leaves nodes outside of out: the window's own is the screen
                    Rect bounds = new Rect();
                    root.getBoundsInScreen(bounds);
                    dump.invoke(null, root, file, 0, Math.max(bounds.right, 1), Math.max(bounds.bottom, 1));
                    out.print(read(file));
                    out.print("\n" + END + "\n");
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
