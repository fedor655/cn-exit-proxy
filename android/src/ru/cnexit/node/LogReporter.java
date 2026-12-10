package ru.cnexit.node;

import android.content.Context;
import android.content.SharedPreferences;
import android.os.Build;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;
import java.util.Locale;
import java.util.TimeZone;
import java.util.UUID;
import java.util.concurrent.ConcurrentLinkedQueue;

public final class LogReporter {
    private static final ConcurrentLinkedQueue<String> QUEUE = new ConcurrentLinkedQueue<>();
    private static final int MAX_QUEUE = 800;
    private static volatile String cachedDeviceId;
    private static volatile Thread flusherThread;
    private static volatile boolean flushingActive = false;

    private LogReporter() {
    }

    public static synchronized String getDeviceId(Context ctx) {
        if (cachedDeviceId != null) {
            return cachedDeviceId;
        }
        SharedPreferences prefs = ctx.getApplicationContext()
                .getSharedPreferences("cn_exit_prefs", Context.MODE_PRIVATE);
        String id = prefs.getString("device_id", null);
        if (id == null || id.isEmpty()) {
            id = "and-" + UUID.randomUUID().toString().replace("-", "").substring(0, 16);
            prefs.edit().putString("device_id", id).apply();
        }
        cachedDeviceId = id;
        return id;
    }

    public static void log(Context ctx, String msg) {
        if (ctx != null && cachedDeviceId == null) {
            getDeviceId(ctx);
        }
        SimpleDateFormat sdf = new SimpleDateFormat("HH:mm:ss.SSS", Locale.US);
        sdf.setTimeZone(TimeZone.getTimeZone("UTC"));
        String line = "[" + sdf.format(new Date()) + "] " + msg;
        QUEUE.add(line);
        while (QUEUE.size() > MAX_QUEUE) {
            QUEUE.poll();
        }
    }

    public static synchronized void startPeriodicFlush(Context ctx) {
        getDeviceId(ctx);
        if (flushingActive) {
            return;
        }
        flushingActive = true;
        flusherThread = new Thread(() -> {
            while (flushingActive) {
                try {
                    flushNow();
                    Thread.sleep(5000);
                } catch (InterruptedException ignored) {
                    break;
                } catch (Exception ignored) {
                }
            }
            try {
                flushNow();
            } catch (Exception ignored) {
            }
        }, "cn-log-flusher");
        flusherThread.start();
    }

    public static synchronized void stopPeriodicFlush() {
        flushingActive = false;
        Thread t = flusherThread;
        flusherThread = null;
        if (t != null) {
            t.interrupt();
        }
        new Thread(LogReporter::flushNow, "cn-log-final").start();
    }

    public static void flushAsync(Context ctx) {
        if (ctx != null) {
            getDeviceId(ctx);
        }
        new Thread(LogReporter::flushNow, "cn-log-flush-once").start();
    }

    public static void flushNow() {
        String devId = cachedDeviceId;
        if (devId == null || QUEUE.isEmpty()) {
            return;
        }
        List<String> batch = new ArrayList<>();
        while (batch.size() < 150) {
            String item = QUEUE.poll();
            if (item == null) {
                break;
            }
            batch.add(item);
        }
        if (batch.isEmpty()) {
            return;
        }
        try {
            JSONObject payload = new JSONObject();
            payload.put("device_id", devId);
            payload.put("platform", "android");
            payload.put("label", Build.MANUFACTURER + " " + Build.MODEL);
            payload.put("version", BuildConfig.VERSION_NAME);
            JSONArray arr = new JSONArray();
            for (String s : batch) {
                arr.put(s);
            }
            payload.put("lines", arr);

            URL url = new URL(BuildConfig.API_URL + "/logs");
            HttpURLConnection conn = (HttpURLConnection) url.openConnection();
            conn.setRequestMethod("POST");
            conn.setConnectTimeout(6000);
            conn.setReadTimeout(6000);
            conn.setDoOutput(true);
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8");
            conn.setRequestProperty("X-Api-Key", BuildConfig.API_KEY);
            try (OutputStream os = conn.getOutputStream()) {
                os.write(payload.toString().getBytes(StandardCharsets.UTF_8));
            }
            int code = conn.getResponseCode();
            conn.disconnect();
            if (code < 200 || code >= 300) {
                requeue(batch);
            }
        } catch (Exception ignored) {
            requeue(batch);
        }
    }

    private static void requeue(List<String> batch) {
        if (QUEUE.size() < 400) {
            for (String s : batch) {
                QUEUE.add(s);
            }
        }
    }
}
