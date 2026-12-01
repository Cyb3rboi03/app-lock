package com.applock.monitor;

import android.content.Context;
import android.content.SharedPreferences;

public final class MonitorPrefs {
    private static final String PREFS_NAME = "applock_monitor_prefs";
    private static final String KEY_SERVER_URL = "server_url";
    private static final String KEY_REMOTE_URL = "remote_tunnel_url";
    private static final String KEY_LOCAL_URL = "local_server_url";
    private static final String KEY_TOKEN = "token";
    private static final String KEY_LAST_THEFT_FILE = "last_theft_file";

    private MonitorPrefs() {}

    public static void savePairing(Context ctx, String serverUrl, String token) {
        savePairing(ctx, serverUrl, token, "", "");
    }

    public static void savePairing(Context ctx, String serverUrl, String token, String remoteUrl, String localUrl) {
        String normPrimary = normalizeBaseUrl(serverUrl);
        String normRemote = normalizeBaseUrl(remoteUrl);
        String normLocal = normalizeBaseUrl(localUrl);
        if (normRemote.isEmpty() && normPrimary.startsWith("https://")) {
            normRemote = normPrimary;
        }
        if (normLocal.isEmpty() && (normPrimary.startsWith("http://"))) {
            normLocal = normPrimary;
        }
        SharedPreferences prefs = ctx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        prefs.edit()
            .putString(KEY_SERVER_URL, normPrimary)
            .putString(KEY_REMOTE_URL, normRemote)
            .putString(KEY_LOCAL_URL, normLocal)
            .putString(KEY_TOKEN, token.trim())
            .apply();
    }

    public static void updateKnownEndpoints(Context ctx, String workingUrl, String remoteUrl, String localUrl) {
        SharedPreferences prefs = ctx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        SharedPreferences.Editor ed = prefs.edit();
        String normWorking = normalizeBaseUrl(workingUrl);
        if (!normWorking.isEmpty()) ed.putString(KEY_SERVER_URL, normWorking);
        String normRemote = normalizeBaseUrl(remoteUrl);
        if (!normRemote.isEmpty()) ed.putString(KEY_REMOTE_URL, normRemote);
        String normLocal = normalizeBaseUrl(localUrl);
        if (!normLocal.isEmpty()) ed.putString(KEY_LOCAL_URL, normLocal);
        ed.apply();
    }

    public static String[] getCandidateServerUrls(Context ctx) {
        SharedPreferences prefs = ctx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        String primary = normalizeBaseUrl(prefs.getString(KEY_SERVER_URL, ""));
        String remote = normalizeBaseUrl(prefs.getString(KEY_REMOTE_URL, ""));
        String local = normalizeBaseUrl(prefs.getString(KEY_LOCAL_URL, ""));

        java.util.ArrayList<String> list = new java.util.ArrayList<>();
        if (!primary.isEmpty()) list.add(primary);
        if (!remote.isEmpty() && !list.contains(remote)) list.add(remote);
        if (!local.isEmpty() && !list.contains(local)) list.add(local);
        return list.toArray(new String[0]);
    }

    public static String getServerUrl(Context ctx) {
        return ctx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).getString(KEY_SERVER_URL, "");
    }

    public static String getToken(Context ctx) {
        return ctx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).getString(KEY_TOKEN, "");
    }

    public static boolean isPaired(Context ctx) {
        return !getServerUrl(ctx).isEmpty() && !getToken(ctx).isEmpty();
    }

    public static String getLastTheftFilename(Context ctx) {
        return ctx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).getString(KEY_LAST_THEFT_FILE, "");
    }

    public static void setLastTheftFilename(Context ctx, String filename) {
        ctx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_LAST_THEFT_FILE, filename)
            .apply();
    }

    public static String normalizeBaseUrl(String raw) {
        String s = raw == null ? "" : raw.trim();
        while (s.endsWith("/")) {
            s = s.substring(0, s.length() - 1);
        }
        return s;
    }
}
