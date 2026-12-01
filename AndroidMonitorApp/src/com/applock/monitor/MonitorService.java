package com.applock.monitor;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Intent;
import android.os.IBinder;
import org.json.JSONArray;
import org.json.JSONObject;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;

public class MonitorService extends Service {
    private static final String CHANNEL_BG = "applock_bg_monitor";
    private static final String CHANNEL_ALERT = "applock_theft_alert";
    private static final int FG_ID = 1001;
    private static final int ALERT_ID = 2001;

    private ScheduledExecutorService scheduler;

    @Override
    public void onCreate() {
        super.onCreate();
        createNotificationChannels();
        Notification fg = new Notification.Builder(this, CHANNEL_BG)
            .setContentTitle("AppLock Monitor Active")
            .setContentText("Watching Mac for unauthorized unlock attempts")
            .setSmallIcon(android.R.drawable.ic_lock_idle_lock)
            .setOngoing(true)
            .build();
        startForeground(FG_ID, fg);

        scheduler = Executors.newSingleThreadScheduledExecutor();
        scheduler.scheduleAtFixedRate(this::pollMacServer, 2, 5, TimeUnit.SECONDS);
    }

    private void pollMacServer() {
        if (!MonitorPrefs.isPaired(this)) {
            return;
        }
        String token = MonitorPrefs.getToken(this);
        try {
            JSONArray theftList = ApiClient.fetchTheftList(this, token);
            if (theftList.length() == 0) {
                return;
            }
            JSONObject newest = theftList.getJSONObject(0);
            String filename = newest.optString("filename", "");
            if (filename.isEmpty()) {
                return;
            }
            String previous = MonitorPrefs.getLastTheftFilename(this);
            if (previous.isEmpty()) {
                MonitorPrefs.setLastTheftFilename(this, filename);
                return;
            }
            if (!previous.equals(filename)) {
                MonitorPrefs.setLastTheftFilename(this, filename);
                fireTheftAlertNotification(filename);
            }
        } catch (Exception ignored) {
            // Transient network error while polling
        }
    }

    private void fireTheftAlertNotification(String filename) {
        Intent intent = new Intent(this, MainActivity.class);
        intent.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP);
        PendingIntent pi = PendingIntent.getActivity(
            this,
            0,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE
        );

        Notification alert = new Notification.Builder(this, CHANNEL_ALERT)
            .setContentTitle("AppLock Intruder Alert!")
            .setContentText("New theft photo captured: " + filename)
            .setSmallIcon(android.R.drawable.ic_dialog_alert)
            .setContentIntent(pi)
            .setAutoCancel(true)
            .build();

        NotificationManager nm = getSystemService(NotificationManager.class);
        if (nm != null) {
            nm.notify(ALERT_ID, alert);
        }
    }

    private void createNotificationChannels() {
        NotificationManager nm = getSystemService(NotificationManager.class);
        if (nm == null) return;

        NotificationChannel bg = new NotificationChannel(
            CHANNEL_BG,
            "Mac Background Monitor",
            NotificationManager.IMPORTANCE_LOW
        );
        nm.createNotificationChannel(bg);

        NotificationChannel alert = new NotificationChannel(
            CHANNEL_ALERT,
            "Intruder & Theft Alerts",
            NotificationManager.IMPORTANCE_HIGH
        );
        nm.createNotificationChannel(alert);
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        if (scheduler != null) {
            scheduler.shutdownNow();
        }
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
