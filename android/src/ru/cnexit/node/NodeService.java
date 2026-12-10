package ru.cnexit.node;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.ServiceInfo;
import android.os.Build;
import android.os.IBinder;
import android.os.PowerManager;

import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.UUID;

public class NodeService extends Service {
    public static final String ACTION_START = "ru.cnexit.node.START";
    public static final String ACTION_STOP = "ru.cnexit.node.STOP";
    public static final String ACTION_STATE = "ru.cnexit.node.STATE";
    public static final String EXTRA_STATE = "state";

    public static final String STATE_IDLE = "IDLE";
    public static final String STATE_CONNECTING = "CONNECTING";
    public static final String STATE_ACTIVE = "ACTIVE";
    public static final String STATE_ERROR = "ERROR";

    private static final String CHANNEL_ID = "cn_exit_node";
    private static final int NOTIF_ID = 1001;

    private static volatile String currentState = STATE_IDLE;

    private volatile boolean running = false;
    private Process frpProcess;
    private Thread workerThread;
    private PowerManager.WakeLock wakeLock;

    public static String getState() {
        return currentState;
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        String action = intent != null ? intent.getAction() : ACTION_START;
        if (ACTION_STOP.equals(action)) {
            stopNode();
            stopSelf();
            return START_NOT_STICKY;
        }
        startNode();
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        stopNode();
        super.onDestroy();
    }

    private void startNode() {
        ensureNotificationChannel();
        Notification notif = buildNotification("Подключение…");
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(NOTIF_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
        } else {
            startForeground(NOTIF_ID, notif);
        }
        if (running) {
            return;
        }
        running = true;
        acquireWakeLock();
        updateState(STATE_CONNECTING);

        workerThread = new Thread(this::runLoop, "cn-node-worker");
        workerThread.start();
    }

    private void stopNode() {
        running = false;
        Process p = frpProcess;
        frpProcess = null;
        if (p != null) {
            p.destroyForcibly();
        }
        releaseWakeLock();
        updateState(STATE_IDLE);
        new Thread(this::releaseLeaseQuietly, "cn-node-release").start();
        stopForeground(STOP_FOREGROUND_REMOVE);
    }

    private void runLoop() {
        String deviceId = getOrCreateDeviceId();
        String binPath = getApplicationInfo().nativeLibraryDir + "/libfrpc.so";

        while (running) {
            try {
                updateState(STATE_CONNECTING);
                updateNotification("Подключение…");

                JSONObject lease = requestLease(deviceId);
                File cfgFile = writeFrpConfig(lease);

                ProcessBuilder pb = new ProcessBuilder(binPath, "-c", cfgFile.getAbsolutePath());
                pb.redirectErrorStream(true);
                Process p = pb.start();
                frpProcess = p;

                try (BufferedReader br = new BufferedReader(
                        new InputStreamReader(p.getInputStream(), StandardCharsets.UTF_8))) {
                    String line;
                    while (running && (line = br.readLine()) != null) {
                        if (line.contains("start proxy success")) {
                            updateState(STATE_ACTIVE);
                            updateNotification("Нода активна");
                        } else if (line.contains("login to server failed")
                                || line.contains("authorization failed")
                                || line.contains("start error")) {
                            updateState(STATE_ERROR);
                            updateNotification("Ошибка подключения");
                        }
                    }
                }
                p.waitFor();
            } catch (Exception ignored) {
                if (running) {
                    updateState(STATE_ERROR);
                    updateNotification("Повтор через 5 сек…");
                }
            } finally {
                Process p = frpProcess;
                frpProcess = null;
                if (p != null) {
                    p.destroyForcibly();
                }
            }

            if (running) {
                try {
                    Thread.sleep(5000);
                } catch (InterruptedException ignored) {
                    break;
                }
            }
        }
    }

    private JSONObject requestLease(String deviceId) throws Exception {
        URL url = new URL(BuildConfig.API_URL + "/lease");
        HttpURLConnection conn = (HttpURLConnection) url.openConnection();
        conn.setRequestMethod("POST");
        conn.setConnectTimeout(10000);
        conn.setReadTimeout(10000);
        conn.setDoOutput(true);
        conn.setRequestProperty("Content-Type", "application/json");
        conn.setRequestProperty("X-Api-Key", BuildConfig.API_KEY);

        JSONObject req = new JSONObject();
        req.put("device_id", deviceId);
        req.put("platform", "android");
        req.put("label", Build.MODEL != null ? Build.MODEL : "Android");

        byte[] payload = req.toString().getBytes(StandardCharsets.UTF_8);
        try (OutputStream os = conn.getOutputStream()) {
            os.write(payload);
        }
        int code = conn.getResponseCode();
        if (code < 200 || code >= 300) {
            throw new IllegalStateException("Lease HTTP " + code);
        }
        try (BufferedReader br = new BufferedReader(
                new InputStreamReader(conn.getInputStream(), StandardCharsets.UTF_8))) {
            StringBuilder sb = new StringBuilder();
            String line;
            while ((line = br.readLine()) != null) {
                sb.append(line);
            }
            return new JSONObject(sb.toString());
        } finally {
            conn.disconnect();
        }
    }

