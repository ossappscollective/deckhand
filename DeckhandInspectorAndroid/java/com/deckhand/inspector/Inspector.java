package com.deckhand.inspector;

import android.content.Context;
import android.content.res.Resources;
import android.graphics.drawable.ColorDrawable;
import android.graphics.drawable.Drawable;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.os.Handler;
import android.os.Looper;
import android.util.DisplayMetrics;
import android.util.TypedValue;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowManager;
import android.widget.TextView;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.lang.ref.WeakReference;
import java.lang.reflect.Field;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.Callable;
import java.util.concurrent.FutureTask;
import java.util.concurrent.TimeUnit;

/**
 * Tells Deckhand about the views of the app it runs in, and changes them. It connects out, to an abstract socket that
 * {@code adb reverse} joins to Deckhand's, and never listens: a line of JSON each way, the same messages as the iOS
 * library's (see inspector.m).
 */
final class Inspector {
    private static final int PROTOCOL = 1;
    private static final int MAX_DEPTH = 120;

    private final String socketName;
    private final Handler main = new Handler(Looper.getMainLooper());
    /** The views of the last tree, by the address that names them in the messages. Main thread only. */
    private final Map<String, WeakReference<View>> views = new HashMap<>();
    /** What a changed property was before the first change, by "ref|key". Main thread only. */
    private final Map<String, Object> originals = new LinkedHashMap<>();
    private final Object writeLock = new Object();
    private volatile OutputStream out;
    private volatile boolean lastActive;

    Inspector(String socketName) {
        this.socketName = socketName;
    }

    void start() {
        Thread connection = new Thread(new Runnable() {
            @Override public void run() { connectForever(); }
        }, "deckhand.inspector");
        connection.setDaemon(true);
        connection.start();
        Thread watcher = new Thread(new Runnable() {
            @Override public void run() { watchFocus(); }
        }, "deckhand.inspector.focus");
        watcher.setDaemon(true);
        watcher.start();
    }

    // MARK: Connection

    private void connectForever() {
        for (;;) {
            LocalSocket socket = new LocalSocket();
            try {
                socket.connect(new LocalSocketAddress(socketName, LocalSocketAddress.Namespace.ABSTRACT));
                out = socket.getOutputStream();
                lastActive = isActive();
                send(hello());
                BufferedReader in = new BufferedReader(new InputStreamReader(socket.getInputStream(), "UTF-8"));
                String line;
                while ((line = in.readLine()) != null) handle(line);
            } catch (Exception ignored) {
                // Deckhand may not be there yet, or may have gone: ask again
            } finally {
                out = null;
                try { socket.close(); } catch (IOException ignored) { }
            }
            try { Thread.sleep(1500); } catch (InterruptedException e) { return; }
        }
    }

    /** Tells Deckhand when the app comes to the front or leaves, which is how it knows whose tree the screen shows. */
    private void watchFocus() {
        for (;;) {
            try { Thread.sleep(400); } catch (InterruptedException e) { return; }
            if (out == null) continue;
            boolean active = isActive();
            if (active != lastActive) {
                lastActive = active;
                try { send(new JSONObject().put("t", "active").put("active", active)); } catch (JSONException ignored) { }
            }
        }
    }

    private void send(JSONObject message) {
        OutputStream stream = out;
        if (stream == null) return;
        try {
            byte[] bytes = (message.toString() + "\n").getBytes("UTF-8");
            synchronized (writeLock) {
                stream.write(bytes);
                stream.flush();
            }
        } catch (IOException ignored) {
            // the reader notices the connection is gone
        }
    }

    private JSONObject hello() throws JSONException {
        Context context = appContext();
        String name = "";
        String bundle = "";
        if (context != null) {
            bundle = context.getPackageName();
            try { name = String.valueOf(context.getApplicationInfo().loadLabel(context.getPackageManager())); } catch (Exception ignored) { }
        }
        return new JSONObject().put("t", "hello").put("version", PROTOCOL).put("pid", android.os.Process.myPid())
                .put("bundle", bundle).put("name", name).put("udid", "").put("active", lastActive);
    }

