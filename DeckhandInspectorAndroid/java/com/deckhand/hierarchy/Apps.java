package com.deckhand.hierarchy;

import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.os.Looper;
import java.io.FileDescriptor;
import java.io.FileOutputStream;
import java.io.PrintStream;
import java.lang.reflect.Method;
import java.util.List;

/**
 * Prints the name that every installed app shows on the Home Screen, one `package<TAB>label` line each (a tab or a line break in
 * a label becomes a space). `pm list packages` has the package names only; the labels are in each app's resources, which
 * `PackageManager` reads. Run by Deckhand with `app_process` as the shell user and ends when it is done; a label it cannot read
 * is left out and the package name stands for it.
 */
public final class Apps {
    public static void main(String[] args) throws Exception {
        PrintStream out = new PrintStream(new FileOutputStream(FileDescriptor.out), false, "UTF-8");
        try {
            if (Looper.getMainLooper() == null) Looper.prepareMainLooper();
            Class<?> thread = Class.forName("android.app.ActivityThread");
            Method systemMain = thread.getMethod("systemMain");
            Object activityThread = systemMain.invoke(null);
            Context context = (Context) thread.getMethod("getSystemContext").invoke(activityThread);
            PackageManager manager = context.getPackageManager();
            List<ApplicationInfo> apps = manager.getInstalledApplications(PackageManager.MATCH_UNINSTALLED_PACKAGES);
            for (ApplicationInfo app : apps) {
                try {
                    CharSequence label = app.loadLabel(manager);
                    if (label == null) continue;
                    String text = label.toString().replaceAll("[\\t\\r\\n]+", " ").trim();
                    if (!text.isEmpty()) out.println(app.packageName + "\t" + text);
                } catch (Throwable ignored) {
                }
            }
        } catch (Throwable failure) {
            out.println("failed " + failure);
        }
        out.flush();
        System.exit(0);
    }
}
