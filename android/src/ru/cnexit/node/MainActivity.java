package ru.cnexit.node;

import android.Manifest;
import android.app.Activity;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.provider.Settings;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;

import org.json.JSONObject;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.security.MessageDigest;

public class MainActivity extends Activity {
    private static final int REQ_NOTIF = 101;
    private static final int REQ_INSTALL = 102;

    private Button nodeButton;
    private Button updateButton;
    private String currentState = NodeService.STATE_IDLE;

    private String pendingApkUrl;
    private String pendingApkSha256;
    private String pendingVersionName;
    private boolean forceUpdateRequired = false;
    private volatile boolean downloadingUpdate = false;

    private final BroadcastReceiver stateReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            if (NodeService.ACTION_UPDATE_INFO.equals(intent.getAction())) {
                applyManifest(NodeService.getLatestVersionManifest());
                return;
            }
            String st = intent.getStringExtra(NodeService.EXTRA_STATE);
            if (st != null) {
                applyState(st);
            }
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        LogReporter.log(this, "MainActivity onCreate v" + BuildConfig.VERSION_NAME);

        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.parseColor("#0D1117"));

        LinearLayout centerBox = new LinearLayout(this);
        centerBox.setOrientation(LinearLayout.VERTICAL);
        centerBox.setGravity(Gravity.CENTER_HORIZONTAL);

        nodeButton = new Button(this);
        nodeButton.setAllCaps(false);
        nodeButton.setTextColor(Color.WHITE);
        nodeButton.setTextSize(TypedValue.COMPLEX_UNIT_SP, 19);
        nodeButton.setElevation(dp(8));
        centerBox.addView(nodeButton, new LinearLayout.LayoutParams(dp(240), dp(72)));

        updateButton = new Button(this);
        updateButton.setAllCaps(false);
        updateButton.setTextColor(Color.parseColor("#93C5FD"));
        updateButton.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14);
        updateButton.setVisibility(View.GONE);
        GradientDrawable updBg = new GradientDrawable();
        updBg.setColor(Color.parseColor("#161B22"));
        updBg.setStroke(dp(1), Color.parseColor("#30363D"));
        updBg.setCornerRadius(dp(22));
        updateButton.setBackground(updBg);
        LinearLayout.LayoutParams ulp = new LinearLayout.LayoutParams(dp(240), dp(46));
        ulp.topMargin = dp(18);
        centerBox.addView(updateButton, ulp);

        root.addView(centerBox, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER));
        setContentView(root);

        nodeButton.setOnClickListener(v -> onNodeButtonClick());
        updateButton.setOnClickListener(v -> onUpdateClick());
        applyState(NodeService.getState());
    }

    @Override
    protected void onStart() {
        super.onStart();
        IntentFilter filter = new IntentFilter();
        filter.addAction(NodeService.ACTION_STATE);
        filter.addAction(NodeService.ACTION_UPDATE_INFO);
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(stateReceiver, filter, Context.RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(stateReceiver, filter);
        }
        applyState(NodeService.getState());
        applyManifest(NodeService.getLatestVersionManifest());
        checkUpdateAsync();
    }

    @Override
    protected void onStop() {
        super.onStop();
        try {
            unregisterReceiver(stateReceiver);
        } catch (IllegalArgumentException ignored) {
        }
    }

    private void onNodeButtonClick() {
        if (forceUpdateRequired) {
            onUpdateClick();
            return;
        }
        if (NodeService.STATE_ACTIVE.equals(currentState) || NodeService.STATE_CONNECTING.equals(currentState)) {
            LogReporter.log(this, "User tapped Stop");
            Intent stopIntent = new Intent(this, NodeService.class);
            stopIntent.setAction(NodeService.ACTION_STOP);
            startService(stopIntent);
            applyState(NodeService.STATE_IDLE);
            return;
        }
        LogReporter.log(this, "User tapped Become Node");
        if (Build.VERSION.SDK_INT >= 33
                && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, REQ_NOTIF);
            return;
        }
        startNodeService();
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode == REQ_NOTIF) {
            startNodeService();
        }
    }

    private void startNodeService() {
        Intent startIntent = new Intent(this, NodeService.class);
        startIntent.setAction(NodeService.ACTION_START);
        if (Build.VERSION.SDK_INT >= 26) {
            startForegroundService(startIntent);
        } else {
            startService(startIntent);
        }
        applyState(NodeService.STATE_CONNECTING);
    }

    private void applyState(String state) {
        currentState = state;
        int color;
        String text;
        if (NodeService.STATE_UPDATE_REQUIRED.equals(state) || forceUpdateRequired) {
            color = Color.parseColor("#DC2626");
            text = "Обновить (v" + (pendingVersionName != null ? pendingVersionName : "…") + ")";
        } else if (NodeService.STATE_ACTIVE.equals(state)) {
            color = Color.parseColor("#16A34A");
            text = "Нода активна";
        } else if (NodeService.STATE_CONNECTING.equals(state)) {
            color = Color.parseColor("#D97706");
            text = "Подключение…";
        } else if (NodeService.STATE_ERROR.equals(state)) {
            color = Color.parseColor("#DC2626");
            text = "Ошибка · Повторить";
        } else {
            color = Color.parseColor("#2563EB");
            text = "Стать нодой";
        }
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(color);
        bg.setCornerRadius(dp(36));
        nodeButton.setBackground(bg);
        nodeButton.setText(text);
    }

    private void checkUpdateAsync() {
        new Thread(() -> {
            try {
                JSONObject m = NodeService.fetchVersionManifest();
                if (m != null) {
                    runOnUiThread(() -> applyManifest(m));
                }
            } catch (Exception e) {
                LogReporter.log(this, "UI version check failed: " + e.getMessage());
                LogReporter.flushAsync(this);
            }
        }, "cn-upd-check").start();
    }

    private void applyManifest(JSONObject m) {
        if (m == null) {
            return;
        }
        int remoteCode = m.optInt("android_version_code", 0);
        String apkUrl = m.optString("android_url", "");
        String sha = m.optString("android_sha256", "");
        String vName = m.optString("android_version_name", "");
        if (remoteCode > BuildConfig.VERSION_CODE && !apkUrl.isEmpty() && !sha.isEmpty()) {
            pendingApkUrl = apkUrl;
            pendingApkSha256 = sha;
            pendingVersionName = vName;
            forceUpdateRequired = NodeService.isForceUpdateRequired(m);
            if (forceUpdateRequired) {
                applyState(NodeService.STATE_UPDATE_REQUIRED);
                updateButton.setVisibility(View.GONE);
                if (!downloadingUpdate && Build.VERSION.SDK_INT >= 26
                        && getPackageManager().canRequestPackageInstalls()) {
                    downloadAndInstallUpdate();
                }
            } else if (!downloadingUpdate) {
                updateButton.setText("Обновить (v" + vName + ")");
                updateButton.setVisibility(View.VISIBLE);
            }
        }
    }

    private void onUpdateClick() {
        if (downloadingUpdate || pendingApkUrl == null) {
            return;
        }
        if (Build.VERSION.SDK_INT >= 26 && !getPackageManager().canRequestPackageInstalls()) {
            Intent permIntent = new Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:" + getPackageName()));
            startActivityForResult(permIntent, REQ_INSTALL);
            return;
        }
        downloadAndInstallUpdate();
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == REQ_INSTALL && Build.VERSION.SDK_INT >= 26
                && getPackageManager().canRequestPackageInstalls()) {
            downloadAndInstallUpdate();
        }
    }

    private void downloadAndInstallUpdate() {
        downloadingUpdate = true;
        if (forceUpdateRequired) {
            nodeButton.setText("Загрузка…");
        } else {
            updateButton.setText("Загрузка…");
        }
        LogReporter.log(this, "Downloading APK update from " + pendingApkUrl);
        new Thread(() -> {
            try {
                URL url = new URL(pendingApkUrl);
                HttpURLConnection conn = (HttpURLConnection) url.openConnection();
                conn.setConnectTimeout(15000);
                conn.setReadTimeout(30000);
                if (conn.getResponseCode() != 200) {
                    throw new IllegalStateException("HTTP " + conn.getResponseCode());
                }
                File tmp = new File(getFilesDir(), "update.tmp");
                MessageDigest md = MessageDigest.getInstance("SHA-256");
                try (InputStream is = conn.getInputStream();
                     FileOutputStream fos = new FileOutputStream(tmp, false)) {
                    byte[] buf = new byte[16384];
                    int n;
                    while ((n = is.read(buf)) > 0) {
                        fos.write(buf, 0, n);
                        md.update(buf, 0, n);
                    }
                }
                conn.disconnect();
                byte[] digest = md.digest();
                StringBuilder hex = new StringBuilder();
                for (byte b : digest) {
                    hex.append(String.format("%02x", b));
                }
                if (!hex.toString().equalsIgnoreCase(pendingApkSha256)) {
                    tmp.delete();
                    throw new SecurityException("SHA256 mismatch");
                }
                File outApk = new File(getFilesDir(), "update.apk");
                if (outApk.exists()) {
                    outApk.delete();
                }
                if (!tmp.renameTo(outApk)) {
                    throw new IllegalStateException("Rename failed");
                }
                LogReporter.log(this, "Update APK verified OK, launching installer");
                LogReporter.flushNow();
                runOnUiThread(() -> {
                    downloadingUpdate = false;
                    applyState(currentState);
                    Uri apkUri = Uri.parse("content://ru.cnexit.node.provider/update.apk");
                    Intent installIntent = new Intent(Intent.ACTION_INSTALL_PACKAGE);
                    installIntent.setData(apkUri);
                    installIntent.setFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK);
                    startActivity(installIntent);
                });
            } catch (Exception e) {
                LogReporter.log(this, "Update download failed: " + e.getMessage());
                LogReporter.flushAsync(this);
                runOnUiThread(() -> {
                    downloadingUpdate = false;
                    if (forceUpdateRequired) {
                        nodeButton.setText("Ошибка · Повторить");
                    } else {
                        updateButton.setText("Ошибка · Повторить");
                    }
                });
            }
        }, "cn-upd-dl").start();
    }

    private int dp(int value) {
        return Math.round(TypedValue.applyDimension(
                TypedValue.COMPLEX_UNIT_DIP, value, getResources().getDisplayMetrics()));
    }
}
