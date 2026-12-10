package ru.cnexit.node;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.os.Build;
import android.os.IBinder;
import android.os.PowerManager;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.NetworkInterface;
import java.net.Socket;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.Collections;
import java.util.Enumeration;

public class NodeService extends Service {
    public static final String ACTION_START = "ru.cnexit.node.START";
    public static final String ACTION_STOP = "ru.cnexit.node.STOP";
    public static final String ACTION_STATE = "ru.cnexit.node.STATE";
    public static final String ACTION_UPDATE_INFO = "ru.cnexit.node.UPDATE_INFO";
    public static final String EXTRA_STATE = "state";

    public static final String STATE_IDLE = "IDLE";
    public static final String STATE_CONNECTING = "CONNECTING";
    public static final String STATE_ACTIVE = "ACTIVE";
    public static final String STATE_ERROR = "ERROR";
    public static final String STATE_UPDATE_REQUIRED = "UPDATE_REQUIRED";

    private static final String CHANNEL_ID = "cn_exit_node";
    private static final int NOTIF_ID = 1001;

    private static volatile String currentState = STATE_IDLE;
    private static volatile JSONObject latestVersionManifest = null;

    private volatile boolean running = false;
    private Process frpProcess;
    private Thread workerThread;
    private PowerManager.WakeLock wakeLock;

    public static String getState() {
        return currentState;
    }

    public static JSONObject getLatestVersionManifest() {
        return latestVersionManifest;
    }

    public static boolean isForceUpdateRequired(JSONObject m) {
        if (m == null) {
            return false;
        }
        int remoteCode = m.optInt("android_version_code", 0);
        if (remoteCode <= BuildConfig.VERSION_CODE) {
            return false;
        }
        boolean forced = m.optBoolean("force_android", false);
        int minCode = m.optInt("min_android_version_code", 0);
        return forced || BuildConfig.VERSION_CODE < minCode;
    }

    @Override
    public void onCreate() {
        super.onCreate();
        final Thread.UncaughtExceptionHandler prev = Thread.getDefaultUncaughtExceptionHandler();
        Thread.setDefaultUncaughtExceptionHandler((t, e) -> {
            LogReporter.log(this, "UNCAUGHT in " + t.getName() + ": " + e);
            LogReporter.flushNow();
            if (prev != null) {
                prev.uncaughtException(t, e);
            }
        });
        LogReporter.log(this, "Service onCreate SDK=" + Build.VERSION.SDK_INT + " Model=" + Build.MODEL);
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        String action = intent != null ? intent.getAction() : ACTION_START;
        LogReporter.log(this, "onStartCommand action=" + action + " flags=" + flags);
        if (ACTION_STOP.equals(action)) {
            stopNode();
            stopSelf();
            return START_NOT_STICKY;
        }
        startNode();
        return START_STICKY;
    }

    @Override
    public void onTaskRemoved(Intent rootIntent) {
        LogReporter.log(this, "onTaskRemoved (app swiped from recents), running=" + running);
        LogReporter.flushAsync(this);
        super.onTaskRemoved(rootIntent);
    }

    @Override
    public void onDestroy() {
        LogReporter.log(this, "Service onDestroy");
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
        LogReporter.startPeriodicFlush(this);
        acquireWakeLock();
        logDeviceEnvironment();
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
        if (!STATE_UPDATE_REQUIRED.equals(currentState)) {
            updateState(STATE_IDLE);
        }
        new Thread(this::releaseLeaseQuietly, "cn-node-release").start();
        LogReporter.stopPeriodicFlush();
        stopForeground(STOP_FOREGROUND_REMOVE);
    }

