package com.example.rf_sentry;

import android.Manifest;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.ImageFormat;
import android.graphics.Matrix;
import android.graphics.Rect;
import android.graphics.YuvImage;
import android.hardware.camera2.CameraCharacteristics;
import android.location.Location;
import android.location.LocationManager;
import android.media.Image;
import android.os.BatteryManager;
import android.os.Build;
import android.os.IBinder;
import android.os.PowerManager;
import android.util.Size;

import androidx.annotation.NonNull;
import androidx.camera.camera2.interop.Camera2CameraInfo;
import androidx.camera.core.Camera;
import androidx.camera.core.CameraSelector;
import androidx.camera.core.ImageAnalysis;
import androidx.camera.core.CameraControl;
import androidx.camera.core.ImageProxy;
import androidx.camera.core.ZoomState;
import androidx.camera.core.resolutionselector.ResolutionSelector;
import androidx.camera.core.resolutionselector.ResolutionStrategy;
import androidx.camera.lifecycle.ProcessCameraProvider;
import androidx.core.content.ContextCompat;
import androidx.lifecycle.Lifecycle;
import androidx.lifecycle.LifecycleOwner;
import androidx.lifecycle.LifecycleRegistry;

import com.google.common.util.concurrent.ListenableFuture;
import com.google.mlkit.vision.common.InputImage;
import com.google.mlkit.vision.objects.DetectedObject;
import com.google.mlkit.vision.objects.ObjectDetection;
import com.google.mlkit.vision.objects.ObjectDetector;
import com.google.mlkit.vision.objects.defaults.ObjectDetectorOptions;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.Enumeration;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * EUD camera sensor service (Dec 15 2026, EXPERIMENTAL,
 * UNVERIFIED on a real EUD — compile-checked in the sandbox
 * against android.jar + CameraX/ML Kit AARs, never run on a
 * device). See docs/eud-camera.md and
 * lib/services/eud_camera_protocol.dart (canonical wire spec;
 * the JSON built here mirrors it because this service must
 * keep emitting screen-off, when the Dart isolate may pause).
 *
 * Started ONLY by explicit operator enable from the foreground
 * app (Dart: EudCameraController). Camera foreground service
 * with a persistent notification (Stop action) — Android also
 * shows its camera privacy indicator the whole time. There is
 * no hidden mode and no auto-start (no boot receiver, no
 * START_STICKY resurrection: if Android kills it, it stays
 * dead until the operator enables it again).
 *
 * Honest limits: Android 14+ only lets a camera FGS start from
 * the foreground with while-in-use CAMERA permission granted.
 * Screen-off/folded continuation is best-effort — OEM battery
 * policy can stop it, a folded phone may cover/switch the
 * camera. The hub reads gone-quiet from announce staleness.
 *
 * Detection: ML Kit bundled object detection, coarse classes
 * only (fashion/home goods, food, place, plant) + frame-diff
 * motion. No person class exists in that model, no facial ID,
 * no range. Sightings go out as VISION + DETECT on UDP 49160:
 * corroboration only, never tripwire.
 */
public class EudCameraService extends Service implements LifecycleOwner {
    static final String ACTION_START = "com.example.rf_sentry.EUD_START";
    static final String ACTION_STOP = "com.example.rf_sentry.EUD_STOP";
    static final String EXTRA_HEADING = "headingDeg";
    static final String EXTRA_HUB_IP = "hubIp";
    static final String ACTION_ZOOM = "com.example.rf_sentry.EUD_ZOOM";
    static final String EXTRA_ZOOM_RATIO = "zoomRatio";
    static final String EXTRA_AUTO_ZOOM = "autoZoom";

    private static final String CHANNEL_ID = "outride_eud_camera";
    private static final int NOTIF_ID = 6971;
    private static final int MJPEG_PORT = 49163;
    private static final int UDP_PORT = 49160;
    private static final long ANNOUNCE_MS = 15_000;
    private static final long SIGHTING_THROTTLE_MS = 2_000;
    private static final long MOTION_THROTTLE_MS = 5_000;

    // Status read by MainActivity's method channel. The service
    // is the truth; Dart never claims running on its own.
    static volatile boolean running = false;
    static volatile String streamUrl = null;
    static volatile int batteryPct = -1;
    static volatile String thermal = "none";
    static volatile long lastFrameAtMs = 0;
    static volatile int detectorErrors = 0;
    // Zoom/lens truth as reported by THIS phone (Galaxy S26
    // variant verified on device tomorrow — never assume 100x;
    // maxZoomRatio is whatever CameraX reports).
    static volatile double zoomRatio = 1.0;
    static volatile double minZoomRatio = 1.0;
    static volatile double maxZoomRatio = 1.0;
    static volatile boolean autoZoom = true;
    static volatile String lensInfo = "unknown";

    private final LifecycleRegistry lifecycle = new LifecycleRegistry(this);
    private final ExecutorService analysisExec =
            Executors.newSingleThreadExecutor();
    private final ExecutorService netExec =
            Executors.newCachedThreadPool();
    private final AtomicBoolean stopped = new AtomicBoolean(false);

