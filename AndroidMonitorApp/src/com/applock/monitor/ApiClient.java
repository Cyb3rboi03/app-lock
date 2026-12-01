package com.applock.monitor;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.net.Uri;
import android.util.Base64;
import org.json.JSONArray;
import org.json.JSONObject;
import java.io.BufferedReader;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import javax.crypto.Cipher;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

public final class ApiClient {
    private ApiClient() {}

    @FunctionalInterface
    private interface EndpointCall<T> {
        T invoke(String baseUrl) throws Exception;
    }

    private static <T> T callWithFailover(Context ctx, EndpointCall<T> fn) throws Exception {
        String[] candidates = MonitorPrefs.getCandidateServerUrls(ctx);
        Exception lastErr = null;
        for (String candidate : candidates) {
            try {
                T result = fn.invoke(candidate);
                MonitorPrefs.updateKnownEndpoints(ctx, candidate, "", "");
                return result;
            } catch (SecurityException se) {
                throw se;
            } catch (HttpStatusException httpEx) {
                if (httpEx.code >= 400 && httpEx.code < 500) {
                    MonitorPrefs.updateKnownEndpoints(ctx, candidate, "", "");
                    throw httpEx;
                }
                lastErr = httpEx;
            } catch (Exception netErr) {
                lastErr = netErr;
            }
        }

        // All saved local/remote URLs failed (e.g., user is away on mobile data & Mac rotated Quick Tunnel):
        // Automatically query the encrypted beacon using the paired token to discover the new HTTPS URL!
        String token = MonitorPrefs.getToken(ctx);
        if (!token.isEmpty()) {
            try {
                String recoveredRemote = discoverRemoteUrlFromEncryptedBeacon(token);
                if (recoveredRemote != null && !recoveredRemote.isEmpty()) {
                    T result = fn.invoke(recoveredRemote);
                    MonitorPrefs.updateKnownEndpoints(ctx, recoveredRemote, recoveredRemote, "");
                    return result;
                }
            } catch (SecurityException se) {
                throw se;
            } catch (HttpStatusException httpEx) {
                if (httpEx.code >= 400 && httpEx.code < 500) {
                    throw httpEx;
                }
                lastErr = httpEx;
            } catch (Exception beaconErr) {
                if (lastErr == null) lastErr = beaconErr;
            }
        }

        throw lastErr != null ? lastErr : new IllegalStateException("Mac unreachable");
    }

    public static String discoverRemoteUrlFromEncryptedBeacon(String token) throws Exception {
        String trimmedToken = token == null ? "" : token.trim();
        if (trimmedToken.isEmpty()) return null;

        String topic = deriveBeaconTopic(trimmedToken);
        byte[] keyBytes = deriveBeaconKey(trimmedToken);
        URL url = new URL("https://ntfy.sh/" + topic + "/json?poll=1&since=24h");
        HttpURLConnection conn = (HttpURLConnection) url.openConnection();
        conn.setRequestMethod("GET");
        conn.setConnectTimeout(5000);
        conn.setReadTimeout(8000);

        int code = conn.getResponseCode();
        if (code < 200 || code >= 300) {
            conn.disconnect();
            return null;
        }

        ArrayList<String> lines = new ArrayList<>();
        try (BufferedReader reader = new BufferedReader(new InputStreamReader(conn.getInputStream(), StandardCharsets.UTF_8))) {
            String line;
            while ((line = reader.readLine()) != null) {
                if (!line.trim().isEmpty()) {
                    lines.add(line);
                }
            }
        } finally {
            conn.disconnect();
        }

        for (int i = lines.size() - 1; i >= 0; i--) {
            try {
                JSONObject event = new JSONObject(lines.get(i));
                if (!"message".equals(event.optString("event", "message"))) continue;
                String msg = event.optString("message", "");
                String decrypted = decryptBeaconMessage(msg, keyBytes);
                if (decrypted == null) continue;
                JSONObject payload = new JSONObject(decrypted);
                String remote = MonitorPrefs.normalizeBaseUrl(payload.optString("remote", ""));
                if (remote.startsWith("https://")) {
                    return remote;
                }
            } catch (Exception ignored) {}
        }
        return null;
    }