    private void releaseLeaseQuietly() {
        try {
            URL url = new URL(BuildConfig.API_URL + "/release");
            HttpURLConnection conn = (HttpURLConnection) url.openConnection();
            conn.setRequestMethod("POST");
            conn.setConnectTimeout(4000);
            conn.setReadTimeout(4000);
            conn.setDoOutput(true);
            conn.setRequestProperty("Content-Type", "application/json");
            conn.setRequestProperty("X-Api-Key", BuildConfig.API_KEY);
            JSONObject req = new JSONObject();
            req.put("device_id", getOrCreateDeviceId());
            try (OutputStream os = conn.getOutputStream()) {
                os.write(req.toString().getBytes(StandardCharsets.UTF_8));
            }
            conn.getResponseCode();
            conn.disconnect();
        } catch (Exception ignored) {
        }
    }

    private File writeFrpConfig(JSONObject lease) throws Exception {
        String toml = ""
                + "serverAddr = \"" + lease.getString("server_addr") + "\"\n"
                + "serverPort = " + lease.getInt("server_port") + "\n"
                + "loginFailExit = false\n"
                + "log.to = \"console\"\n"
                + "log.level = \"info\"\n"
                + "log.disablePrintColor = true\n"
                + "auth.method = \"token\"\n"
                + "auth.token = \"" + lease.getString("frp_token") + "\"\n"
                + "transport.protocol = \"" + lease.optString("transport", "wss") + "\"\n\n"
                + "[[proxies]]\n"
                + "name = \"" + lease.getString("proxy_name") + "\"\n"
                + "type = \"tcp\"\n"
                + "remotePort = " + lease.getInt("remote_port") + "\n\n"
                + "[proxies.plugin]\n"
                + "type = \"socks5\"\n"
                + "username = \"" + lease.getString("socks_user") + "\"\n"
                + "password = \"" + lease.getString("socks_pass") + "\"\n";

        File out = new File(getFilesDir(), "frpc.toml");
        try (FileOutputStream fos = new FileOutputStream(out, false)) {
            fos.write(toml.getBytes(StandardCharsets.UTF_8));
        }
        return out;
    }

    private String getOrCreateDeviceId() {
        SharedPreferences prefs = getSharedPreferences("cn_exit_prefs", MODE_PRIVATE);
        String id = prefs.getString("device_id", null);
        if (id == null || id.isEmpty()) {
            id = "and-" + UUID.randomUUID().toString().replace("-", "").substring(0, 16);
            prefs.edit().putString("device_id", id).apply();
        }
        return id;
    }

    private void updateState(String state) {
        currentState = state;
        Intent i = new Intent(ACTION_STATE);
        i.setPackage(getPackageName());
        i.putExtra(EXTRA_STATE, state);
        sendBroadcast(i);
    }

    private void ensureNotificationChannel() {
        if (Build.VERSION.SDK_INT >= 26) {
            NotificationChannel ch = new NotificationChannel(
                    CHANNEL_ID, "CN Exit", NotificationManager.IMPORTANCE_LOW);
            NotificationManager nm = getSystemService(NotificationManager.class);
            if (nm != null) {
                nm.createNotificationChannel(ch);
            }
        }
    }

    private void updateNotification(String text) {
        NotificationManager nm = getSystemService(NotificationManager.class);
        if (nm != null && running) {
            nm.notify(NOTIF_ID, buildNotification(text));
        }
    }

    private Notification buildNotification(String text) {
        Intent openIntent = new Intent(this, MainActivity.class);
        PendingIntent openPi = PendingIntent.getActivity(
                this, 0, openIntent, PendingIntent.FLAG_IMMUTABLE);

        Intent stopIntent = new Intent(this, NodeService.class);
        stopIntent.setAction(ACTION_STOP);
        PendingIntent stopPi = PendingIntent.getService(
                this, 1, stopIntent, PendingIntent.FLAG_IMMUTABLE);

        Notification.Builder b = Build.VERSION.SDK_INT >= 26
                ? new Notification.Builder(this, CHANNEL_ID)
                : new Notification.Builder(this);
        return b.setContentTitle("CN Exit")
                .setContentText(text)
                .setSmallIcon(R.drawable.ic_node)
                .setContentIntent(openPi)
                .setOngoing(true)
                .addAction(new Notification.Action.Builder(null, "Остановить", stopPi).build())
                .build();
    }

    private void acquireWakeLock() {
        if (wakeLock == null) {
            PowerManager pm = (PowerManager) getSystemService(POWER_SERVICE);
            if (pm != null) {
                wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "CNExit:ReverseTunnel");
                wakeLock.acquire();
            }
        }
    }

    private void releaseWakeLock() {
        if (wakeLock != null && wakeLock.isHeld()) {
            wakeLock.release();
        }
        wakeLock = null;
    }
}
