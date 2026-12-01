package com.applock.monitor;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.SurfaceTexture;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CaptureRequest;
import android.hardware.camera2.params.StreamConfigurationMap;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.util.Base64;
import android.util.Size;
import android.view.Gravity;
import android.view.Surface;
import android.view.TextureView;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.TextView;
import android.widget.Toast;
import org.json.JSONObject;
import java.io.ByteArrayOutputStream;
import java.util.Collections;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public class FaceUnlockActivity extends Activity {
    private static final int REQ_CAMERA_PERMISSION = 3101;

    public static final String EXTRA_MODE = "mode";
    public static final String EXTRA_ID = "id";
    public static final String EXTRA_BUNDLE_ID = "bundleId";
    public static final String EXTRA_PATH = "path";
    public static final String EXTRA_NAME = "name";

    private String mode;
    private String itemId;
    private String bundleId;
    private String path;
    private String displayName;

    private TextureView cameraPreview;
    private TextView faceStatusText;
    private TextView cameraHintOverlay;
    private Button btnVerifyFace;
    private Button btnCancelFaceUnlock;

    private CameraDevice cameraDevice;
    private CameraCaptureSession captureSession;
    private CaptureRequest.Builder previewBuilder;
    private Size previewSize;
    private int sensorOrientation = 270;

    private HandlerThread backgroundThread;
    private Handler backgroundHandler;
    private final ExecutorService networkExecutor = Executors.newSingleThreadExecutor();
    private volatile boolean isVerifying = false;

    private final TextureView.SurfaceTextureListener surfaceListener = new TextureView.SurfaceTextureListener() {
        @Override
        public void onSurfaceTextureAvailable(SurfaceTexture surface, int width, int height) {
            openCameraIfReady();
        }

        @Override
        public void onSurfaceTextureSizeChanged(SurfaceTexture surface, int width, int height) {
            updatePreviewAspectRatio();
        }

        @Override
        public boolean onSurfaceTextureDestroyed(SurfaceTexture surface) {
            return true;
        }

        @Override
        public void onSurfaceTextureUpdated(SurfaceTexture surface) {
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(R.layout.activity_face_unlock);
        UiResponsiveHelper.applyEdgeToEdgeInsets(findViewById(R.id.faceUnlockRoot));

        Intent intent = getIntent();
        mode = safeExtra(intent, EXTRA_MODE, "app");
        itemId = safeExtra(intent, EXTRA_ID, "");
        bundleId = safeExtra(intent, EXTRA_BUNDLE_ID, "");
        path = safeExtra(intent, EXTRA_PATH, "");
        displayName = safeExtra(intent, EXTRA_NAME, "Protected Item");

        TextView titleText = findViewById(R.id.faceTitleText);
        TextView subtitleText = findViewById(R.id.faceSubtitleText);
        cameraPreview = findViewById(R.id.cameraPreview);
        cameraHintOverlay = findViewById(R.id.cameraHintOverlay);
        faceStatusText = findViewById(R.id.faceStatusText);
        btnCancelFaceUnlock = findViewById(R.id.btnCancelFaceUnlock);
        btnVerifyFace = findViewById(R.id.btnVerifyFace);

        titleText.setText("AppLock Face Unlock: " + displayName);
        subtitleText.setText("Independent of phone lock. Verifies your AppLock registered face even if friends or family are in frame.");

        btnCancelFaceUnlock.setOnClickListener(v -> {
            setResult(RESULT_CANCELED);
            finish();
        });

        btnVerifyFace.setOnClickListener(v -> captureAndVerifyFace());

        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            faceStatusText.setText("Camera permission is required for face unlock.");
            requestPermissions(new String[]{Manifest.permission.CAMERA}, REQ_CAMERA_PERMISSION);
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        startBackgroundThread();
        if (cameraPreview.isAvailable()) {
            openCameraIfReady();
        } else {
            cameraPreview.setSurfaceTextureListener(surfaceListener);
        }
    }

    @Override
    protected void onPause() {
        closeCamera();
        stopBackgroundThread();
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        networkExecutor.shutdownNow();
        super.onDestroy();
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode == REQ_CAMERA_PERMISSION) {
            if (grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                if (cameraPreview.isAvailable()) {
                    openCameraIfReady();
                }
            } else {
                faceStatusText.setText("Camera permission denied. Cannot unlock without face verification.");
                btnVerifyFace.setEnabled(false);
            }
        }
    }

    private void startBackgroundThread() {
        if (backgroundThread == null) {
            backgroundThread = new HandlerThread("FaceCameraBg");
            backgroundThread.start();
            backgroundHandler = new Handler(backgroundThread.getLooper());
        }
    }

    private void stopBackgroundThread() {
        if (backgroundThread != null) {
            backgroundThread.quitSafely();
            try {
                backgroundThread.join();
            } catch (InterruptedException ignored) {
            }
            backgroundThread = null;
            backgroundHandler = null;
        }
    }

    private void openCameraIfReady() {
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            return;
        }
        if (cameraDevice != null || !cameraPreview.isAvailable()) {
            return;
        }

        CameraManager manager = (CameraManager) getSystemService(CAMERA_SERVICE);
        if (manager == null) {
            faceStatusText.setText("Camera service unavailable.");
            return;
        }

        try {
            String selectedId = selectFrontCamera(manager);
            if (selectedId == null) {
                faceStatusText.setText("No front camera found on this device.");
                return;
            }

            CameraCharacteristics chars = manager.getCameraCharacteristics(selectedId);
            Integer orient = chars.get(CameraCharacteristics.SENSOR_ORIENTATION);
            if (orient != null) {
                sensorOrientation = orient;
            }
            StreamConfigurationMap map = chars.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
            previewSize = chooseBestPreviewSize(map);

            runOnUiThread(this::updatePreviewAspectRatio);

            manager.openCamera(selectedId, new CameraDevice.StateCallback() {
                @Override
                public void onOpened(CameraDevice camera) {
                    cameraDevice = camera;
                    startCameraPreview();
                }

                @Override
                public void onDisconnected(CameraDevice camera) {
                    camera.close();
                    cameraDevice = null;
                }

                @Override
                public void onError(CameraDevice camera, int error) {
                    camera.close();
                    cameraDevice = null;
                    runOnUiThread(() -> faceStatusText.setText("Camera error (" + error + ")."));
                }
            }, backgroundHandler);
        } catch (SecurityException se) {
            faceStatusText.setText("Camera permission missing.");
        } catch (Exception e) {
            faceStatusText.setText("Camera setup failed: " + e.getMessage());
        }
    }

    private String selectFrontCamera(CameraManager manager) throws CameraAccessException {
        String fallback = null;
        for (String id : manager.getCameraIdList()) {
            if (fallback == null) {
                fallback = id;
            }
            CameraCharacteristics chars = manager.getCameraCharacteristics(id);
            Integer facing = chars.get(CameraCharacteristics.LENS_FACING);
            if (facing != null && facing == CameraCharacteristics.LENS_FACING_FRONT) {
                return id;
            }
        }
        return fallback;
    }

    private Size chooseBestPreviewSize(StreamConfigurationMap map) {
        if (map == null) {
            return new Size(640, 480);
        }
        Size[] sizes = map.getOutputSizes(SurfaceTexture.class);
        if (sizes == null || sizes.length == 0) {
            return new Size(640, 480);
        }
        Size best = sizes[0];
        int bestScore = Integer.MAX_VALUE;
        for (Size s : sizes) {
            int maxDim = Math.max(s.getWidth(), s.getHeight());
            int minDim = Math.min(s.getWidth(), s.getHeight());
            if (maxDim > 1280 || minDim < 320) continue;
            int score = Math.abs(maxDim - 720) + Math.abs(minDim - 480);
            if (score < bestScore) {
                bestScore = score;
                best = s;
            }
        }
        return best;
    }

    private void updatePreviewAspectRatio() {
        if (previewSize == null || cameraPreview == null) return;
        android.view.View parent = (android.view.View) cameraPreview.getParent();
        if (parent == null || parent.getWidth() == 0 || parent.getHeight() == 0) return;

        int parentW = parent.getWidth();
        int parentH = parent.getHeight();
        boolean swapped = (sensorOrientation == 90 || sensorOrientation == 270);
        double aspectW = swapped ? previewSize.getHeight() : previewSize.getWidth();
        double aspectH = swapped ? previewSize.getWidth() : previewSize.getHeight();

        int targetW = parentW;
        int targetH = (int) Math.round(parentW * (aspectH / aspectW));
        if (targetH > parentH) {
            targetH = parentH;
            targetW = (int) Math.round(parentH * (aspectW / aspectH));
        }

        FrameLayout.LayoutParams lp = new FrameLayout.LayoutParams(targetW, targetH, Gravity.CENTER);
        cameraPreview.setLayoutParams(lp);
    }

    private void startCameraPreview() {
        try {
            SurfaceTexture texture = cameraPreview.getSurfaceTexture();
            if (texture == null || cameraDevice == null) return;
            if (previewSize != null) {
                texture.setDefaultBufferSize(previewSize.getWidth(), previewSize.getHeight());
            }
            Surface surface = new Surface(texture);
            previewBuilder = cameraDevice.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW);
            previewBuilder.addTarget(surface);

            cameraDevice.createCaptureSession(Collections.singletonList(surface), new CameraCaptureSession.StateCallback() {
                @Override
                public void onConfigured(CameraCaptureSession session) {
                    if (cameraDevice == null) return;
                    captureSession = session;
                    try {
                        previewBuilder.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE);
                        captureSession.setRepeatingRequest(previewBuilder.build(), null, backgroundHandler);
                        runOnUiThread(() -> {
                            faceStatusText.setText("Camera ready. Tap Verify Face & Unlock.");
                            btnVerifyFace.setEnabled(true);
                        });
                    } catch (CameraAccessException e) {
                        runOnUiThread(() -> faceStatusText.setText("Preview error: " + e.getMessage()));
                    }
                }

                @Override
                public void onConfigureFailed(CameraCaptureSession session) {
                    runOnUiThread(() -> faceStatusText.setText("Failed to configure front camera."));
                }
            }, backgroundHandler);
        } catch (Exception e) {
            runOnUiThread(() -> faceStatusText.setText("Preview failed: " + e.getMessage()));
        }
    }

    private void closeCamera() {
        try {
            if (captureSession != null) {
                captureSession.close();
                captureSession = null;
            }
        } catch (Exception ignored) {
        }
        try {
            if (cameraDevice != null) {
                cameraDevice.close();
                cameraDevice = null;
            }
        } catch (Exception ignored) {
        }
    }

    private void captureAndVerifyFace() {
        if (isVerifying) return;
        Bitmap frame = cameraPreview.getBitmap();
        if (frame == null) {
            Toast.makeText(this, "Camera frame not ready yet", Toast.LENGTH_SHORT).show();
            return;
        }

        isVerifying = true;
        btnVerifyFace.setEnabled(false);
        faceStatusText.setText("Verifying your face against Mac owner profile...");
        cameraHintOverlay.setText("Verifying...");

        final Bitmap scaled = downscaleBitmap(frame, 960);
        if (scaled != frame) {
            frame.recycle();
        }

        ByteArrayOutputStream baos = new ByteArrayOutputStream();
        scaled.compress(Bitmap.CompressFormat.JPEG, 88, baos);
        scaled.recycle();
        final String base64Jpeg = Base64.encodeToString(baos.toByteArray(), Base64.NO_WRAP);

        final String token = MonitorPrefs.getToken(this);

        networkExecutor.execute(() -> {
            try {
                if ("file".equals(mode)) {
                    ApiClient.unlockFile(this, token, itemId, base64Jpeg);
                } else {
                    ApiClient.unlockApp(this, token, itemId, bundleId, path, base64Jpeg);
                }
                runOnUiThread(() -> {
                    Toast.makeText(this, displayName + " Unlocked via Face Recognition", Toast.LENGTH_SHORT).show();
                    setResult(RESULT_OK);
                    finish();
                });
            } catch (Exception e) {
                final String friendly = extractErrorMessage(e);
                runOnUiThread(() -> {
                    isVerifying = false;
                    btnVerifyFace.setEnabled(true);
                    cameraHintOverlay.setText("Try again in brighter light");
                    faceStatusText.setText("Denied: " + friendly);
                    Toast.makeText(this, friendly, Toast.LENGTH_LONG).show();
                });
            }
        });
    }

    private static Bitmap downscaleBitmap(Bitmap src, int maxDim) {
        int w = src.getWidth();
        int h = src.getHeight();
        if (w <= maxDim && h <= maxDim) return src;
        float ratio = Math.min((float) maxDim / w, (float) maxDim / h);
        int nw = Math.max(1, Math.round(w * ratio));
        int nh = Math.max(1, Math.round(h * ratio));
        return Bitmap.createScaledBitmap(src, nw, nh, true);
    }

    private static String extractErrorMessage(Exception e) {
        String raw = e.getMessage();
        if (raw == null || raw.isEmpty()) return "Face verification failed";
        int jsonStart = raw.indexOf('{');
        if (jsonStart >= 0) {
            try {
                JSONObject obj = new JSONObject(raw.substring(jsonStart));
                String err = obj.optString("error", "");
                if (!err.isEmpty()) return err;
            } catch (Exception ignored) {
            }
        }
        return raw;
    }

    private static String safeExtra(Intent intent, String key, String fallback) {
        String val = intent.getStringExtra(key);
        return val != null ? val : fallback;
    }
}
