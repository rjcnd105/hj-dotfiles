package com.hj.foldsync.boot;

import android.content.Context;
import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;
import android.util.Log;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Quick Settings Tile ("FoldSync"): 1-tap ON/OFF toggle for FoldSync + adbd.
 *   - ON  (STATE_ACTIVE):   USB debugging + wireless debugging ON, fold-watch running.
 *   - OFF (STATE_INACTIVE): Watchdog paused, wireless & USB debugging OFF (Developer options intact).
 */
public class FoldSyncTileService extends TileService {
    private static final String TAG = "FoldSyncBoot";
    private static final AtomicBoolean BUSY = new AtomicBoolean(false);

    private void updateTileUi(int state, String subtitle) {
        Tile tile = getQsTile();
        if (tile == null) return;
        tile.setLabel("FoldSync");
        tile.setSubtitle(subtitle);
        tile.setState(state);
        tile.updateTile();
    }

    @Override
    public void onStartListening() {
        super.onStartListening();
        if (BUSY.get()) return;
        final Context appCtx = getApplicationContext();
        new Thread(() -> {
            if (IgniteRunner.isPaused(appCtx)) {
                updateTileUi(Tile.STATE_INACTIVE, "디버깅 꺼짐");
            } else {
                boolean alive = IgniteRunner.isFoldWatchAlive(appCtx);
                updateTileUi(Tile.STATE_ACTIVE, alive ? "동기화 중" : "Wi-Fi 대기");
            }
        }, "fold-sync-tile-check").start();
    }

    @Override
    public void onClick() {
        super.onClick();
        if (!BUSY.compareAndSet(false, true)) return;
        final Context appCtx = getApplicationContext();
        final boolean wasPaused = IgniteRunner.isPaused(appCtx);
        updateTileUi(wasPaused ? Tile.STATE_ACTIVE : Tile.STATE_INACTIVE,
                wasPaused ? "켜는 중..." : "끄는 중...");

        new Thread(() -> {
            try {
                if (!wasPaused) {
                    boolean ok = IgniteRunner.pauseAndDisableDebugging(appCtx);
                    updateTileUi(Tile.STATE_INACTIVE, ok ? "디버깅 꺼짐" : "일부 끄기 실패");
                } else {
                    IgniteRunner.Result res = IgniteRunner.resumeAndIgnite(appCtx);
                    boolean alive = IgniteRunner.isFoldWatchAlive(appCtx);
                    String sub = alive ? "동기화 중"
                            : (res == IgniteRunner.Result.UNTRUSTED_WIFI ? "신뢰 Wi-Fi 필요" : "Wi-Fi 대기");
                    updateTileUi(Tile.STATE_ACTIVE, sub);
                }
            } catch (Throwable t) {
                Log.e(TAG, "tile toggle error", t);
                boolean pausedNow = IgniteRunner.isPaused(appCtx);
                updateTileUi(pausedNow ? Tile.STATE_INACTIVE : Tile.STATE_ACTIVE,
                        pausedNow ? "디버깅 꺼짐" : "오류");
            } finally {
                BUSY.set(false);
            }
        }, "fold-sync-tile-toggle").start();
    }
}
