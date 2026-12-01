package com.applock.monitor;

import android.app.Activity;
import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;
import android.view.View;
import android.widget.Button;
import android.widget.EditText;
import android.widget.TextView;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public class PairActivity extends Activity {
    private EditText inputServerUrl;
    private EditText inputToken;
    private TextView errorText;
    private Button btnConnect;
    private final ExecutorService executor = Executors.newSingleThreadExecutor();

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(R.layout.activity_pair);

        View pairRoot = findViewById(R.id.pairContentRoot);
        UiResponsiveHelper.applyEdgeToEdgeInsets(pairRoot);
        UiResponsiveHelper.capContentWidth(this, pairRoot, 560);

        inputServerUrl = findViewById(R.id.inputServerUrl);
        inputToken = findViewById(R.id.inputToken);
        errorText = findViewById(R.id.pairErrorText);
        btnConnect = findViewById(R.id.btnConnect);

        String existingUrl = MonitorPrefs.getServerUrl(this);
        String existingToken = MonitorPrefs.getToken(this);
        if (!existingUrl.isEmpty()) inputServerUrl.setText(existingUrl);
        if (!existingToken.isEmpty()) inputToken.setText(existingToken);

        handleIncomingIntent(getIntent());

        btnConnect.setOnClickListener(v -> attemptConnect());
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        handleIncomingIntent(intent);
    }

    private String extraRemoteUrl = "";
    private String extraLocalUrl = "";

    private void handleIncomingIntent(Intent intent) {
        if (intent == null) return;
        Uri data = intent.getData();
        if (data == null) return;
        if ("applockmonitor".equals(data.getScheme()) && "pair".equals(data.getHost())) {
            String url = data.getQueryParameter("url");
            String token = data.getQueryParameter("token");
            String remote = data.getQueryParameter("remote");
            String local = data.getQueryParameter("local");
            if (remote != null) extraRemoteUrl = remote;
            if (local != null) extraLocalUrl = local;
            if (url != null) inputServerUrl.setText(url);
            if (token != null) inputToken.setText(token);
            if (url != null && token != null && !url.isEmpty() && !token.isEmpty()) {
                attemptConnect();
            }
        }
    }

    private void attemptConnect() {
        String rawUrl = inputServerUrl.getText().toString().trim();
        String rawToken = inputToken.getText().toString().trim();

        // Allow pasting full web URL containing ?token=...
        if (rawUrl.contains("token=") && rawToken.isEmpty()) {
            try {
                Uri parsed = Uri.parse(rawUrl);
                String extractedToken = parsed.getQueryParameter("token");
                if (extractedToken != null && !extractedToken.isEmpty()) {
                    rawToken = extractedToken;
                    rawUrl = parsed.getScheme() + "://" + parsed.getAuthority();
                    inputServerUrl.setText(rawUrl);
                    inputToken.setText(rawToken);
                }
            } catch (Exception ignored) {}
        }

        final String enteredUrl = MonitorPrefs.normalizeBaseUrl(rawUrl);
        final String token = rawToken;
        if (token.isEmpty()) {
            showError("Enter the Pairing Token from Mac AppLock.");
            return;
        }

        errorText.setVisibility(View.GONE);
        btnConnect.setEnabled(false);
        btnConnect.setText("Connecting...");

        executor.execute(() -> {
            try {
                String targetUrl = enteredUrl;
                if (targetUrl.isEmpty()) {
                    targetUrl = ApiClient.discoverRemoteUrlFromEncryptedBeacon(token);
                    if (targetUrl == null || targetUrl.isEmpty()) {
                        throw new IllegalStateException("Enter Server URL or ensure Mac AppLock Anywhere Tunnel is active.");
                    }
                }
                final String finalUrl = targetUrl;
                org.json.JSONObject status = ApiClient.fetchStatus(finalUrl, token);
                String discoveredRemote = status.optString("remoteTunnelUrl", extraRemoteUrl);
                String discoveredLocal = status.optString("localServerUrl", extraLocalUrl);
                MonitorPrefs.savePairing(PairActivity.this, finalUrl, token, discoveredRemote, discoveredLocal);
                runOnUiThread(() -> {
                    Intent main = new Intent(PairActivity.this, MainActivity.class);
                    main.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TASK);
                    startActivity(main);
                    finish();
                });
            } catch (Exception e) {
                runOnUiThread(() -> {
                    btnConnect.setEnabled(true);
                    btnConnect.setText("Connect & Start Monitoring");
                    showError("Failed to connect: " + e.getMessage());
                });
            }
        });
    }

    private void showError(String msg) {
        errorText.setText(msg);
        errorText.setVisibility(View.VISIBLE);
    }

    @Override
    protected void onDestroy() {
        executor.shutdownNow();
        super.onDestroy();
    }
}