    // MARK: Requests

    private void handle(String line) {
        final JSONObject request;
        try { request = new JSONObject(line); } catch (JSONException e) { return; }
        if (!"req".equals(request.optString("t"))) return;
        final int id = request.optInt("id", -1);
        final String op = request.optString("op");
        // views are the main thread's
        main.post(new Runnable() {
            @Override public void run() {
                try {
                    JSONObject answer = perform(op, request);
                    reply(id, answer, null);
                } catch (Throwable error) {
                    String message = error.getMessage();
                    reply(id, null, error.getClass().getSimpleName() + (message != null ? ": " + message : ""));
                }
            }
        });
    }

    private void reply(int id, JSONObject payload, String error) {
        try {
            JSONObject message = payload != null ? payload : new JSONObject();
            message.put("t", "res").put("id", id).put("ok", error == null);
            if (error != null) message.put("error", error);
            send(message);
        } catch (JSONException ignored) { }
    }

    private JSONObject perform(String op, JSONObject request) throws Exception {
        if ("tree".equals(op)) return describeTree();
        if ("reset".equals(op)) {
            reset(request.has("ref") ? request.optString("ref") : null);
            return new JSONObject();
        }
        View view = viewFor(request.optString("ref"));
        if (view == null) throw new IllegalStateException("That view is gone: read the tree again");
        if ("props".equals(op)) return new JSONObject().put("props", properties(view));
        if ("set".equals(op)) {
            String error = set(view, request.optString("key"), request.opt("value"));
            if (error != null) throw new IllegalArgumentException(error);
            return new JSONObject().put("props", properties(view));
        }
        throw new IllegalArgumentException("Unknown request “" + op + "”");
    }

    // MARK: Windows

    private Context appContext() {
        try {
            Class<?> thread = Class.forName("android.app.ActivityThread");
            Object application = thread.getMethod("currentApplication").invoke(null);
            if (application instanceof Context) return (Context) application;
        } catch (Throwable ignored) { }
        List<View> roots = rootViews();
        return roots.isEmpty() ? null : roots.get(0).getContext();
    }

    /** The root view of every window of the app, the one drawn last on top. */
    @SuppressWarnings("unchecked")
    private List<View> rootViews() {
        List<View> roots = new ArrayList<>();
        try {
            Class<?> global = Class.forName("android.view.WindowManagerGlobal");
            Object instance = global.getMethod("getInstance").invoke(null);
            Field field = global.getDeclaredField("mViews");
            field.setAccessible(true);
            List<View> all = (List<View>) field.get(instance);
            synchronized (instance) { roots.addAll(all); }
        } catch (Throwable ignored) { }
        return roots;
    }

    private boolean isActive() {
        try {
            return onMain(new Callable<Boolean>() {
                @Override public Boolean call() {
                    for (View root : rootViews()) if (root.hasWindowFocus()) return true;
                    return false;
                }
            });
        } catch (Exception e) {
            return lastActive;
        }
    }

    private <T> T onMain(Callable<T> work) throws Exception {
        if (Looper.myLooper() == Looper.getMainLooper()) return work.call();
        FutureTask<T> task = new FutureTask<>(work);
        main.post(task);
        return task.get(1500, TimeUnit.MILLISECONDS);
    }

    // MARK: Tree

    private JSONObject describeTree() throws JSONException {
        views.clear();
        Context context = appContext();
        DisplayMetrics metrics = new DisplayMetrics();
        if (context != null) {
            WindowManager windows = (WindowManager) context.getSystemService(Context.WINDOW_SERVICE);
            windows.getDefaultDisplay().getRealMetrics(metrics);
        }
        JSONArray windows = new JSONArray();
        for (View root : rootViews()) windows.put(describe(root, 0, true));
        // frames are in pixels already: a scale of one
        return new JSONObject().put("screen", new JSONObject().put("w", metrics.widthPixels).put("h", metrics.heightPixels).put("scale", 1)
                .put("density", metrics.density))
                .put("windows", windows);
    }