    private ProcessCameraProvider cameraProvider;
    private ObjectDetector detector;
    private MjpegServer mjpeg;
    private DatagramSocket udp;
    private PowerManager.WakeLock wakeLock;
    private PowerManager.OnThermalStatusChangedListener thermalListener;

    private String sensorId;
    private String deviceName;
    private Double headingDeg;
    private String hubIp;
    private volatile Double hfovDeg;
    private volatile int thermalStatus = 0; // THERMAL_STATUS_NONE
    private volatile boolean mlBusy = false;
    private long lastJpegAtMs = 0;
    private long lastMlAtMs = 0;
    private long lastMotionAtMs = 0;
    private long lastObjectAtMs = 0;
    private byte[] prevLumaGrid;
    private final Map<String, Long> lastSightingAt = new HashMap<>();
    private boolean stallRebindTried = false;
    private volatile CameraControl cameraControl;
    private volatile boolean operatorZoomOverride = false;
    private volatile long autoZoomUntilMs = 0;
    private volatile long autoZoomStartedMs = 0;

    @NonNull
    @Override
    public Lifecycle getLifecycle() {
        return lifecycle;
    }

    static Intent startIntent(Context ctx, Double heading, String hubIp) {
        Intent i = new Intent(ctx, EudCameraService.class);
        i.setAction(ACTION_START);
        if (heading != null) i.putExtra(EXTRA_HEADING, heading.doubleValue());
        if (hubIp != null) i.putExtra(EXTRA_HUB_IP, hubIp);
        return i;
    }

    static Intent zoomIntent(Context ctx, Double ratio, Boolean auto) {
        Intent i = new Intent(ctx, EudCameraService.class);
        i.setAction(ACTION_ZOOM);
        if (ratio != null) i.putExtra(EXTRA_ZOOM_RATIO, ratio.doubleValue());
        if (auto != null) i.putExtra(EXTRA_AUTO_ZOOM, auto.booleanValue());
        return i;
    }

    static Intent stopIntent(Context ctx) {
        Intent i = new Intent(ctx, EudCameraService.class);
        i.setAction(ACTION_STOP);
        return i;
    }

    @Override
    public void onCreate() {
        super.onCreate();
        lifecycle.setCurrentState(Lifecycle.State.CREATED);
        SharedPreferences prefs =
                getSharedPreferences("eud_camera", MODE_PRIVATE);
        String id = prefs.getString("device_id", null);
        if (id == null) {
            id = UUID.randomUUID().toString().substring(0, 8);
            prefs.edit().putString("device_id", id).apply();
        }
        sensorId = "eud:" + id;
        deviceName = Build.MODEL + " (EUD)";
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && ACTION_ZOOM.equals(intent.getAction())) {
            if (!running) { stopSelf(); return START_NOT_STICKY; }
            if (intent.hasExtra(EXTRA_AUTO_ZOOM)) {
                autoZoom = intent.getBooleanExtra(EXTRA_AUTO_ZOOM, true);
                if (autoZoom) operatorZoomOverride = false;
                // Toggling auto either way returns to wide
                // detection; never strand the lens zoomed.
                autoZoomUntilMs = 0;
                if (running) applyZoom(minZoomRatio);
            }
            if (intent.hasExtra(EXTRA_ZOOM_RATIO)) {
                // Operator zoom wins: auto-zoom stands down
                // until re-enabled.
                operatorZoomOverride = true;
                applyZoom(intent.getDoubleExtra(EXTRA_ZOOM_RATIO, 1.0));
            }
            return START_NOT_STICKY;
        }
        if (intent != null && ACTION_STOP.equals(intent.getAction())) {
            shutdown();
            return START_NOT_STICKY;
        }
        if (running) return START_NOT_STICKY;
        if (intent != null && intent.hasExtra(EXTRA_HEADING)) {
            headingDeg = intent.getDoubleExtra(EXTRA_HEADING, 0);
        }
        hubIp = intent != null ? intent.getStringExtra(EXTRA_HUB_IP) : null;