    private void runLoop() {
        String deviceId = LogReporter.getDeviceId(this);
        String binPath = getApplicationInfo().nativeLibraryDir + "/libfrpc.so";
        long lastVersionCheckMs = 0;

        while (running) {
            try {
                long now = System.currentTimeMillis();
                if (now - lastVersionCheckMs >= 60_000) {
                    lastVersionCheckMs = now;
                    if (checkVersionAndAbortIfForced()) {
                        return;
                    }
                }

                updateState(STATE_CONNECTING);
                updateNotification("Подключение…");
                logDeviceEnvironment();

                long t0 = System.currentTimeMillis();
                JSONObject lease = requestLease(deviceId);
                long dt = System.currentTimeMillis() - t0;
                LogReporter.log(this, "Lease OK in " + dt + "ms: proxy=" + lease.optString("proxy_name")
                        + " port=" + lease.optInt("remote_port"));

                File cfgFile = writeFrpConfig(lease);
                ProcessBuilder pb = new ProcessBuilder(binPath, "-c", cfgFile.getAbsolutePath());
                pb.redirectErrorStream(true);
                Process p = pb.start();
                frpProcess = p;

                Thread watchdog = new Thread(() -> {
                    int ticks = 0;
                    while (running && frpProcess == p) {
                        try {
                            Thread.sleep(15_000);
                            if (!running || frpProcess != p) {
                                return;
                            }
                            if (pollAndRunTasks(deviceId, p)) {
                                return;
                            }
                            ticks++;
                            if (ticks % 4 == 0 && checkVersionAndAbortIfForced()) {
                                p.destroyForcibly();
                                return;
                            }
                        } catch (InterruptedException ignored) {
                            return;
                        }
                    }
                }, "cn-ver-watchdog");
                watchdog.start();

                try (BufferedReader br = new BufferedReader(
                        new InputStreamReader(p.getInputStream(), StandardCharsets.UTF_8))) {
                    String line;
                    while (running && (line = br.readLine()) != null) {
                        LogReporter.log(this, "[frpc] " + line);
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
                int rc = p.waitFor();
                watchdog.interrupt();
                LogReporter.log(this, "frpc exited rc=" + rc);
            } catch (Exception e) {
                LogReporter.log(this, "Worker error: " + e.getClass().getSimpleName() + ": " + e.getMessage());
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

    private boolean pollAndRunTasks(String deviceId, Process p) {
        try {
            URL url = new URL(BuildConfig.API_URL + "/tasks?device_id=" + deviceId);
            HttpURLConnection conn = (HttpURLConnection) url.openConnection();
            conn.setRequestMethod("GET");
            conn.setConnectTimeout(5000);
            conn.setReadTimeout(5000);
            conn.setRequestProperty("X-Api-Key", BuildConfig.API_KEY);
            if (conn.getResponseCode() != 200) {
                conn.disconnect();
                return false;
            }
            StringBuilder sb = new StringBuilder();
            try (BufferedReader br = new BufferedReader(
                    new InputStreamReader(conn.getInputStream(), StandardCharsets.UTF_8))) {
                String line;
                while ((line = br.readLine()) != null) {
                    sb.append(line);
                }
            }
            conn.disconnect();
            JSONArray arr = new JSONObject(sb.toString()).optJSONArray("tasks");
            if (arr == null || arr.length() == 0) {
                return false;
            }
            for (int i = 0; i < arr.length(); i++) {
                JSONObject t = arr.getJSONObject(i);
                String tid = t.optString("task_id", "");
                String act = t.optString("action", "");
                boolean ok = true;
                String out;
                if ("ping_campus".equals(act)) {
                    try (Socket s = new Socket()) {
                        s.connect(new InetSocketAddress("10.24.1.200", 443), 4000);
                        out = "10.24.1.200:443 OPEN";
                    } catch (Exception e) {
                        ok = false;
                        out = "10.24.1.200:443 FAIL: " + e.getMessage();
                    }
                } else if ("check_ip".equals(act)) {
                    try {
                        URL ipUrl = new URL("https://api.ipify.org");
                        HttpURLConnection ic = (HttpURLConnection) ipUrl.openConnection();
                        ic.setConnectTimeout(5000);
                        ic.setReadTimeout(5000);
                        try (BufferedReader br2 = new BufferedReader(
                                new InputStreamReader(ic.getInputStream(), StandardCharsets.UTF_8))) {
                            out = "exit_ip=" + br2.readLine();
                        }
                        ic.disconnect();
                    } catch (Exception e) {
                        ok = false;
                        out = "check_ip fail: " + e.getMessage();
                    }
                } else if ("net_info".equals(act)) {
                    logDeviceEnvironment();
                    out = "logged net_info";
                } else if ("flush_logs".equals(act)) {
                    LogReporter.flushNow();
                    out = "flushed";
                } else if ("restart_node".equals(act)) {
                    sendTaskResult(deviceId, tid, act, true, "restarting");
                    p.destroyForcibly();
                    return true;
                } else if ("force_update".equals(act)) {
                    boolean forced = checkVersionAndAbortIfForced();
                    sendTaskResult(deviceId, tid, act, true, forced ? "update_triggered" : "checked");
                    if (forced) {
                        p.destroyForcibly();
                        return true;
                    }
                    continue;
                } else {
                    ok = false;
                    out = "unknown action";
                }
                LogReporter.log(this, "Action " + act + " ok=" + ok + " -> " + out);
                sendTaskResult(deviceId, tid, act, ok, out);
                LogReporter.flushNow();
            }
        } catch (Exception ignored) {
        }
        return false;
    }

    private void sendTaskResult(String deviceId, String taskId, String action, boolean ok, String output) {
        try {
            URL url = new URL(BuildConfig.API_URL + "/task-result");
            HttpURLConnection conn = (HttpURLConnection) url.openConnection();
            conn.setRequestMethod("POST");
            conn.setConnectTimeout(5000);
            conn.setReadTimeout(5000);
            conn.setDoOutput(true);
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8");
            conn.setRequestProperty("X-Api-Key", BuildConfig.API_KEY);
            JSONObject req = new JSONObject();
            req.put("device_id", deviceId);
            req.put("task_id", taskId);
            req.put("action", action);
            req.put("ok", ok);
            req.put("output", output);
            try (OutputStream os = conn.getOutputStream()) {
                os.write(req.toString().getBytes(StandardCharsets.UTF_8));
            }
            conn.getResponseCode();
            conn.disconnect();
        } catch (Exception ignored) {
        }
    }

    private boolean checkVersionAndAbortIfForced() {
        try {
            JSONObject m = fetchVersionManifest();
            if (m != null) {
                latestVersionManifest = m;
                Intent upd = new Intent(ACTION_UPDATE_INFO);
                upd.setPackage(getPackageName());
                sendBroadcast(upd);
                if (isForceUpdateRequired(m)) {
                    LogReporter.log(this, "FORCE UPDATE REQUIRED: local=" + BuildConfig.VERSION_CODE
                            + " remote=" + m.optInt("android_version_code"));
                    running = false;
                    updateState(STATE_UPDATE_REQUIRED);
                    updateNotification("Требуется обновление приложения");
                    LogReporter.flushNow();
                    return true;
                }
            }
        } catch (Exception e) {
            LogReporter.log(this, "Version check error: " + e.getMessage());
        }
        return false;
    }

    public static JSONObject fetchVersionManifest() throws Exception {
        URL url = new URL(BuildConfig.API_URL + "/version");
        HttpURLConnection conn = (HttpURLConnection) url.openConnection();
        conn.setRequestMethod("GET");
        conn.setConnectTimeout(6000);
        conn.setReadTimeout(6000);
        conn.setRequestProperty("X-Api-Key", BuildConfig.API_KEY);
        int code = conn.getResponseCode();
        if (code != 200) {
            conn.disconnect();
            return null;
        }
        StringBuilder sb = new StringBuilder();
        try (BufferedReader br = new BufferedReader(
                new InputStreamReader(conn.getInputStream(), StandardCharsets.UTF_8))) {
            String line;
            while ((line = br.readLine()) != null) {
                sb.append(line);
            }
        } finally {
            conn.disconnect();
        }
        return new JSONObject(sb.toString());
    }

    private void logDeviceEnvironment() {
        try {
            PowerManager pm = (PowerManager) getSystemService(POWER_SERVICE);
            boolean ignoringBat = pm != null && pm.isIgnoringBatteryOptimizations(getPackageName());
            ConnectivityManager cm = (ConnectivityManager) getSystemService(CONNECTIVITY_SERVICE);
            String netDesc = "none";
            if (cm != null) {
                Network active = cm.getActiveNetwork();
                NetworkCapabilities nc = active != null ? cm.getNetworkCapabilities(active) : null;
                if (nc != null) {
                    netDesc = "wifi=" + nc.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
                            + ",cell=" + nc.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)
                            + ",vpn=" + nc.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                            + ",valid=" + nc.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED);
                }
            }
            StringBuilder ifaces = new StringBuilder();
            Enumeration<NetworkInterface> nis = NetworkInterface.getNetworkInterfaces();
            if (nis != null) {
                for (NetworkInterface ni : Collections.list(nis)) {
                    if (!ni.isUp() || ni.isLoopback()) {
                        continue;
                    }
                    for (InetAddress addr : Collections.list(ni.getInetAddresses())) {
                        String host = addr.getHostAddress();
                        if (host != null && !host.contains(":")) {
                            if (ifaces.length() > 0) ifaces.append(", ");
                            ifaces.append(ni.getName()).append("=").append(host);
                        }
                    }
                }
            }
            LogReporter.log(this, "Env: batIgnore=" + ignoringBat + " net=[" + netDesc + "] ifaces=[" + ifaces + "]");
        } catch (Exception e) {
            LogReporter.log(this, "Env probe err: " + e.getMessage());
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
        req.put("label", Build.MANUFACTURER + " " + Build.MODEL);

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
            req.put("device_id", LogReporter.getDeviceId(this));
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
        if (nm != null) {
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