    private JSONObject describe(View view, int depth, boolean parentShown) throws JSONException {
        String ref = "0x" + Integer.toHexString(System.identityHashCode(view));
        views.put(ref, new WeakReference<>(view));
        int[] at = new int[2];
        view.getLocationOnScreen(at);
        int visibility = view.getVisibility();
        boolean shown = parentShown && visibility == View.VISIBLE && view.getAlpha() > 0.01f;
        JSONObject node = new JSONObject();
        node.put("ref", ref);
        node.put("class", view.getClass().getName());
        node.put("frame", new JSONArray().put(at[0]).put(at[1]).put(view.getWidth()).put(view.getHeight()));
        node.put("visibility", visibilityName(visibility));
        node.put("alpha", view.getAlpha());
        node.put("draws", !view.willNotDraw());
        JSONArray traits = new JSONArray();
        if (!view.isEnabled()) traits.put("disabled");
        if (view.isClickable()) traits.put("clickable");
        if (view.isLongClickable()) traits.put("long-clickable");
        if (view.isFocusable()) traits.put("focusable");
        if (view.isFocused()) traits.put("focused");
        if (view.isSelected()) traits.put("selected");
        if (view.canScrollVertically(1) || view.canScrollVertically(-1)) traits.put("scrolls vertically");
        if (view.canScrollHorizontally(1) || view.canScrollHorizontally(-1)) traits.put("scrolls horizontally");
        node.put("traits", traits);
        String id = resourceName(view);
        if (id != null) node.put("id", id);
        String label = labelOf(view);
        if (label != null) node.put("label", label);
        JSONArray children = new JSONArray();
        if (view instanceof ViewGroup && depth < MAX_DEPTH) {
            ViewGroup group = (ViewGroup) view;
            for (int i = 0; i < group.getChildCount(); i++) children.put(describe(group.getChildAt(i), depth + 1, shown));
        }
        node.put("children", children);
        return node;
    }

    private static String visibilityName(int visibility) {
        return visibility == View.VISIBLE ? "visible" : visibility == View.INVISIBLE ? "invisible" : "gone";
    }

    private static String resourceName(View view) {
        int id = view.getId();
        if (id == View.NO_ID || (id >>> 24) == 0) return null;
        try { return view.getResources().getResourceName(id); } catch (Resources.NotFoundException e) { return null; }
    }

    private static String labelOf(View view) {
        CharSequence text = null;
        if (view instanceof TextView) text = ((TextView) view).getText();
        if (text == null || text.length() == 0) text = view.getContentDescription();
        if (text == null || text.length() == 0) return null;
        String string = text.toString();
        return string.length() > 200 ? string.substring(0, 200) : string;
    }

    private View viewFor(String ref) {
        WeakReference<View> reference = views.get(ref);
        return reference != null ? reference.get() : null;
    }

    // MARK: Properties

    private JSONObject prop(String key, String title, String group, String type, Object value, boolean readOnly) throws JSONException {
        return new JSONObject().put("key", key).put("title", title).put("group", group).put("type", type)
                .put("value", value == null ? JSONObject.NULL : value).put("readonly", readOnly);
    }

    private JSONObject number(String key, String title, String group, double value, double min, double max, double step) throws JSONException {
        return prop(key, title, group, "number", value, false).put("min", min).put("max", max).put("step", step);
    }

    private JSONObject choice(String key, String title, String group, String value, String... options) throws JSONException {
        JSONArray list = new JSONArray();
        for (String option : options) list.put(option);
        return prop(key, title, group, "choice", value, false).put("options", list);
    }

