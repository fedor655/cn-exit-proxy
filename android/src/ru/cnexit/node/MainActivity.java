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
import android.os.Build;
import android.os.Bundle;
import android.util.TypedValue;
import android.view.Gravity;
import android.widget.Button;
import android.widget.FrameLayout;

public class MainActivity extends Activity {
    private static final int REQ_NOTIF = 101;
    private Button nodeButton;
    private String currentState = NodeService.STATE_IDLE;

    private final BroadcastReceiver stateReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            String st = intent.getStringExtra(NodeService.EXTRA_STATE);
            if (st != null) {
                applyState(st);
            }
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.parseColor("#0D1117"));

        nodeButton = new Button(this);
        nodeButton.setAllCaps(false);
        nodeButton.setTextColor(Color.WHITE);
        nodeButton.setTextSize(TypedValue.COMPLEX_UNIT_SP, 19);
        nodeButton.setElevation(dp(8));

        int w = dp(240);
        int h = dp(72);
        FrameLayout.LayoutParams lp = new FrameLayout.LayoutParams(w, h, Gravity.CENTER);
        root.addView(nodeButton, lp);
        setContentView(root);

        nodeButton.setOnClickListener(v -> onNodeButtonClick());
        applyState(NodeService.getState());
    }

    @Override
    protected void onStart() {
        super.onStart();
        IntentFilter filter = new IntentFilter(NodeService.ACTION_STATE);
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(stateReceiver, filter, Context.RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(stateReceiver, filter);
        }
        applyState(NodeService.getState());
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
        if (NodeService.STATE_ACTIVE.equals(currentState) || NodeService.STATE_CONNECTING.equals(currentState)) {
            Intent stopIntent = new Intent(this, NodeService.class);
            stopIntent.setAction(NodeService.ACTION_STOP);
            startService(stopIntent);
            applyState(NodeService.STATE_IDLE);
            return;
        }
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
        if (NodeService.STATE_ACTIVE.equals(state)) {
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

    private int dp(int value) {
        return Math.round(TypedValue.applyDimension(
                TypedValue.COMPLEX_UNIT_DIP, value, getResources().getDisplayMetrics()));
    }
}
