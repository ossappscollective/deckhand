package com.deckhand.inspector;

/**
 * What the agent calls in the app's process. Started once: a second attach of the same version does nothing, and the
 * inspector ends with the process.
 */
public final class Entry {
    private Entry() {}

    /** options: {@code socket=<abstract socket name>;version=<build of the inspector>}. */
    public static void start(String options) {
        synchronized (Entry.class) {
            // each attach loads the dex in a class loader of its own, so a static flag would not be seen: ask the process
            if (System.getProperty("deckhand.inspector") != null) return;
            System.setProperty("deckhand.inspector", "1");
        }
        String socket = "deckhand-inspector";
        for (String part : options.split(";")) {
            if (part.startsWith("socket=")) socket = part.substring("socket=".length());
        }
        new Inspector(socket).start();
    }
}