    private JSONArray properties(View view) throws JSONException {
        List<JSONObject> list = new ArrayList<>();
        list.add(prop("class", "Class", "Identity", "info", view.getClass().getName(), true));
        StringBuilder chain = new StringBuilder();
        Class<?> parent = view.getClass().getSuperclass();
        for (int i = 0; parent != null && i < 6; i++, parent = parent.getSuperclass()) {
            if (chain.length() > 0) chain.append(" › ");
            chain.append(parent.getSimpleName());
        }
        list.add(prop("superclasses", "Inherits from", "Identity", "info", chain.toString(), true));
        list.add(prop("address", "Address", "Identity", "info", "0x" + Integer.toHexString(System.identityHashCode(view)), true));
        String id = resourceName(view);
        if (id != null) list.add(prop("id", "Identifier", "Identity", "info", id, true));
        list.add(choice("visibility", "Visibility", "Visibility", visibilityName(view.getVisibility()), "visible", "invisible", "gone"));
        list.add(number("alpha", "Alpha", "Visibility", view.getAlpha(), 0, 1, 0.05));
        list.add(prop("enabled", "Enabled", "Visibility", "bool", view.isEnabled(), false));
        list.add(prop("clickable", "Clickable", "Visibility", "bool", view.isClickable(), false));
        list.add(number("width", "Width (px)", "Layout", view.getWidth(), 0, 4000, 1));
        list.add(number("height", "Height (px)", "Layout", view.getHeight(), 0, 4000, 1));
        list.add(number("translationX", "Translation X", "Layout", view.getTranslationX(), -2000, 2000, 1));
        list.add(number("translationY", "Translation Y", "Layout", view.getTranslationY(), -2000, 2000, 1));
        list.add(number("scaleX", "Scale X", "Layout", view.getScaleX(), 0, 4, 0.05));
        list.add(number("scaleY", "Scale Y", "Layout", view.getScaleY(), 0, 4, 0.05));
        list.add(number("rotation", "Rotation", "Layout", view.getRotation(), -360, 360, 1));
        list.add(prop("backgroundColor", "Background", "Appearance", "color", hexOfBackground(view), false));
        list.add(number("elevation", "Elevation", "Appearance", view.getElevation(), 0, 100, 1));
        if (view instanceof ViewGroup) list.add(prop("clipChildren", "Clips children", "Appearance", "bool", ((ViewGroup) view).getClipChildren(), false));
        if (view instanceof TextView) {
            TextView text = (TextView) view;
            list.add(prop("text", "Text", "Text", "string", String.valueOf(text.getText()), false));
            list.add(prop("textColor", "Text color", "Text", "color", hex(text.getCurrentTextColor()), false));
            list.add(number("textSize", "Text size (sp)", "Text", text.getTextSize() / text.getResources().getDisplayMetrics().scaledDensity, 4, 120, 1));
            list.add(number("maxLines", "Max lines", "Text", text.getMaxLines() == Integer.MAX_VALUE ? 0 : text.getMaxLines(), 0, 20, 1));
        }
        CharSequence description = view.getContentDescription();
        list.add(prop("contentDescription", "Content description", "Accessibility", "string", description == null ? null : description.toString(), false));
        String prefix = ref(view) + "|";
        JSONArray result = new JSONArray();
        for (JSONObject entry : list) {
            if (originals.containsKey(prefix + entry.getString("key"))) entry.put("edited", true);
            result.put(entry);
        }
        return result;
    }

    private static String ref(View view) { return "0x" + Integer.toHexString(System.identityHashCode(view)); }

    private static String hex(int argb) {
        return String.format(Locale.US, "#%02X%02X%02X%02X", (argb >> 16) & 0xFF, (argb >> 8) & 0xFF, argb & 0xFF, (argb >>> 24) & 0xFF);
    }

    private static String hexOfBackground(View view) {
        Drawable background = view.getBackground();
        return background instanceof ColorDrawable ? hex(((ColorDrawable) background).getColor()) : null;
    }

    /** `#RRGGBB` or `#RRGGBBAA` as the ARGB integer Android uses, or null when it is not one. */
    private static Integer parseColor(Object value) {
        if (!(value instanceof String)) return null;
        String text = ((String) value).replace("#", "");
        try {
            long number = Long.parseLong(text, 16);
            if (text.length() == 6) return (int) (0xFF000000L | number);
            if (text.length() == 8) return (int) (((number & 0xFF) << 24) | (number >>> 8));
        } catch (NumberFormatException ignored) { }
        return null;
    }