        // Foreground first, inside Android's start window. If
        // this throws (permission/type rules), fail visibly:
        // running stays false and Dart reports not-started.
        try {
            Notification n = buildNotification();
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIF_ID, n,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA);
            } else {
                startForeground(NOTIF_ID, n);
            }
        } catch (Exception e) {
            stopSelf();
            return START_NOT_STICKY;
        }
        running = true;
        stopped.set(false);
        lifecycle.setCurrentState(Lifecycle.State.STARTED);
        acquireWakeLock();
        watchThermal();
        netExec.execute(this::runMjpegServer);
        netExec.execute(this::announceLoop);
        bindCamera();
        return START_NOT_STICKY;
    }

    private void shutdown() {
        if (!stopped.compareAndSet(false, true)) {
            // Already shutting down; still make sure we die.
            stopForeground(STOP_FOREGROUND_REMOVE);
            stopSelf();
            return;
        }
        running = false;
        streamUrl = null;
        zoomRatio = 1.0; minZoomRatio = 1.0; maxZoomRatio = 1.0;
        operatorZoomOverride = false; autoZoomUntilMs = 0;
        cameraControl = null;
        try {
            if (cameraProvider != null) cameraProvider.unbindAll();
        } catch (Exception ignored) {
        }
        lifecycle.setCurrentState(Lifecycle.State.DESTROYED);
        if (detector != null) {
            try { detector.close(); } catch (Exception ignored) {
            }
            detector = null;
        }
        if (mjpeg != null) mjpeg.close();
        if (udp != null) udp.close();
        if (thermalListener != null
                && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            PowerManager pm = getSystemService(PowerManager.class);
            if (pm != null) pm.removeThermalStatusListener(thermalListener);
            thermalListener = null;
        }
        if (wakeLock != null && wakeLock.isHeld()) wakeLock.release();
        wakeLock = null;
        stopForeground(STOP_FOREGROUND_REMOVE);
        stopSelf();
    }

    @Override
    public void onDestroy() {
        if (running) shutdown();
        analysisExec.shutdownNow();
        netExec.shutdownNow();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    // --- notification -------------------------------------------------

    private void createChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return;
        NotificationManager nm = getSystemService(NotificationManager.class);
        if (nm == null || nm.getNotificationChannel(CHANNEL_ID) != null) return;
        NotificationChannel ch = new NotificationChannel(
                CHANNEL_ID, "Outride EUD Camera",
                NotificationManager.IMPORTANCE_LOW);
        ch.setDescription("EUD camera sensor is running");
        nm.createNotificationChannel(ch);
    }

    private Notification buildNotification() {
        createChannel();
        PendingIntent stop = PendingIntent.getService(
                this, 1, stopIntent(this),
                PendingIntent.FLAG_UPDATE_CURRENT
                        | PendingIntent.FLAG_IMMUTABLE);
        Intent open = new Intent(this, MainActivity.class);
        PendingIntent openPi = PendingIntent.getActivity(
                this, 2, open,
                PendingIntent.FLAG_UPDATE_CURRENT
                        | PendingIntent.FLAG_IMMUTABLE);
        Notification.Builder b = Build.VERSION.SDK_INT
                >= Build.VERSION_CODES.O
                ? new Notification.Builder(this, CHANNEL_ID)
                : new Notification.Builder(this);
        return b.setSmallIcon(android.R.drawable.ic_menu_camera)
                .setContentTitle("Outride EUD camera running")
                .setContentText("Streaming + coarse-class sightings "
                        + "to the hub. Tap Stop to end.")
                .setOngoing(true)
                .setContentIntent(openPi)
                .addAction(android.R.drawable.ic_menu_close_clear_cancel,
                        "Stop", stop)
                .build();
    }

    // --- power / thermal ----------------------------------------------

    private void acquireWakeLock() {
        try {
            PowerManager pm = getSystemService(PowerManager.class);
            if (pm == null) return;
            wakeLock = pm.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK, "outride:eud-camera");
            wakeLock.setReferenceCounted(false);
            // Renewed on each announce tick; a leaked lock can
            // never outlive the service by more than this.
            wakeLock.acquire(30 * 60 * 1000L);
        } catch (Exception ignored) {
        }
    }

    private void watchThermal() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return;
        PowerManager pm = getSystemService(PowerManager.class);
        if (pm == null) return;
        thermalStatus = pm.getCurrentThermalStatus();
        thermal = thermalName(thermalStatus);
        thermalListener = status -> {
            thermalStatus = status;
            thermal = thermalName(status);
            if (status >= 2 && zoomRatio > 5.0) applyZoom(5.0);
        };
        pm.addThermalStatusListener(
                ContextCompat.getMainExecutor(this), thermalListener);
    }

    private static String thermalName(int s) {
        switch (s) {
            case 1: return "light";
            case 2: return "moderate";
            case 3: return "severe";
            case 4: return "critical";
            case 5: return "emergency";
            case 6: return "shutdown";
            default: return "none";
        }
    }

    private void refreshBattery() {
        try {
            BatteryManager bm = getSystemService(BatteryManager.class);
            if (bm != null) {
                batteryPct = bm.getIntProperty(
                        BatteryManager.BATTERY_PROPERTY_CAPACITY);
            }
        } catch (Exception ignored) {
        }
    }

    // --- camera + detection -------------------------------------------

    private void bindCamera() {
        ListenableFuture<ProcessCameraProvider> future =
                ProcessCameraProvider.getInstance(this);
        future.addListener(() -> {
            if (stopped.get()) return;
            try {
                cameraProvider = future.get();
                ImageAnalysis analysis = new ImageAnalysis.Builder()
                        .setResolutionSelector(
                                new ResolutionSelector.Builder()
                                        .setResolutionStrategy(
                                                new ResolutionStrategy(
                                                        new Size(640, 480),
                                                        ResolutionStrategy
                                                                .FALLBACK_RULE_CLOSEST_LOWER_THEN_HIGHER))
                                        .build())
                        .setBackpressureStrategy(
                                ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                        .setOutputImageFormat(
                                ImageAnalysis.OUTPUT_IMAGE_FORMAT_YUV_420_888)
                        .build();
                analysis.setAnalyzer(analysisExec, this::analyze);
                Camera camera = cameraProvider.bindToLifecycle(
                        this, CameraSelector.DEFAULT_BACK_CAMERA, analysis);
                cameraControl = camera.getCameraControl();
                // Logical multi-camera (Galaxy wide/ultrawide/
                // tele): CameraX zoom ratio drives lens
                // switching internally — optical steps first,
                // digital beyond the telephoto. Observe the
                // phone's own reported range; never assume it.
                camera.getCameraInfo().getZoomState().observe(this, zs -> {
                    if (zs == null) return;
                    minZoomRatio = zs.getMinZoomRatio();
                    maxZoomRatio = zs.getMaxZoomRatio();
                    boolean firstRange = maxZoomRatio <= 1.0
                            && zs.getMaxZoomRatio() > 1.0;
                    zoomRatio = zs.getZoomRatio();
                    if (firstRange && !operatorZoomOverride) {
                        applyZoom(minZoomRatio);
                    }
                });
                lensInfo = readLensInfo(camera);
                hfovDeg = readHfovDeg(camera);
                // Start wide for detection (ultrawide if the
                // phone offers <1x).
                applyZoom(minZoomRatio);
                detector = ObjectDetection.getClient(
                        new ObjectDetectorOptions.Builder()
                                .setDetectorMode(
                                        ObjectDetectorOptions.STREAM_MODE)
                                .enableMultipleObjects()
                                .enableClassification()
                                .build());
            } catch (Exception e) {
                detectorErrors++;
                // Camera unavailable (covered/folded/permission
                // revoked): stay foreground with honest status;
                // announce reports detector failing.
            }
        }, ContextCompat.getMainExecutor(this));
    }

    private Double readHfovDeg(Camera camera) {
        try {
            CameraCharacteristics cc = Camera2CameraInfo
                    .extractCameraCharacteristics(camera.getCameraInfo());
            float[] focal = cc.get(
                    CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS);
            android.util.SizeF sensor = cc.get(
                    CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE);
            if (focal == null || focal.length == 0 || sensor == null
                    || focal[0] <= 0) return null;
            double hfov = 2 * Math.toDegrees(
                    Math.atan(sensor.getWidth() / (2.0 * focal[0])));
            return hfov > 10 && hfov < 170 ? hfov : null;
        } catch (Exception e) {
            return null; // unknown lens: bearings stay unclaimed
        }
    }

    private String readLensInfo(Camera camera) {
        try {
            CameraCharacteristics cc = Camera2CameraInfo
                    .extractCameraCharacteristics(camera.getCameraInfo());
            float[] focal = cc.get(
                    CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS);
            if (focal == null || focal.length == 0) return "unknown";
            StringBuilder b = new StringBuilder();
            for (float f : focal) {
                if (b.length() > 0) b.append('/');
                b.append(String.format(Locale.US, "%.1fmm", f));
            }
            return b.toString();
        } catch (Exception e) {
            return "unknown";
        }
    }

    /** Clamp to the phone-reported range + thermal/battery
     *  guard, then apply. Smoothness is CameraX's ramp. */
    private void applyZoom(double ratio) {
        double cap = maxZoomRatio;
        if (thermalStatus >= 2) cap = Math.min(cap, 5.0);
        if (batteryPct >= 0 && batteryPct < 15) {
            cap = Math.min(cap, 3.0);
        }
        double target = Math.max(minZoomRatio, Math.min(cap, ratio));
        // zoomRatio statics update from ZoomState observer —
        // status never claims a zoom the lens didn't reach.
        if (cameraControl != null) {
            try {
                cameraControl.setZoomRatio((float) target);
            } catch (Exception ignored) {
            }
        }
    }

    private void analyze(ImageProxy proxy) {
        long now = System.currentTimeMillis();
        lastFrameAtMs = now;
        stallRebindTried = false;
        try {
            // Thermal severe+: MJPEG at 2 fps, detection off.
            // Critical+: no frames processed at all.
            if (thermalStatus >= 4) {
                proxy.close();
                return;
            }
            boolean hot = thermalStatus >= 3;
            long jpegEvery = hot ? 500 : 125; // 8 fps / 2 fps
            if (now - lastJpegAtMs >= jpegEvery && mjpeg != null
                    && mjpeg.hasClients()) {
                lastJpegAtMs = now;
                byte[] jpeg = toJpeg(proxy);
                if (jpeg != null) mjpeg.publish(jpeg);
            }
            // Auto-zoom hold expired -> back to wide detection.
            if (autoZoom && !operatorZoomOverride
                    && autoZoomUntilMs > 0 && now > autoZoomUntilMs
                    && zoomRatio > minZoomRatio + 0.01) {
                autoZoomUntilMs = 0;
                applyZoom(minZoomRatio);
            }
            motionCheck(proxy, now);
            if (!hot && detector != null && !mlBusy
                    && now - lastMlAtMs >= 500) {
                lastMlAtMs = now;
                Image media = proxy.getImage();
                if (media != null) {
                    mlBusy = true;
                    int rotation = proxy.getImageInfo().getRotationDegrees();
                    int w = rotation % 180 == 0
                            ? proxy.getWidth() : proxy.getHeight();
                    int h = rotation % 180 == 0
                            ? proxy.getHeight() : proxy.getWidth();
                    InputImage input =
                            InputImage.fromMediaImage(media, rotation);
                    detector.process(input)
                            .addOnSuccessListener(objects ->
                                    onObjects(objects, w, h))
                            .addOnFailureListener(e -> detectorErrors++)
                            .addOnCompleteListener(task -> {
                                mlBusy = false;
                                proxy.close();
                            });
                    return; // proxy closed by the ML callback
                }
            }
        } catch (Exception e) {
            detectorErrors++;
            mlBusy = false; // a sync ML failure must not latch it
        }
        proxy.close();
    }

    private void onObjects(List<DetectedObject> objects, int w, int h) {
        long now = System.currentTimeMillis();
        for (DetectedObject obj : objects) {
            if (obj.getLabels().isEmpty()) continue;
            DetectedObject.Label label = obj.getLabels().get(0);
            String wire = wireLabel(label.getText());
            if (wire == null) continue; // person/unknown never leaves
            float conf = label.getConfidence();
            if (conf < 0.5f) continue;
            lastObjectAtMs = now;
            // Wide detection -> zoom in for classification
            // (object class only), hold, then return wide.
            // Operator override / thermal / low battery stand
            // it down; cap keeps it in/near optical telephoto.
            if (autoZoom && !operatorZoomOverride
                    && thermalStatus < 2
                    && batteryPct >= 15) {
                if (autoZoomUntilMs == 0) autoZoomStartedMs = now;
                applyZoom(Math.min(5.0, maxZoomRatio));
                // Hold 4s, hard cap 8s even if object persists.
                autoZoomUntilMs = Math.min(now + 4_000,
                        autoZoomStartedMs + 8_000);
            }
            Long last = lastSightingAt.get(wire);
            if (last != null && now - last < SIGHTING_THROTTLE_MS) continue;
            lastSightingAt.put(wire, now);
            Rect box = obj.getBoundingBox();
            double xmin = clamp01((double) box.left / w);
            double ymin = clamp01((double) box.top / h);
            double xmax = clamp01((double) box.right / w);
            double ymax = clamp01((double) box.bottom / h);
            Integer track = obj.getTrackingId();
            sendSighting(wire, conf, xmin, ymin, xmax, ymax,
                    track != null ? track : -1, false);
        }
    }

    /** ML Kit coarse category -> wire label; null = never send. */
    static String wireLabel(String raw) {
        if (raw == null) return null;
        switch (raw.trim().toLowerCase(Locale.US)) {
            case "fashion good": return "fashion_good";
            case "home good": return "home_good";
            case "food": return "food";
            case "place": return "place";
            case "plant": return "plant";
            default: return null; // incl. any future person class
        }
    }

    private void motionCheck(ImageProxy proxy, long now) {
        try {
            ImageProxy.PlaneProxy y = proxy.getPlanes()[0];
            ByteBuffer buf = y.getBuffer();
            int w = proxy.getWidth(), h = proxy.getHeight();
            int rowStride = y.getRowStride();
            int gw = 32, gh = 24;
            byte[] grid = new byte[gw * gh];
            for (int gy = 0; gy < gh; gy++) {
                int row = (gy * h / gh) * rowStride;
                for (int gx = 0; gx < gw; gx++) {
                    int idx = row + gx * w / gw;
                    grid[gy * gw + gx] =
                            idx < buf.capacity() ? buf.get(idx) : 0;
                }
            }
            if (prevLumaGrid != null
                    && now - lastMotionAtMs >= MOTION_THROTTLE_MS
                    && now - lastObjectAtMs >= 2_000) {
                long diff = 0;
                for (int i = 0; i < grid.length; i++) {
                    diff += Math.abs((grid[i] & 0xFF)
                            - (prevLumaGrid[i] & 0xFF));
                }
                double mean = (double) diff / grid.length;
                if (mean > 12.0) {
                    lastMotionAtMs = now;
                    double conf = Math.min(0.9, 0.5 + mean / 100.0);
                    sendSighting("motion", conf, -1, -1, -1, -1, -1, true);
                }
            }
            prevLumaGrid = grid;
        } catch (Exception ignored) {
        }
    }

    private byte[] toJpeg(ImageProxy proxy) {
        try {
            int w = proxy.getWidth(), h = proxy.getHeight();
            byte[] nv21 = yuv420ToNv21(proxy, w, h);
            YuvImage yuv = new YuvImage(nv21, ImageFormat.NV21, w, h, null);
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            yuv.compressToJpeg(new Rect(0, 0, w, h), 70, out);
            byte[] jpeg = out.toByteArray();
            int rotation = proxy.getImageInfo().getRotationDegrees();
            if (rotation == 0) return jpeg;
            Bitmap bmp = BitmapFactory.decodeByteArray(jpeg, 0, jpeg.length);
            if (bmp == null) return jpeg;
            Matrix m = new Matrix();
            m.postRotate(rotation);
            Bitmap rotated = Bitmap.createBitmap(
                    bmp, 0, 0, bmp.getWidth(), bmp.getHeight(), m, true);
            ByteArrayOutputStream out2 = new ByteArrayOutputStream();
            rotated.compress(Bitmap.CompressFormat.JPEG, 70, out2);
            if (rotated != bmp) rotated.recycle();
            bmp.recycle();
            return out2.toByteArray();
        } catch (Exception e) {
            return null;
        }
    }

    private static byte[] yuv420ToNv21(ImageProxy proxy, int w, int h) {
        ImageProxy.PlaneProxy[] planes = proxy.getPlanes();
        byte[] nv21 = new byte[w * h * 3 / 2];
        // Y plane, row by row (stride-aware).
        ByteBuffer yBuf = planes[0].getBuffer();
        int yRow = planes[0].getRowStride();
        for (int row = 0; row < h; row++) {
            yBuf.position(row * yRow);
            yBuf.get(nv21, row * w, w);
        }
        // VU interleaved from U/V planes (pixel-stride aware).
        ByteBuffer uBuf = planes[1].getBuffer();
        ByteBuffer vBuf = planes[2].getBuffer();
        int uRow = planes[1].getRowStride();
        int uPix = planes[1].getPixelStride();
        int vRow = planes[2].getRowStride();
        int vPix = planes[2].getPixelStride();
        int pos = w * h;
        for (int row = 0; row < h / 2; row++) {
            for (int col = 0; col < w / 2; col++) {
                nv21[pos++] = vBuf.get(row * vRow + col * vPix);
                nv21[pos++] = uBuf.get(row * uRow + col * uPix);
            }
        }
        return nv21;
    }

    // --- UDP announce + sightings --------------------------------------

    private void announceLoop() {
        while (!stopped.get()) {
            refreshBattery();
            if (wakeLock != null && !wakeLock.isHeld()) acquireWakeLock();
            String ip = lanIp();
            streamUrl = ip == null
                    ? null : "http://" + ip + ":" + MJPEG_PORT + "/stream";
            boolean stalled = lastFrameAtMs > 0
                    && System.currentTimeMillis() - lastFrameAtMs > 10_000;
            if (stalled && !stallRebindTried) {
                stallRebindTried = true;
                // Folded/covered camera can stall analysis; one
                // rebind attempt, then honest failing status.
                try {
                    if (cameraProvider != null) cameraProvider.unbindAll();
                } catch (Exception ignored) {
                }
                bindCamera();
            }
            sendUdp(announceJson(stalled));
            try {
                Thread.sleep(ANNOUNCE_MS);
            } catch (InterruptedException e) {
                return;
            }
        }
    }

    private String announceJson(boolean stalled) {
        StringBuilder s = new StringBuilder(384);
        s.append("{\"type\":\"sensor_announce\",\"kind\":\"camera\"");
        s.append(",\"sensor\":\"").append(sensorId).append('"');
        s.append(",\"camera\":{\"kind\":\"eud\",\"name\":\"")
                .append(esc(deviceName)).append('"');
        s.append(",\"has_depth\":false,\"has_onboard_ai\":true");
        if (hfovDeg != null) {
            s.append(",\"hfov_deg\":").append(fmt(hfovDeg));
        }
        if (streamUrl != null) {
            s.append(",\"stream_url\":\"").append(streamUrl).append('"');
        }
        s.append(",\"notes\":\"Android EUD camera (ML Kit coarse "
                + "classes, corroboration only)\"}");
        if (headingDeg != null) {
            s.append(",\"heading_deg\":").append(fmt(headingDeg % 360));
        }
        s.append(",\"detector\":{\"status\":\"")
                .append(stalled || detector == null ? "failing" : "ok")
                .append("\",\"tick_errors\":").append(detectorErrors)
                .append('}');
        if (batteryPct >= 0) {
            s.append(",\"battery_pct\":").append(batteryPct);
        }
        s.append(",\"thermal\":\"").append(thermal).append('"');
        s.append(",\"zoom_ratio\":").append(fmt(zoomRatio));
        s.append(",\"min_zoom_ratio\":").append(fmt(minZoomRatio));
        s.append(",\"max_zoom_ratio\":").append(fmt(maxZoomRatio));
        s.append(",\"auto_zoom\":").append(autoZoom);
        s.append(",\"lens\":\"").append(esc(lensInfo)).append('"');
        double[] ll = lastKnownLatLon();
        if (ll != null) {
            s.append(",\"lat\":").append(fmt(ll[0]));
            s.append(",\"lon\":").append(fmt(ll[1]));
        }
        s.append(",\"t\":").append(fmt(System.currentTimeMillis() / 1000.0));
        s.append('}');
        return s.toString();
    }

    private void sendSighting(String label, double conf,
                              double xmin, double ymin,
                              double xmax, double ymax,
                              int trackId, boolean motionOnly) {
        double t = System.currentTimeMillis() / 1000.0;
        boolean hasBox = xmin >= 0;
        Double rel = null;
        if (hasBox && hfovDeg != null) {
            // Effective HFOV shrinks with zoom vs wide base.
            double z = minZoomRatio > 0
                    ? zoomRatio / minZoomRatio : 1.0;
            double effHfov = 2 * Math.toDegrees(Math.atan(
                    Math.tan(Math.toRadians(hfovDeg / 2)) / z));
            rel = ((xmin + xmax) / 2.0 - 0.5) * effHfov;
        }
        // VISION -> vision layer.
        StringBuilder v = new StringBuilder(256);
        v.append("{\"type\":\"sensor_obs\",\"obs\":\"VISION\"");
        v.append(",\"sensor\":\"").append(sensorId).append('"');
        v.append(",\"label\":\"").append(label).append('"');
        v.append(",\"confidence\":").append(fmt(conf));
        if (hasBox) {
            v.append(",\"bbox\":[").append(fmt(xmin)).append(',')
                    .append(fmt(ymin)).append(',').append(fmt(xmax))
                    .append(',').append(fmt(ymax)).append(']');
        }
        if (trackId >= 0) v.append(",\"track_id\":").append(trackId);
        if (rel != null && headingDeg != null) {
            v.append(",\"bearing_deg\":")
                    .append(fmt(norm360(headingDeg + rel)));
        }
        if (headingDeg != null) {
            v.append(",\"heading_deg\":").append(fmt(headingDeg % 360));
        }
        v.append(",\"model\":\"mlkit-object-detection\"");
        v.append(",\"t\":").append(fmt(t)).append('}');
        sendUdp(v.toString());
        if (motionOnly) return; // no class claim for DETECT
        // DETECT -> corroboration store. No dist_m, ever:
        // monocular phone camera has no range.
        StringBuilder d = new StringBuilder(256);
        d.append("{\"type\":\"sensor_obs\",\"obs\":\"DETECT\"");
        d.append(",\"sensor\":\"").append(sensorId).append('"');
        d.append(",\"label\":\"").append(label).append('"');
        d.append(",\"confidence\":").append(fmt(conf));
        if (rel != null) {
            d.append(",\"bearing_rel_deg\":").append(fmt(rel));
            if (headingDeg != null) {
                d.append(",\"bearing_deg\":")
                        .append(fmt(norm360(headingDeg + rel)));
            }
        }
        d.append(",\"cam\":\"eud-rear\"");
        double[] ll = lastKnownLatLon();
        if (ll != null) {
            d.append(",\"lat\":").append(fmt(ll[0]));
            d.append(",\"lon\":").append(fmt(ll[1]));
        }
        d.append(",\"t\":").append(fmt(t)).append('}');
        sendUdp(d.toString());
    }

    private void sendUdp(String json) {
        if (stopped.get()) return;
        try {
            netExec.execute(() -> {
            try {
                if (udp == null || udp.isClosed()) {
                    udp = new DatagramSocket();
                    udp.setBroadcast(true);
                }
                byte[] bytes = json.getBytes(StandardCharsets.UTF_8);
                udp.send(new DatagramPacket(bytes, bytes.length,
                        InetAddress.getByName("255.255.255.255"), UDP_PORT));
                if (hubIp != null && !hubIp.trim().isEmpty()) {
                    udp.send(new DatagramPacket(bytes, bytes.length,
                            InetAddress.getByName(hubIp.trim()), UDP_PORT));
                }
            } catch (Exception ignored) {
                // LAN hiccup: next announce/sighting retries.
            }
            });
        } catch (Exception ignored) {
            // Pool already shut down during service teardown.
        }
    }

    /** Last-known position only if location permission was
     *  already granted for other features — never prompts. */
    private double[] lastKnownLatLon() {
        try {
            if (ContextCompat.checkSelfPermission(this,
                    Manifest.permission.ACCESS_FINE_LOCATION)
                    != PackageManager.PERMISSION_GRANTED
                    && ContextCompat.checkSelfPermission(this,
                    Manifest.permission.ACCESS_COARSE_LOCATION)
                    != PackageManager.PERMISSION_GRANTED) {
                return null;
            }
            LocationManager lm = getSystemService(LocationManager.class);
            if (lm == null) return null;
            Location best = null;
            for (String p : lm.getProviders(true)) {
                Location loc = lm.getLastKnownLocation(p);
                if (loc != null && (best == null
                        || loc.getTime() > best.getTime())) {
                    best = loc;
                }
            }
            if (best == null
                    || System.currentTimeMillis() - best.getTime()
                    > 10 * 60 * 1000L) {
                return null; // stale position is worse than none
            }
            return new double[]{best.getLatitude(), best.getLongitude()};
        } catch (Exception e) {
            return null;
        }
    }

    private String lanIp() {
        try {
            Enumeration<NetworkInterface> ifs =
                    NetworkInterface.getNetworkInterfaces();
            while (ifs.hasMoreElements()) {
                NetworkInterface ni = ifs.nextElement();
                if (!ni.isUp() || ni.isLoopback()) continue;
                Enumeration<InetAddress> addrs = ni.getInetAddresses();
                while (addrs.hasMoreElements()) {
                    InetAddress a = addrs.nextElement();
                    if (!a.isLoopbackAddress()
                            && a.getHostAddress() != null
                            && a.getHostAddress().contains(".")) {
                        return a.getHostAddress();
                    }
                }
            }
        } catch (Exception ignored) {
        }
        return null;
    }

    // --- MJPEG server ---------------------------------------------------

    private void runMjpegServer() {
        try {
            mjpeg = new MjpegServer(MJPEG_PORT);
            mjpeg.serve();
        } catch (Exception e) {
            detectorErrors++;
        }
    }

    /**
     * Minimal MJPEG-over-HTTP: GET /stream (multipart JPEG),
     * GET /status (JSON). Latest-frame-wins per client: a slow
     * hub drops frames, never queues them. Max 2 stream
     * clients; unauthenticated LAN-only by design (same trust
     * model as the OAK bridge stream) — stated in docs.
     */
    private final class MjpegServer {
        private final ServerSocket server;
        private volatile byte[] latest;
        private volatile long seq = 0;
        private final AtomicBoolean closed = new AtomicBoolean(false);
        private int clients = 0;

        MjpegServer(int port) throws IOException {
            server = new ServerSocket(port);
        }

        boolean hasClients() {
            synchronized (this) {
                return clients > 0;
            }
        }

        void publish(byte[] jpeg) {
            synchronized (this) {
                latest = jpeg;
                seq++;
                notifyAll();
            }
        }

        void close() {
            closed.set(true);
            try { server.close(); } catch (Exception ignored) {
            }
            synchronized (this) {
                notifyAll();
            }
        }

        void serve() {
            while (!closed.get() && !stopped.get()) {
                try {
                    Socket client = server.accept();
                    netExec.execute(() -> handle(client));
                } catch (IOException e) {
                    if (!closed.get()) detectorErrors++;
                    return;
                }
            }
        }

        private void handle(Socket client) {
            try {
                client.setSoTimeout(5000);
                byte[] buf = new byte[2048];
                int n = client.getInputStream().read(buf);
                String req = n > 0
                        ? new String(buf, 0, n, StandardCharsets.UTF_8) : "";
                OutputStream out = client.getOutputStream();
                if (req.startsWith("GET /status")) {
                    String body = "{\"service\":\"eud-camera\""
                            + ",\"sensor\":\"" + sensorId + "\""
                            + ",\"running\":" + running
                            + ",\"battery_pct\":" + batteryPct
                            + ",\"thermal\":\"" + thermal + "\""
                            + ",\"frame_age_s\":"
                            + fmt(lastFrameAtMs == 0 ? -1
                                    : (System.currentTimeMillis()
                                            - lastFrameAtMs) / 1000.0)
                            + "}";
                    byte[] b = body.getBytes(StandardCharsets.UTF_8);
                    out.write(("HTTP/1.1 200 OK\r\n"
                            + "Content-Type: application/json\r\n"
                            + "Content-Length: " + b.length + "\r\n\r\n")
                            .getBytes(StandardCharsets.UTF_8));
                    out.write(b);
                    out.flush();
                    client.close();
                    return;
                }
                if (!req.startsWith("GET /stream")) {
                    out.write("HTTP/1.1 404 Not Found\r\n\r\n"
                            .getBytes(StandardCharsets.UTF_8));
                    out.flush();
                    client.close();
                    return;
                }
                synchronized (this) {
                    if (clients >= 2) {
                        out.write("HTTP/1.1 503 Busy\r\n\r\n"
                                .getBytes(StandardCharsets.UTF_8));
                        out.flush();
                        client.close();
                        return;
                    }
                    clients++;
                }
                try {
                    out.write(("HTTP/1.1 200 OK\r\n"
                            + "Content-Type: multipart/x-mixed-replace;"
                            + " boundary=frame\r\n"
                            + "Cache-Control: no-cache\r\n\r\n")
                            .getBytes(StandardCharsets.UTF_8));
                    out.flush();
                    long sentSeq = -1;
                    while (!closed.get() && !stopped.get()) {
                        byte[] frame;
                        synchronized (this) {
                            long deadline =
                                    System.currentTimeMillis() + 10_000;
                            while (seq == sentSeq && !closed.get()) {
                                long wait = deadline
                                        - System.currentTimeMillis();
                                if (wait <= 0) break;
                                wait(wait);
                            }
                            frame = latest;
                            sentSeq = seq;
                        }
                        if (frame == null) continue;
                        out.write(("--frame\r\n"
                                + "Content-Type: image/jpeg\r\n"
                                + "Content-Length: " + frame.length
                                + "\r\n\r\n")
                                .getBytes(StandardCharsets.UTF_8));
                        out.write(frame);
                        out.write("\r\n".getBytes(StandardCharsets.UTF_8));
                        out.flush();
                    }
                } finally {
                    synchronized (this) {
                        clients--;
                    }
                    client.close();
                }
            } catch (Exception ignored) {
                try { client.close(); } catch (Exception ignored2) {
                }
            }
        }
    }

    // --- small helpers --------------------------------------------------

    private static double clamp01(double v) {
        return Math.max(0, Math.min(1, v));
    }

    private static double norm360(double deg) {
        double b = deg % 360.0;
        return b < 0 ? b + 360.0 : b;
    }

    private static String fmt(double v) {
        return String.format(Locale.US, "%.4f", v);
    }

    private static String esc(String s) {
        return s.replace("\\", "\\\\").replace("\"", "\\\"");
    }
}