    private static String deriveBeaconTopic(String token) throws Exception {
        byte[] digest = MessageDigest.getInstance("SHA-256")
            .digest(("applock-beacon-topic-v1:" + token).getBytes(StandardCharsets.UTF_8));
        StringBuilder hex = new StringBuilder();
        for (byte b : digest) {
            hex.append(String.format("%02x", b & 0xff));
        }
        return "applk-" + hex.substring(0, 32);
    }

    private static byte[] deriveBeaconKey(String token) throws Exception {
        return MessageDigest.getInstance("SHA-256")
            .digest(("applock-beacon-key-v1:" + token).getBytes(StandardCharsets.UTF_8));
    }

    private static String decryptBeaconMessage(String message, byte[] keyBytes) {
        if (message == null || !message.startsWith("AL1:")) return null;
        try {
            byte[] combined = Base64.decode(message.substring(4).trim(), Base64.DEFAULT);
            if (combined.length <= 28) return null; // 12-byte nonce + 16-byte GCM tag minimum
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            SecretKeySpec keySpec = new SecretKeySpec(keyBytes, "AES");
            GCMParameterSpec gcmSpec = new GCMParameterSpec(128, combined, 0, 12);
            cipher.init(Cipher.DECRYPT_MODE, keySpec, gcmSpec);
            byte[] plain = cipher.doFinal(combined, 12, combined.length - 12);
            return new String(plain, StandardCharsets.UTF_8);
        } catch (Exception ignored) {
            return null;
        }
    }

    public static final class HttpStatusException extends IllegalStateException {
        public final int code;
        public HttpStatusException(int code, String message) {
            super(message);
            this.code = code;
        }
    }

    public static JSONObject fetchStatus(String baseUrl, String token) throws Exception {
        String body = request(baseUrl + "/api/status", "GET", token, null);
        return new JSONObject(body);
    }

    public static JSONObject fetchStatus(Context ctx, String token) throws Exception {
        return callWithFailover(ctx, base -> fetchStatus(base, token));
    }

    public static JSONArray fetchTheftList(Context ctx, String token) throws Exception {
        return callWithFailover(ctx, base -> fetchTheftList(base, token));
    }

    public static JSONArray fetchTheftList(String baseUrl, String token) throws Exception {
        String body = request(baseUrl + "/api/theft", "GET", token, null);
        return new JSONArray(body);
    }

    public static JSONArray fetchEvents(Context ctx, String token) throws Exception {
        return callWithFailover(ctx, base -> fetchEvents(base, token));
    }

    public static JSONArray fetchEvents(String baseUrl, String token) throws Exception {
        String body = request(baseUrl + "/api/events", "GET", token, null);
        return new JSONArray(body);
    }

    public static JSONObject lockAll(Context ctx, String token) throws Exception {
        return callWithFailover(ctx, base -> lockAll(base, token));
    }

    public static JSONObject lockAll(String baseUrl, String token) throws Exception {
        String body = request(baseUrl + "/api/lock-all", "POST", token, "{}");
        return new JSONObject(body);
    }

    public static JSONObject lockApp(Context ctx, String token, String path, String bundleId) throws Exception {
        return callWithFailover(ctx, base -> lockApp(base, token, path, bundleId));
    }

    public static JSONObject lockApp(String baseUrl, String token, String path, String bundleId) throws Exception {
        JSONObject payload = new JSONObject();
        payload.put("path", path);
        payload.put("bundleIdentifier", bundleId);
        String body = request(baseUrl + "/api/app/lock", "POST", token, payload.toString());
        return new JSONObject(body);
    }

    public static JSONObject unlockApp(Context ctx, String token, String id, String bundleId, String path, String faceImageBase64) throws Exception {
        return callWithFailover(ctx, base -> unlockApp(base, token, id, bundleId, path, faceImageBase64));
    }

    public static JSONObject unlockApp(String baseUrl, String token, String id, String bundleId, String path, String faceImageBase64) throws Exception {
        JSONObject payload = new JSONObject();
        payload.put("id", id);
        payload.put("bundleIdentifier", bundleId);
        payload.put("path", path);
        payload.put("faceImageBase64", faceImageBase64);
        String body = request(baseUrl + "/api/app/unlock", "POST", token, payload.toString());
        return new JSONObject(body);
    }