    private Object currentValue(View view, String key) throws JSONException {
        JSONArray all = properties(view);
        for (int i = 0; i < all.length(); i++) {
            JSONObject entry = all.getJSONObject(i);
            if (entry.getString("key").equals(key) && !entry.getBoolean("readonly")) return entry.get("value");
        }
        return null;
    }

    private String set(View view, String key, Object value) throws JSONException {
        String original = ref(view) + "|" + key;
        if (!originals.containsKey(original)) {
            Object before = currentValue(view, key);
            if (before != null) originals.put(original, before);
        }
        return apply(view, key, value);
    }

    private String apply(View view, String key, Object value) {
        boolean none = value == null || value == JSONObject.NULL;
        try {
            switch (key) {
                case "visibility": {
                    String name = String.valueOf(value);
                    if ("visible".equals(name)) view.setVisibility(View.VISIBLE);
                    else if ("invisible".equals(name)) view.setVisibility(View.INVISIBLE);
                    else if ("gone".equals(name)) view.setVisibility(View.GONE);
                    else return "Visibility is visible, invisible or gone";
                    break;
                }
                case "alpha": view.setAlpha((float) Math.max(0, Math.min(1, ((Number) value).doubleValue()))); break;
                case "enabled": view.setEnabled((Boolean) value); break;
                case "clickable": view.setClickable((Boolean) value); break;
                case "width":
                case "height": {
                    ViewGroup.LayoutParams params = view.getLayoutParams();
                    if (params == null) return "This view has no layout to change";
                    int size = (int) Math.round(((Number) value).doubleValue());
                    if ("width".equals(key)) params.width = size; else params.height = size;
                    view.setLayoutParams(params);
                    break;
                }
                case "translationX": view.setTranslationX(((Number) value).floatValue()); break;
                case "translationY": view.setTranslationY(((Number) value).floatValue()); break;
                case "scaleX": view.setScaleX(((Number) value).floatValue()); break;
                case "scaleY": view.setScaleY(((Number) value).floatValue()); break;
                case "rotation": view.setRotation(((Number) value).floatValue()); break;
                case "elevation": view.setElevation(((Number) value).floatValue()); break;
                case "backgroundColor": {
                    Integer color = none ? null : parseColor(value);
                    if (!none && color == null) return "A color is #RRGGBB or #RRGGBBAA";
                    view.setBackground(color == null ? null : new ColorDrawable(color));
                    break;
                }
                case "clipChildren":
                    if (!(view instanceof ViewGroup)) return "This view has no children to clip";
                    ((ViewGroup) view).setClipChildren((Boolean) value);
                    break;
                case "text":
                    if (!(view instanceof TextView)) return "This view has no text";
                    ((TextView) view).setText(none ? "" : String.valueOf(value));
                    break;
                case "textColor": {
                    if (!(view instanceof TextView)) return "This view has no text";
                    Integer color = parseColor(value);
                    if (color == null) return "A color is #RRGGBB or #RRGGBBAA";
                    ((TextView) view).setTextColor(color);
                    break;
                }
                case "textSize":
                    if (!(view instanceof TextView)) return "This view has no text";
                    ((TextView) view).setTextSize(TypedValue.COMPLEX_UNIT_SP, ((Number) value).floatValue());
                    break;
                case "maxLines": {
                    if (!(view instanceof TextView)) return "This view has no text";
                    int lines = ((Number) value).intValue();
                    ((TextView) view).setMaxLines(lines <= 0 ? Integer.MAX_VALUE : lines);
                    break;
                }
                case "contentDescription": view.setContentDescription(none ? null : String.valueOf(value)); break;
                default: return "This view has no property “" + key + "” to change";
            }
        } catch (ClassCastException error) {
            return "The value for “" + key + "” is not the kind it takes";
        }
        view.invalidate();
        return null;
    }

    private void reset(String ref) {
        for (String entry : new ArrayList<>(originals.keySet())) {
            String[] parts = entry.split("\\|", 2);
            if (ref != null && !parts[0].equals(ref)) continue;
            View view = viewFor(parts[0]);
            if (view != null) apply(view, parts[1], originals.get(entry));
            originals.remove(entry);
        }
    }
}
