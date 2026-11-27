package com.orungrader.app;

import java.util.HashMap;
import java.util.Locale;
import java.util.Map;

/** Which files the page may hand to the app (bytes only), with safe names and type checks. */
public final class FilePolicy {
    private static final Map<String, String> TYPES = new HashMap<>();
    static {
        TYPES.put("pdf", "application/pdf");
        TYPES.put("xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet");
        TYPES.put("xls", "application/vnd.ms-excel");
        TYPES.put("csv", "text/csv");
        TYPES.put("png", "image/png");
        TYPES.put("jpg", "image/jpeg");
        TYPES.put("jpeg", "image/jpeg");
        TYPES.put("zip", "application/zip");
    }

    private FilePolicy() { }

    /** Returns a safe file name with an accepted extension, or null. */
    public static String safeName(String raw, String mime) {
        String base = raw == null ? "export" : raw.replace('\\', '/');
        base = base.substring(base.lastIndexOf('/') + 1);
        int dot = base.lastIndexOf('.');
        if (dot <= 0 || dot == base.length() - 1) return null;
        String ext = base.substring(dot + 1).toLowerCase(Locale.ROOT);
        if (!TYPES.containsKey(ext)) return null;
        String stem = base.substring(0, dot).replaceAll("[\\p{Cntrl}/\\\\:<>\"|?*\\u202A-\\u202E\\u2066-\\u2069]", "").trim();
        while (stem.startsWith(".")) stem = stem.substring(1);
        if (stem.length() > 100) stem = stem.substring(0, 100);
        if (stem.isEmpty()) stem = "export";
        return stem + "." + ext;
    }

    public static String mimeFor(String name) {
        String ext = name.substring(name.lastIndexOf('.') + 1).toLowerCase(Locale.ROOT);
        String m = TYPES.get(ext);
        return m == null ? "application/octet-stream" : m;
    }

    public static boolean validHeader(byte[] b, String name) {
        String ext = name.substring(name.lastIndexOf('.') + 1).toLowerCase(Locale.ROOT);
        if (b == null || b.length == 0) return false;
        switch (ext) {
            case "pdf": return starts(b, 0x25, 0x50, 0x44, 0x46, 0x2D);
            case "xlsx": case "zip": return starts(b, 0x50, 0x4B, 0x03, 0x04) || starts(b, 0x50, 0x4B, 0x05, 0x06);
            case "xls": return starts(b, 0xD0, 0xCF, 0x11, 0xE0) || starts(b, 0x50, 0x4B, 0x03, 0x04);
            case "png": return starts(b, 0x89, 0x50, 0x4E, 0x47);
            case "jpg": case "jpeg": return starts(b, 0xFF, 0xD8, 0xFF);
            case "csv": for (byte x : b) if (x == 0) return false; return true;
            default: return false;
        }
    }

    private static boolean starts(byte[] b, int... sig) {
        if (b.length < sig.length) return false;
        for (int i = 0; i < sig.length; i++) if ((b[i] & 0xFF) != sig[i]) return false;
        return true;
    }
}
