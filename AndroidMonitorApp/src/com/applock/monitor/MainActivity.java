package com.applock.monitor;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.Color;
import android.graphics.drawable.GradientDrawable;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.Editable;
import android.text.TextUtils;
import android.text.TextWatcher;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.EditText;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;
import org.json.JSONArray;
import org.json.JSONObject;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public class MainActivity extends Activity {
    private static final int TAB_APPS = 0;
    private static final int TAB_FILES = 1;
    private static final int TAB_THEFT = 2;
    private static final int TAB_EVENTS = 3;
    private static final int REQ_FACE_UNLOCK = 109;

    private TextView txtHeaderTitle;
    private TextView txtHeaderStatus;
    private TextView metricApps;
    private TextView metricFiles;
    private TextView metricUnlocked;
    private TextView metricTheft;

    private Button tabApps;
    private Button tabFiles;
    private Button tabTheft;
    private Button tabEvents;

    private LinearLayout paneApps;
    private LinearLayout paneFiles;
    private LinearLayout paneTheft;
    private LinearLayout paneEvents;

    private EditText inputAppSearch;
    private LinearLayout containerApps;
    private LinearLayout containerFiles;
    private LinearLayout containerTheft;
    private LinearLayout containerEvents;

    private int activeTab = TAB_APPS;
    private JSONObject latestStatus;
    private String lastAppsSig = "";
    private String lastFilesSig = "";
    private String lastTheftSig = "";
    private String lastEventsSig = "";

    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final Runnable pollTask = new Runnable() {
        @Override
        public void run() {
            refreshDashboard();
            mainHandler.postDelayed(this, 2500);
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        if (!MonitorPrefs.isPaired(this)) {
            startActivity(new Intent(this, PairActivity.class));
            finish();
            return;
        }

        setContentView(R.layout.activity_main);
        View mainRoot = findViewById(R.id.mainContentRoot);
        UiResponsiveHelper.applyEdgeToEdgeInsets(mainRoot);
        UiResponsiveHelper.capContentWidth(this, mainRoot, 680);

        txtHeaderTitle = findViewById(R.id.txtHeaderTitle);
        txtHeaderStatus = findViewById(R.id.txtHeaderStatus);
        metricApps = findViewById(R.id.metricApps);
        metricFiles = findViewById(R.id.metricFiles);
        metricUnlocked = findViewById(R.id.metricUnlocked);
        metricTheft = findViewById(R.id.metricTheft);

        tabApps = findViewById(R.id.tabApps);
        tabFiles = findViewById(R.id.tabFiles);
        tabTheft = findViewById(R.id.tabTheft);
        tabEvents = findViewById(R.id.tabEvents);

        paneApps = findViewById(R.id.paneApps);
        paneFiles = findViewById(R.id.paneFiles);
        paneTheft = findViewById(R.id.paneTheft);
        paneEvents = findViewById(R.id.paneEvents);

        inputAppSearch = findViewById(R.id.inputAppSearch);
        containerApps = findViewById(R.id.containerApps);
        containerFiles = findViewById(R.id.containerFiles);
        containerTheft = findViewById(R.id.containerTheft);
        containerEvents = findViewById(R.id.containerEvents);

        findViewById(R.id.btnRefresh).setOnClickListener(v -> refreshDashboard());
        findViewById(R.id.btnPairSettings).setOnClickListener(v ->
            startActivity(new Intent(this, PairActivity.class))
        );
        findViewById(R.id.btnLockAll).setOnClickListener(v -> triggerLockAll());

        findViewById(R.id.btnClearTheft).setOnClickListener(v -> confirmAndClearTheft());
        findViewById(R.id.btnClearEvents).setOnClickListener(v -> confirmAndClearActivity());

        tabApps.setOnClickListener(v -> selectTab(TAB_APPS));
        tabFiles.setOnClickListener(v -> selectTab(TAB_FILES));
        tabTheft.setOnClickListener(v -> selectTab(TAB_THEFT));
        tabEvents.setOnClickListener(v -> selectTab(TAB_EVENTS));

        inputAppSearch.addTextChangedListener(new TextWatcher() {
            @Override public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            @Override public void onTextChanged(CharSequence s, int start, int before, int count) {
                if (latestStatus != null) renderAppsMenu(latestStatus);
            }
            @Override public void afterTextChanged(Editable s) {}
        });

        selectTab(TAB_APPS);
        requestNotificationPermissionIfNeeded();
        startBackgroundMonitorService();
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (!MonitorPrefs.isPaired(this)) {
            startActivity(new Intent(this, PairActivity.class));
            finish();
            return;
        }
        mainHandler.removeCallbacks(pollTask);
        mainHandler.post(pollTask);
    }

    @Override
    protected void onPause() {
        super.onPause();
        mainHandler.removeCallbacks(pollTask);
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == REQ_FACE_UNLOCK && resultCode == RESULT_OK) {
            refreshDashboard();
        }
    }

    private void selectTab(int tab) {
        activeTab = tab;
        paneApps.setVisibility(tab == TAB_APPS ? View.VISIBLE : View.GONE);
        paneFiles.setVisibility(tab == TAB_FILES ? View.VISIBLE : View.GONE);
        paneTheft.setVisibility(tab == TAB_THEFT ? View.VISIBLE : View.GONE);
        paneEvents.setVisibility(tab == TAB_EVENTS ? View.VISIBLE : View.GONE);

        styleTabButton(tabApps, tab == TAB_APPS);
        styleTabButton(tabFiles, tab == TAB_FILES);
        styleTabButton(tabTheft, tab == TAB_THEFT);
        styleTabButton(tabEvents, tab == TAB_EVENTS);
    }

    private void styleTabButton(Button btn, boolean selected) {
        btn.setBackgroundResource(selected ? R.drawable.bg_button_blue : R.drawable.bg_card);
        btn.setTextColor(Color.parseColor(selected ? "#FFFFFF" : "#94A3B8"));
    }

    private void requestNotificationPermissionIfNeeded() {
        if (Build.VERSION.SDK_INT >= 33) {
            if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, 42);
            }
        }
    }

    private void startBackgroundMonitorService() {
        try {
            startForegroundService(new Intent(this, MonitorService.class));
        } catch (Exception ignored) {}
    }

    private void triggerLockAll() {
        final String token = MonitorPrefs.getToken(this);
        executor.execute(() -> {
            try {
                ApiClient.lockAll(this, token);
                runOnUiThread(() -> {
                    Toast.makeText(this, "All apps and files locked on Mac", Toast.LENGTH_SHORT).show();
                    refreshDashboard();
                });
            } catch (Exception e) {
                runOnUiThread(() ->
                    Toast.makeText(this, "Lock failed: " + e.getMessage(), Toast.LENGTH_SHORT).show()
                );
            }
        });
    }

    private void triggerLockApp(String path, String bundleId, String name) {
        final String token = MonitorPrefs.getToken(this);
        executor.execute(() -> {
            try {
                ApiClient.lockApp(this, token, path, bundleId);
                runOnUiThread(() -> {
                    Toast.makeText(this, name + " Locked", Toast.LENGTH_SHORT).show();
                    refreshDashboard();
                });
            } catch (Exception e) {
                runOnUiThread(() ->
                    Toast.makeText(this, "Lock failed: " + e.getMessage(), Toast.LENGTH_SHORT).show()
                );
            }
        });
    }

    private void triggerUnlockApp(String id, String bundleId, String path, String name) {
        Intent intent = new Intent(this, FaceUnlockActivity.class);
        intent.putExtra(FaceUnlockActivity.EXTRA_MODE, "app");
        intent.putExtra(FaceUnlockActivity.EXTRA_ID, id);
        intent.putExtra(FaceUnlockActivity.EXTRA_BUNDLE_ID, bundleId);
        intent.putExtra(FaceUnlockActivity.EXTRA_PATH, path);
        intent.putExtra(FaceUnlockActivity.EXTRA_NAME, name);
        startActivityForResult(intent, REQ_FACE_UNLOCK);
    }

    private void triggerLockFile(String id, String name) {
        final String token = MonitorPrefs.getToken(this);
        executor.execute(() -> {
            try {
                ApiClient.lockFile(this, token, id);
                runOnUiThread(() -> {
                    Toast.makeText(this, name + " Locked", Toast.LENGTH_SHORT).show();
                    refreshDashboard();
                });
            } catch (Exception e) {
                runOnUiThread(() ->
                    Toast.makeText(this, "Lock failed: " + e.getMessage(), Toast.LENGTH_SHORT).show()
                );
            }
        });
    }

    private void triggerUnlockFile(String id, String name) {
        Intent intent = new Intent(this, FaceUnlockActivity.class);
        intent.putExtra(FaceUnlockActivity.EXTRA_MODE, "file");
        intent.putExtra(FaceUnlockActivity.EXTRA_ID, id);
        intent.putExtra(FaceUnlockActivity.EXTRA_NAME, name);
        startActivityForResult(intent, REQ_FACE_UNLOCK);
    }

    private void confirmAndClearTheft() {
        new AlertDialog.Builder(this)
            .setTitle("Clear Theft Photos")
            .setMessage("Delete all captured intruder photos from your Mac's theft folder?")
            .setPositiveButton("Clear Photos", (d, w) -> {
                final String token = MonitorPrefs.getToken(this);
                executor.execute(() -> {
                    try {
                        ApiClient.clearTheftPhotos(this, token);
                        MonitorPrefs.setLastTheftFilename(this, "");
                        runOnUiThread(() -> {
                            Toast.makeText(this, "Cleared theft photos", Toast.LENGTH_SHORT).show();
                            refreshDashboard();
                        });
                    } catch (Exception e) {
                        runOnUiThread(() ->
                            Toast.makeText(this, "Clear failed: " + e.getMessage(), Toast.LENGTH_SHORT).show()
                        );
                    }
                });
            })
            .setNegativeButton("Cancel", null)
            .show();
    }

    private void confirmAndClearActivity() {
        new AlertDialog.Builder(this)
            .setTitle("Clear Recent Activity")
            .setMessage("Clear all entries in your Mac AppLock activity log?")
            .setPositiveButton("Clear Activity", (d, w) -> {
                final String token = MonitorPrefs.getToken(this);
                executor.execute(() -> {
                    try {
                        ApiClient.clearRecentActivity(this, token);
                        runOnUiThread(() -> {
                            Toast.makeText(this, "Cleared recent activity", Toast.LENGTH_SHORT).show();
                            refreshDashboard();
                        });
                    } catch (Exception e) {
                        runOnUiThread(() ->
                            Toast.makeText(this, "Clear failed: " + e.getMessage(), Toast.LENGTH_SHORT).show()
                        );
                    }
                });
            })
            .setNegativeButton("Cancel", null)
            .show();
    }

    private void refreshDashboard() {
        final String token = MonitorPrefs.getToken(this);
        if (MonitorPrefs.getCandidateServerUrls(this).length == 0 || token.isEmpty()) return;

        executor.execute(() -> {
            try {
                JSONObject status = ApiClient.fetchStatus(this, token);
                MonitorPrefs.updateKnownEndpoints(
                    this,
                    "",
                    status.optString("remoteTunnelUrl", ""),
                    status.optString("localServerUrl", "")
                );
                final String activeUrl = MonitorPrefs.getServerUrl(this);
                JSONArray theft = ApiClient.fetchTheftList(this, token);
                JSONArray events = ApiClient.fetchEvents(this, token);

                runOnUiThread(() -> renderDashboard(activeUrl, token, status, theft, events));
            } catch (Exception e) {
                runOnUiThread(() -> txtHeaderStatus.setText("Offline / Error: " + e.getMessage()));
            }
        });
    }

    private void renderDashboard(
        String baseUrl,
        String token,
        JSONObject status,
        JSONArray theft,
        JSONArray events
    ) {
        this.latestStatus = status;
        String devName = status.optString("deviceName", "Mac");
        String hw = status.optString("hardwareID", "");
        txtHeaderTitle.setText(devName + " • AppLock");
        txtHeaderStatus.setText("Connected (" + (baseUrl.startsWith("https://") ? "Anywhere HTTPS Tunnel" : "Local Wi-Fi") + ") • ID " + hw);

        metricApps.setText(String.valueOf(status.optInt("lockedAppsCount", 0)));
        metricFiles.setText(String.valueOf(status.optInt("lockedFilesCount", 0)));
        int totalUnlocked = Math.max(0, status.optInt("totalAppsCount", 0) - status.optInt("lockedAppsCount", 0))
            + status.optInt("unlockedFilesCount", 0);
        metricUnlocked.setText(String.valueOf(totalUnlocked));
        metricTheft.setText(String.valueOf(status.optInt("theftPhotoCount", 0)));

        renderAppsMenu(status);
        renderFilesList(status);
        renderTheftPhotos(baseUrl, token, theft);
        renderEvents(events);
    }

    private LinearLayout makeRowLeftColumn() {
        LinearLayout left = new LinearLayout(this);
        left.setOrientation(LinearLayout.VERTICAL);
        LinearLayout.LayoutParams leftLp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        leftLp.rightMargin = dp(10);
        left.setLayoutParams(leftLp);
        return left;
    }

    private Button makeRowActionButton(boolean isLocked) {
        Button btn = new Button(this);
        btn.setAllCaps(false);
        btn.setTextColor(Color.WHITE);
        btn.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12);
        btn.setMinimumWidth(0);
        btn.setMinWidth(0);
        btn.setMinimumHeight(dp(40));
        btn.setMinHeight(dp(40));
        btn.setPadding(dp(14), dp(8), dp(14), dp(8));
        btn.setText(isLocked ? "Unlock" : "Lock");
        btn.setBackgroundResource(isLocked ? R.drawable.bg_button_blue : R.drawable.bg_button_red);
        return btn;
    }

    private void renderAppsMenu(JSONObject status) {
        JSONArray apps = status.optJSONArray("apps");
        String query = inputAppSearch.getText().toString().trim().toLowerCase();
        String sig = query + "|" + (apps != null ? apps.toString() : "[]");
        if (sig.equals(lastAppsSig)) {
            return;
        }
        lastAppsSig = sig;
        containerApps.removeAllViews();

        if (apps == null || apps.length() == 0) {
            containerApps.addView(makeEmptyText("No Mac apps reported yet."));
            return;
        }
        int shown = 0;

        for (int i = 0; i < apps.length(); i++) {
            JSONObject app = apps.optJSONObject(i);
            if (app == null) continue;
            final String name = app.optString("displayName", "App");
            if (!query.isEmpty() && !name.toLowerCase().contains(query)) continue;

            final String id = app.optString("id", "");
            final String bundleId = app.optString("bundleIdentifier", "");
            final String path = app.optString("path", "");
            final String mode = app.optString("mode", "");
            final boolean isLocked = app.optBoolean("isLocked", false);
            final boolean isRunning = app.optBoolean("isRunningOnMac", false);
            final boolean canToggle = app.optBoolean("canToggleLock", true);

            LinearLayout row = makeCardLayout(false);
            row.setOrientation(LinearLayout.HORIZONTAL);
            row.setGravity(Gravity.CENTER_VERTICAL);

            LinearLayout left = makeRowLeftColumn();

            TextView title = new TextView(this);
            title.setText(name);
            title.setTextColor(Color.parseColor("#E2E8F0"));
            title.setTextSize(TypedValue.COMPLEX_UNIT_SP, 15);
            title.setMaxLines(2);
            title.setEllipsize(TextUtils.TruncateAt.END);

            TextView statusLine = new TextView(this);
            String statusText = (isLocked ? "Locked" : "Unlocked")
                + (!isLocked && isRunning ? " • Open on Mac" : "")
                + " • " + mode;
            statusLine.setText(statusText);
            statusLine.setTextColor(Color.parseColor(isLocked ? "#4ADE80" : "#FB923C"));
            statusLine.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12);
            statusLine.setMaxLines(2);
            statusLine.setEllipsize(TextUtils.TruncateAt.END);

            left.addView(title);
            left.addView(statusLine);
            row.addView(left);

            if (canToggle) {
                Button actionBtn = makeRowActionButton(isLocked);
                if (isLocked) {
                    actionBtn.setOnClickListener(v -> triggerUnlockApp(id, bundleId, path, name));
                } else {
                    actionBtn.setOnClickListener(v -> triggerLockApp(path, bundleId, name));
                }
                row.addView(actionBtn);
            }

            containerApps.addView(row);
            shown++;
        }

        if (shown == 0) {
            containerApps.addView(makeEmptyText("No apps match \"" + query + "\"."));
        }
    }

    private void renderFilesList(JSONObject status) {
        JSONArray files = status.optJSONArray("files");
        String sig = files != null ? files.toString() : "[]";
        if (sig.equals(lastFilesSig)) {
            return;
        }
        lastFilesSig = sig;
        containerFiles.removeAllViews();

        if (files == null || files.length() == 0) {
            containerFiles.addView(makeEmptyText("No encrypted files or folders yet. Add them in Mac AppLock > Files & Folders."));
            return;
        }
        for (int i = 0; i < files.length(); i++) {
            JSONObject item = files.optJSONObject(i);
            if (item == null) continue;
            final String id = item.optString("id", "");
            final String name = item.optString("displayName", "Item");
            final boolean isDir = item.optBoolean("isDirectory", false);
            final String mode = item.optString("mode", "");
            final boolean isLocked = item.optBoolean("isLocked", true);

            LinearLayout row = makeCardLayout(false);
            row.setOrientation(LinearLayout.HORIZONTAL);
            row.setGravity(Gravity.CENTER_VERTICAL);

            LinearLayout left = makeRowLeftColumn();

            TextView title = new TextView(this);
            title.setText((isDir ? "[Folder] " : "[File] ") + name);
            title.setTextColor(Color.parseColor("#E2E8F0"));
            title.setTextSize(TypedValue.COMPLEX_UNIT_SP, 15);
            title.setMaxLines(2);
            title.setEllipsize(TextUtils.TruncateAt.END);

            TextView sub = new TextView(this);
            sub.setText((isLocked ? "Locked" : "Unlocked") + " • " + mode);
            sub.setTextColor(Color.parseColor(isLocked ? "#4ADE80" : "#FB923C"));
            sub.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12);
            sub.setMaxLines(2);
            sub.setEllipsize(TextUtils.TruncateAt.END);

            left.addView(title);
            left.addView(sub);
            row.addView(left);

            Button btn = makeRowActionButton(isLocked);
            if (isLocked) {
                btn.setOnClickListener(v -> triggerUnlockFile(id, name));
            } else {
                btn.setOnClickListener(v -> triggerLockFile(id, name));
            }
            row.addView(btn);
            containerFiles.addView(row);
        }
    }

    private void renderTheftPhotos(String baseUrl, String token, JSONArray theft) {
        String sig = baseUrl + "|" + theft.toString();
        if (sig.equals(lastTheftSig)) {
            return;
        }
        lastTheftSig = sig;
        containerTheft.removeAllViews();

        if (theft.length() == 0) {
            containerTheft.addView(makeEmptyText("No intruder photos recorded."));
            return;
        }
        int limit = Math.min(theft.length(), 15);
        for (int i = 0; i < limit; i++) {
            JSONObject obj = theft.optJSONObject(i);
            if (obj == null) continue;
            final String filename = obj.optString("filename", "");

            LinearLayout card = makeCardLayout(true);
            card.setOrientation(LinearLayout.HORIZONTAL);
            card.setGravity(Gravity.CENTER_VERTICAL);

            ImageView thumb = new ImageView(this);
            int sizePx = dp(68);
            LinearLayout.LayoutParams imgLp = new LinearLayout.LayoutParams(sizePx, sizePx);
            imgLp.rightMargin = dp(12);
            thumb.setLayoutParams(imgLp);
            thumb.setScaleType(ImageView.ScaleType.CENTER_CROP);
            thumb.setBackgroundColor(Color.parseColor("#0F172A"));

            TextView meta = new TextView(this);
            meta.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
            meta.setText(filename);
            meta.setTextColor(Color.parseColor("#FCA5A5"));
            meta.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12);

            card.addView(thumb);
            card.addView(meta);
            containerTheft.addView(card);

            executor.execute(() -> {
                try {
                    Bitmap bmp = ApiClient.fetchTheftPhoto(this, token, filename);
                    if (bmp != null) {
                        runOnUiThread(() -> {
                            thumb.setImageBitmap(bmp);
                            card.setOnClickListener(v -> showFullPhotoDialog(filename, bmp));
                        });
                    }
                } catch (Exception ignored) {}
            });
        }
    }

    private void showFullPhotoDialog(String title, Bitmap bmp) {
        ImageView img = new ImageView(this);
        img.setImageBitmap(bmp);
        img.setAdjustViewBounds(true);
        img.setPadding(dp(8), dp(8), dp(8), dp(8));
        new AlertDialog.Builder(this)
            .setTitle(title)
            .setView(img)
            .setPositiveButton("Close", null)
            .show();
    }

    private void renderEvents(JSONArray events) {
        String sig = events.toString();
        if (sig.equals(lastEventsSig)) {
            return;
        }
        lastEventsSig = sig;
        containerEvents.removeAllViews();
        if (events.length() == 0) {
            containerEvents.addView(makeEmptyText("No recent activity."));
            return;
        }
        int limit = Math.min(events.length(), 25);
        for (int i = 0; i < limit; i++) {
            JSONObject ev = events.optJSONObject(i);
            if (ev == null) continue;
            LinearLayout card = makeCardLayout(false);
            card.setOrientation(LinearLayout.VERTICAL);

            TextView detail = new TextView(this);
            detail.setText(ev.optString("detail", ""));
            detail.setTextColor(Color.parseColor("#E2E8F0"));
            detail.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13);

            TextView ts = new TextView(this);
            ts.setText(ev.optString("timestamp", ""));
            ts.setTextColor(Color.parseColor("#94A3B8"));
            ts.setTextSize(TypedValue.COMPLEX_UNIT_SP, 11);

            card.addView(detail);
            card.addView(ts);
            containerEvents.addView(card);
        }
    }

    private LinearLayout makeCardLayout(boolean alertBorder) {
        LinearLayout box = new LinearLayout(this);
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(Color.parseColor("#111C33"));
        bg.setCornerRadius(dp(12));
        bg.setStroke(dp(1), Color.parseColor(alertBorder ? "#7F1D1D" : "#1E293B"));
        box.setBackground(bg);
        int pad = dp(12);
        box.setPadding(pad, pad, pad, pad);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        );
        lp.bottomMargin = dp(8);
        box.setLayoutParams(lp);
        return box;
    }

    private TextView makeEmptyText(String text) {
        TextView tv = new TextView(this);
        tv.setText(text);
        tv.setTextColor(Color.parseColor("#94A3B8"));
        tv.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13);
        tv.setPadding(0, dp(4), 0, dp(8));
        return tv;
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    @Override
    protected void onDestroy() {
        mainHandler.removeCallbacks(pollTask);
        executor.shutdownNow();
        super.onDestroy();
    }
}