    public static JSONObject unlockFile(Context ctx, String token, String id, String faceImageBase64) throws Exception {
        return callWithFailover(ctx, base -> unlockFile(base, token, id, faceImageBase64));
    }

    public static JSONObject unlockFile(String baseUrl, String token, String id, String faceImageBase64) throws Exception {
        JSONObject payload = new JSONObject();
        payload.put("faceImageBase64", faceImageBase64);
        String body = request(baseUrl + "/api/file/unlock/" + Uri.encode(id), "POST", token, payload.toString());
        return new JSONObject(body);
    }

    public static JSONObject lockFile(Context ctx, String token, String id) throws Exception {
        return callWithFailover(ctx, base -> lockFile(base, token, id));
    }

    public static JSONObject lockFile(String baseUrl, String token, String id) throws Exception {
        String body = request(baseUrl + "/api/file/lock/" + Uri.encode(id), "POST", token, "{}");
        return new JSONObject(body);
    }

    public static JSONObject clearTheftPhotos(Context ctx, String token) throws Exception {
        return callWithFailover(ctx, base -> clearTheftPhotos(base, token));
    }

    public static JSONObject clearTheftPhotos(String baseUrl, String token) throws Exception {
        String body = request(baseUrl + "/api/theft/clear", "POST", token, "{}");
        return new JSONObject(body);
    }

    public static JSONObject clearRecentActivity(Context ctx, String token) throws Exception {
        return callWithFailover(ctx, base -> clearRecentActivity(base, token));
    }

    public static JSONObject clearRecentActivity(String baseUrl, String token) throws Exception {
        String body = request(baseUrl + "/api/events/clear", "POST", token, "{}");
        return new JSONObject(body);
    }

    public static Bitmap fetchTheftPhoto(Context ctx, String token, String filename) throws Exception {
        return callWithFailover(ctx, base -> fetchTheftPhoto(base, token, filename));
    }

    public static Bitmap fetchTheftPhoto(String baseUrl, String token, String filename) throws Exception {
        URL url = new URL(baseUrl + "/api/theft/photo/" + Uri.encode(filename));
        HttpURLConnection conn = (HttpURLConnection) url.openConnection();
        conn.setRequestMethod("GET");
        conn.setConnectTimeout(4500);
        conn.setReadTimeout(10000);
        conn.setRequestProperty("Authorization", "Bearer " + token);
        int code = conn.getResponseCode();
        if (code != 200) {
            throw new HttpStatusException(code, "HTTP " + code);
        }
        try (InputStream is = conn.getInputStream()) {
            return BitmapFactory.decodeStream(is);
        } finally {
            conn.disconnect();
        }
    }

    private static String request(String fullUrl, String method, String token, String jsonBody) throws Exception {
        URL url = new URL(fullUrl);
        HttpURLConnection conn = (HttpURLConnection) url.openConnection();
        conn.setRequestMethod(method);
        conn.setConnectTimeout(4500);
        conn.setReadTimeout(10000);
        conn.setRequestProperty("Authorization", "Bearer " + token);
        conn.setRequestProperty("Accept", "application/json");

        if (jsonBody != null && "POST".equals(method)) {
            byte[] bytes = jsonBody.getBytes(StandardCharsets.UTF_8);
            conn.setDoOutput(true);
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8");
            conn.setFixedLengthStreamingMode(bytes.length);
            try (OutputStream os = conn.getOutputStream()) {
                os.write(bytes);
            }
        }

        int code = conn.getResponseCode();
        InputStream stream = (code >= 200 && code < 300) ? conn.getInputStream() : conn.getErrorStream();
        StringBuilder sb = new StringBuilder();
        if (stream != null) {
            try (BufferedReader reader = new BufferedReader(new InputStreamReader(stream, StandardCharsets.UTF_8))) {
                String line;
                while ((line = reader.readLine()) != null) {
                    sb.append(line);
                }
            }
        }
        conn.disconnect();

        if (code == 401) {
            throw new SecurityException("Unauthorized: invalid pairing token");
        }
        if (code < 200 || code >= 300) {
            throw new HttpStatusException(code, "Server returned HTTP " + code + ": " + sb.toString());
        }
        return sb.toString();
    }
}
