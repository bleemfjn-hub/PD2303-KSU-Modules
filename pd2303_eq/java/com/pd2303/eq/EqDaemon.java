package com.pd2303.eq;

import android.media.audiofx.DynamicsProcessing;
import android.media.audiofx.Equalizer;
import android.media.audiofx.LoudnessEnhancer;
import java.io.BufferedReader;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStreamReader;
import java.io.OutputStreamWriter;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.nio.file.FileSystems;
import java.nio.file.StandardWatchEventKinds;
import java.nio.file.WatchEvent;
import java.nio.file.WatchKey;
import java.nio.file.WatchService;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;
import java.util.concurrent.TimeUnit;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * PD2303 (vivo X Fold3) Speaker EQ Daemon v1.5.2
 *
 * Preserves 100% of original measured X Fold3 acoustic parameters (10-band EQ,
 * 3-band MBC, -0.8dB Limiter, ISO 226 dynamic loudness morph, scene & posture bias)
 * while fixing:
 *  1. Soft-reboot stale Binder/AttributionSource infinite loop (exponential backoff + exit on audioserver/system_server reset)
 *  2. Dual-screen (DSI-1/2 dpms + panel0/1-backlight) & playback activity gating (zero dumpsys forks when idle/screen-off)
 *  3. Call/VoIP speakerphone auto-bypass (MODE_IN_CALL / MODE_IN_COMMUNICATION / MODE_RINGTONE)
 *  4. Accurate effect_active reporting (never reports active when engine is in Error state)
 */
public class EqDaemon {
    private static final String VERSION = "v1.5.2";
    private static final String DATA_DIR = "/data/adb/pd2303_eq";
    private static final String CONF_PATH = "/data/adb/pd2303_eq/eq.conf";
    private static final String LOG_PATH = "/data/adb/pd2303_eq/logs/daemon.log";
    private static final String STATE_PATH = "/data/adb/pd2303_eq/run/state.kv";
    private static final String STATE_TMP_PATH = "/data/adb/pd2303_eq/run/state.kv.tmp";
    private static final String SELF_HEAL_TS_PATH = "/data/adb/pd2303_eq/run/self_heal.ts";
    private static final String CTL_SCRIPT_PATH = "/data/adb/modules/pd2303_eq/scripts/ctl.sh";
    private static final long MAX_LOG_BYTES = 131072L;

    private static final int STREAM_VOICE_CALL = 0;
    private static final int STREAM_RING = 2;
    private static final int STREAM_MUSIC = 3;
    private static final int DEVICE_OUT_EARPIECE = 1;
    private static final int DEVICE_OUT_SPEAKER = 2;
    private static final int EXTERNAL_MASK = 738623484;

    // 100% preserved X Fold3 measured acoustic constants
    private static final float[] EQ_CUTOFFS = {
        45.0f, 90.0f, 180.0f, 350.0f, 700.0f, 1400.0f, 2800.0f, 5600.0f, 11200.0f, 20000.0f
    };
    private static final float[] MBC_CUTOFFS = {350.0f, 3500.0f, 20000.0f};
    private static final float[] LOW_VOL_MORPH = {
        0.0f, 0.0f, 1.0f, 1.5f, 0.5f, 0.0f, 0.8f, 1.2f, 0.8f, 0.3f
    };
    private static final float[] SCENE_VOCAL_BIAS = {
        -0.5f, -0.5f, -0.8f, -0.5f, 0.0f, 0.8f, 1.2f, 1.5f, 0.5f, 0.0f
    };
    private static final float[] SCENE_CINEMA_BIAS = {
        0.0f, 0.0f, 1.2f, 1.5f, 0.8f, 0.0f, 0.0f, 0.5f, 1.0f, 0.8f
    };
    private static final float[] POSTURE_UNFOLDED_PORT_BIAS = {
        0.0f, 0.0f, 0.0f, 0.5f, 0.3f, 0.0f, 0.0f, -0.5f, -0.5f, 0.0f
    };
    private static final float[] POSTURE_UNFOLDED_LAND_BIAS = {
        0.0f, 0.0f, 0.3f, 0.3f, 0.0f, 0.0f, 0.5f, 0.8f, 0.5f, 0.3f
    };

    // Dual-screen sysfs nodes verified on PD2303
    private static final String[] DPMS_NODES = {
        "/sys/class/drm/card0-DSI-1/dpms",
        "/sys/class/drm/card0-DSI-2/dpms"
    };
    private static final String[] BACKLIGHT_NODES = {
        "/sys/class/backlight/panel0-backlight/brightness",
        "/sys/class/backlight/panel1-backlight/brightness"
    };

    private static final Pattern PKG_PATTERN = Pattern.compile("([a-zA-Z0-9_]+(?:\\.[a-zA-Z0-9_]+)+)/");
    private static final Pattern MS_PKG_PATTERN = Pattern.compile("package=([a-zA-Z0-9_]+(?:\\.[a-zA-Z0-9_]+)+)");
    private static final Pattern ROT_PATTERN = Pattern.compile("mDisplayRotation=ROTATION_(0|90|180|270)");
    private static final Pattern DEV_NAME_PATTERN = Pattern.compile("name='([^']+)'");

    private static volatile boolean running = true;
    private static DynamicsProcessing dp = null;
    private static LoudnessEnhancer le = null;
    private static Equalizer eqFallback = null;
    private static String engineName = "None";
    private static String lastErr = "";
    private static boolean engineBroken = false;
    private static long lastReinitMs = 0L;
    private static int consecutiveInitFails = 0;

    // Config state (v1.5.0 defaults identical to calibrated v1.4.2)
    private static boolean cfgEnabled = true;
    private static boolean cfgAutoSpeaker = true;
    private static boolean cfgMbc = true;
    private static boolean cfgLimiter = true;
    private static boolean cfgNightMode = false;
    private static boolean cfgDynLoudness = true;
    private static boolean cfgSceneAuto = true;
    private static boolean cfgPostureAuto = true;
    private static boolean cfgLoudnessEnh = false;
    private static int cfgLoudnessMb = 100;
    private static float cfgInputGain = 1.0f;
    private static float[] cfgBands = {-6.0f, -3.5f, 2.0f, 4.0f, 3.0f, -0.5f, 0.0f, 1.5f, 2.5f, 2.0f};

    // Runtime state
    private static int volIdx = -1;
    private static int volMax = 150;
    private static String curScene = "default";
    private static String curSceneSrc = "none";
    private static String curAppPkg = "";
    private static String curPosture = "folded";
    private static int curRot = 0;
    private static boolean curScreenOn = true;
    private static boolean curPlaying = false;
    private static String curPowerMode = "active";

    private static long lastPollCtxMs = 0L;
    private static float lastDynGain = -999.0f;
    private static float lastMorphFactor = -999.0f;
    private static int lastEffLoudnessMb = -999;
    private static float lastBassScale = -1.0f;
    private static boolean perChannelGainSupported = true;
    private static boolean loggedPerChFallback = false;
    private static int logCounter = 0;

    // Reflection handles for AudioSystem
    private static Method mGetDevicesForStream = null;
    private static Method mGetStreamVolumeIndex = null;
    private static Method mIsStreamActive = null;
    private static Method mGetPhoneState = null;

    public static void main(String[] args) {
        Runtime.getRuntime().addShutdownHook(new Thread(() -> {
            running = false;
            releaseEffects();
            log("EqDaemon " + VERSION + " shutdown complete");
        }));

        log("EqDaemon " + VERSION + " starting (pid=" + getPid() + ")");
        initAudioSystemReflect();
        detectVolMax();
        loadConfig();
        initEngine();

        String lastRoute = detectRoute();
        pollVolume();
        curScreenOn = isScreenOn();
        curPlaying = isMusicStreamActive();
        boolean lastActive = shouldBeActive(lastRoute);
        curPowerMode = computePowerMode(lastActive, curScreenOn, curPlaying);

        if (lastActive && (curPlaying || curScreenOn)) {
            if (cfgSceneAuto) {
                pollScene();
            }
            if (cfgPostureAuto) {
                pollPosture();
            }
        }
        applyParameters(lastActive);
        writeState(lastRoute, lastActive);

        long lastConfMtime = getFileMtime(CONF_PATH);
        WatchService watchService = null;
        try {
            watchService = FileSystems.getDefault().newWatchService();
            new File(DATA_DIR).toPath().register(
                watchService,
                StandardWatchEventKinds.ENTRY_CREATE,
                StandardWatchEventKinds.ENTRY_MODIFY,
                StandardWatchEventKinds.ENTRY_DELETE
            );
        } catch (Throwable th) {
            log("WatchService unavailable, falling back to polling: " + th.getMessage());
            watchService = null;
        }

        while (running) {
            long waitMs = getLoopIntervalMs(curPowerMode);
            boolean confChanged = false;

            if (watchService != null) {
                try {
                    WatchKey key = watchService.poll(waitMs, TimeUnit.MILLISECONDS);
                    if (key != null) {
                        for (WatchEvent<?> ev : key.pollEvents()) {
                            Object ctx = ev.context();
                            if (ctx != null && ctx.toString().endsWith("eq.conf")) {
                                confChanged = true;
                            }
                        }
                        key.reset();
                    }
                } catch (InterruptedException ignored) {
                    if (!running) {
                        break;
                    }
                } catch (Throwable ignored) {
                    sleepQuiet(waitMs);
                }
            } else {
                sleepQuiet(waitMs);
            }

            long curMtime = getFileMtime(CONF_PATH);
            if (curMtime != lastConfMtime) {
                confChanged = true;
                lastConfMtime = curMtime;
            }
            if (confChanged) {
                loadConfig();
                lastPollCtxMs = 0L;
            }

            // Engine health check with exponential backoff (prevents 2s log/CPU spin)
            boolean healthy = !engineBroken && isEngineHealthy();
            if (!healthy) {
                long now = System.currentTimeMillis();
                long backoffMs = getReinitBackoffMs(consecutiveInitFails);
                if (now - lastReinitMs >= backoffMs) {
                    lastReinitMs = now;
                    log("AudioEffect unhealthy (fails=" + consecutiveInitFails + ", backoff=" + backoffMs + "ms), reinitializing engine...");
                    initEngine();
                    if (isEngineHealthy()) {
                        consecutiveInitFails = 0;
                        confChanged = true;
                    } else {
                        consecutiveInitFails++;
                        writeState(lastRoute, false);
                        if (consecutiveInitFails >= 3 && isStaleContextError(lastErr) && triggerSelfRestart()) {
                            running = false;
                            break;
                        }
                    }
                }
            } else if (consecutiveInitFails > 0) {
                consecutiveInitFails = 0;
            }

            String curRoute = detectRoute();
            boolean curActive = shouldBeActive(curRoute);
            boolean routeChanged = !curRoute.equals(lastRoute) || (curActive != lastActive);
            if (routeChanged) {
                log("Route changed: " + lastRoute + " -> " + curRoute + " (effect_active=" + curActive + ")");
                lastRoute = curRoute;
                lastActive = curActive;
            }

            boolean screenOn = isScreenOn();
            boolean playing = isMusicStreamActive();
            String nextPowerMode = computePowerMode(curActive, screenOn, playing);
            boolean powerChanged = !nextPowerMode.equals(curPowerMode) || (screenOn != curScreenOn) || (playing != curPlaying);
            curScreenOn = screenOn;
            curPlaying = playing;
            curPowerMode = nextPowerMode;

            boolean ctxChanged = false;
            if (!cfgSceneAuto && (!"default".equals(curScene) || !"none".equals(curSceneSrc))) {
                curScene = "default";
                curSceneSrc = "none";
                curAppPkg = "";
                ctxChanged = true;
            }
            if (!cfgPostureAuto && (!"folded".equals(curPosture) || curRot != 0)) {
                curPosture = "folded";
                curRot = 0;
                ctxChanged = true;
            }

            // Only fork dumpsys for scene/posture when speaker EQ is active AND audio is actually playing (or config/route just changed while screen is on)
            boolean allowCtxPoll = curActive && (cfgSceneAuto || cfgPostureAuto) && (curPlaying || (curScreenOn && (confChanged || routeChanged)));
            if (allowCtxPoll) {
                long now = System.currentTimeMillis();
                if (now - lastPollCtxMs >= 3000L || routeChanged || confChanged) {
                    lastPollCtxMs = now;
                    if (cfgSceneAuto && pollScene()) {
                        log("Scene: " + curScene + " src=" + curSceneSrc + (curAppPkg.isEmpty() ? "" : " (" + curAppPkg + ")"));
                        ctxChanged = true;
                    }
                    if (cfgPostureAuto && pollPosture()) {
                        log("Posture: " + curPosture + " rot=" + curRot);
                        ctxChanged = true;
                    }
                }
            }

            boolean volChanged = pollVolume();
            boolean dynDelta = curActive && volChanged && isDynamicDeltaSignificant();

            if (confChanged || routeChanged || ctxChanged || dynDelta) {
                applyParameters(curActive);
                writeState(curRoute, curActive);
            } else if (volChanged || powerChanged) {
                writeState(curRoute, curActive);
            }
        }

        if (watchService != null) {
            try {
                watchService.close();
            } catch (Throwable ignored) {
            }
        }
        releaseEffects();
    }

    private static boolean isStaleContextError(String err) {
        if (err == null || err.isEmpty()) {
            return false;
        }
        return err.contains("AttributionSource") || err.contains("DeadObject") || err.contains("RemoteException");
    }

    private static boolean triggerSelfRestart() {
        long now = System.currentTimeMillis();
        File tsFile = new File(SELF_HEAL_TS_PATH);
        try {
            if (tsFile.isFile()) {
                String prev = readSysfsTrim(SELF_HEAL_TS_PATH);
                if (prev != null) {
                    long lastTs = Long.parseLong(prev);
                    if (now - lastTs < 300000L) {
                        return false;
                    }
                }
            }
            File parent = tsFile.getParentFile();
            if (parent != null && !parent.exists()) {
                parent.mkdirs();
            }
            try (OutputStreamWriter osw = new OutputStreamWriter(new FileOutputStream(tsFile, false), StandardCharsets.UTF_8)) {
                osw.write(String.valueOf(now) + "\n");
            }
            log("Stale Binder/AttributionSource detected 3 times, triggering automatic self-restart...");
            new ProcessBuilder("/system/bin/sh", "-c",
                "(sleep 2; /system/bin/sh " + CTL_SCRIPT_PATH + " restart) </dev/null >/dev/null 2>&1 &")
                .start();
            return true;
        } catch (Throwable th) {
            log("Self-restart trigger failed: " + th.getMessage());
            return false;
        }
    }

    private static long getReinitBackoffMs(int fails) {
        if (fails <= 0) return 2000L;
        if (fails == 1) return 4000L;
        if (fails == 2) return 8000L;
        if (fails == 3) return 15000L;
        if (fails == 4) return 30000L;
        return 60000L;
    }

    private static String computePowerMode(boolean active, boolean screenOn, boolean playing) {
        if (!active) {
            return screenOn ? "standby" : "sleep";
        }
        if (playing) {
            return "active";
        }
        return screenOn ? "idle" : "sleep";
    }

    private static long getLoopIntervalMs(String mode) {
        if ("active".equals(mode)) {
            return 450L;
        }
        if ("idle".equals(mode) || "standby".equals(mode)) {
            return 1500L;
        }
        return 5000L;
    }

    private static boolean isScreenOn() {
        boolean anyNodeFound = false;
        for (String path : DPMS_NODES) {
            String val = readSysfsTrim(path);
            if (val != null) {
                anyNodeFound = true;
                if ("On".equalsIgnoreCase(val)) {
                    return true;
                }
            }
        }
        for (String path : BACKLIGHT_NODES) {
            String val = readSysfsTrim(path);
            if (val != null) {
                anyNodeFound = true;
                try {
                    if (Integer.parseInt(val) > 0) {
                        return true;
                    }
                } catch (Throwable ignored) {
                }
            }
        }
        return !anyNodeFound;
    }

    private static String readSysfsTrim(String path) {
        File f = new File(path);
        if (!f.canRead()) {
            return null;
        }
        try (BufferedReader br = new BufferedReader(new InputStreamReader(new FileInputStream(f), StandardCharsets.UTF_8), 64)) {
            String line = br.readLine();
            return line == null ? null : line.trim();
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static boolean shouldBeActive(String route) {
        if (!cfgEnabled) {
            return false;
        }
        if ("call".equals(route)) {
            return false;
        }
        if (cfgAutoSpeaker && "external".equals(route)) {
            return false;
        }
        return true;
    }

    private static void initAudioSystemReflect() {
        try {
            Class<?> cls = Class.forName("android.media.AudioSystem");
            try {
                mGetDevicesForStream = cls.getMethod("getDevicesForStream", Integer.TYPE);
            } catch (Throwable th) {
                log("AudioSystem.getDevicesForStream unavailable: " + th.getMessage());
            }
            try {
                mGetStreamVolumeIndex = cls.getMethod("getStreamVolumeIndex", Integer.TYPE, Integer.TYPE);
            } catch (Throwable th) {
                log("AudioSystem.getStreamVolumeIndex unavailable: " + th.getMessage());
            }
            try {
                mIsStreamActive = cls.getMethod("isStreamActive", Integer.TYPE, Integer.TYPE);
            } catch (Throwable th) {
                log("AudioSystem.isStreamActive unavailable: " + th.getMessage());
            }
            try {
                mGetPhoneState = cls.getMethod("getPhoneState");
            } catch (Throwable ignored) {
                mGetPhoneState = null;
            }
        } catch (Throwable th) {
            log("AudioSystem class unavailable: " + th.getMessage());
        }
    }

    private static boolean isStreamActive(int stream) {
        if (mIsStreamActive == null) {
            return false;
        }
        try {
            Object res = mIsStreamActive.invoke(null, stream, 0);
            if (res instanceof Boolean) {
                return (Boolean) res;
            }
        } catch (Throwable ignored) {
        }
        return false;
    }

    private static boolean isMusicStreamActive() {
        if (mIsStreamActive == null) {
            return true;
        }
        return isStreamActive(STREAM_MUSIC);
    }

    private static boolean isInCallOrRing() {
        if (mGetPhoneState != null) {
            try {
                Object res = mGetPhoneState.invoke(null);
                if (res instanceof Integer) {
                    int mode = (Integer) res;
                    // 1 = MODE_RINGTONE, 2 = MODE_IN_CALL, 3 = MODE_IN_COMMUNICATION
                    if (mode == 1 || mode == 2 || mode == 3) {
                        return true;
                    }
                }
            } catch (Throwable ignored) {
            }
        }
        return isStreamActive(STREAM_VOICE_CALL) || isStreamActive(STREAM_RING);
    }

    private static void detectVolMax() {
        try {
            String val = (String) Class.forName("android.os.SystemProperties")
                .getMethod("get", String.class, String.class)
                .invoke(null, "persist.vivo.audio.feature.extended_volume_level.enable", "true");
            volMax = "true".equalsIgnoreCase(val) ? 150 : 15;
        } catch (Throwable ignored) {
            volMax = 150;
        }
    }

    private static boolean pollVolume() {
        if (mGetStreamVolumeIndex == null) {
            return false;
        }
        try {
            Object res = mGetStreamVolumeIndex.invoke(null, STREAM_MUSIC, DEVICE_OUT_SPEAKER);
            if (res instanceof Integer) {
                int v = (Integer) res;
                if (v >= 0) {
                    if (v > volMax) {
                        volMax = 150;
                    }
                    if (v != volIdx) {
                        volIdx = v;
                        return true;
                    }
                }
            }
        } catch (Throwable ignored) {
        }
        return false;
    }

    private static boolean pollScene() {
        String src;
        String pkg = readActiveMediaPackage();
        if (!pkg.isEmpty()) {
            src = "media";
        } else {
            pkg = readTopPackage();
            src = pkg.isEmpty() ? "none" : "fg";
        }
        String scene = classifyScene(pkg);
        boolean changed = !scene.equals(curScene) || !src.equals(curSceneSrc) || !pkg.equals(curAppPkg);
        curAppPkg = pkg;
        curSceneSrc = src;
        curScene = scene;
        return changed;
    }

    private static String readActiveMediaPackage() {
        Process proc = null;
        try {
            proc = new ProcessBuilder("/system/bin/sh", "-c", "timeout 1 dumpsys media_session 2>/dev/null")
                .redirectErrorStream(true).start();
            try (BufferedReader br = new BufferedReader(new InputStreamReader(proc.getInputStream(), StandardCharsets.UTF_8))) {
                String currentPkg = "";
                String line;
                while ((line = br.readLine()) != null) {
                    if (line.trim().startsWith("package=") || line.contains(" package=")) {
                        Matcher m = MS_PKG_PATTERN.matcher(line);
                        if (m.find()) {
                            currentPkg = m.group(1);
                        }
                    } else if (!currentPkg.isEmpty()) {
                        if (line.contains("state=PlaybackState {state=3") || line.contains("state=PLAYING")) {
                            return currentPkg;
                        }
                        if (line.contains("state=PlaybackState {state=") && !line.contains("state=3")) {
                            currentPkg = "";
                        }
                    }
                }
            }
            proc.waitFor(1200L, TimeUnit.MILLISECONDS);
        } catch (Throwable ignored) {
        } finally {
            if (proc != null) {
                try {
                    proc.destroyForcibly();
                } catch (Throwable ignored) {
                }
            }
        }
        return "";
    }

    private static String readTopPackage() {
        Process proc = null;
        try {
            proc = new ProcessBuilder("/system/bin/sh", "-c",
                "timeout 1 dumpsys activity activities 2>/dev/null | grep -m1 -E 'topResumedActivity=|mResumedActivity:'")
                .redirectErrorStream(true).start();
            try (BufferedReader br = new BufferedReader(new InputStreamReader(proc.getInputStream(), StandardCharsets.UTF_8))) {
                String line = br.readLine();
                if (line != null) {
                    Matcher m = PKG_PATTERN.matcher(line);
                    if (m.find()) {
                        return m.group(1);
                    }
                }
            }
            proc.waitFor(1200L, TimeUnit.MILLISECONDS);
        } catch (Throwable ignored) {
        } finally {
            if (proc != null) {
                try {
                    proc.destroyForcibly();
                } catch (Throwable ignored) {
                }
            }
        }
        return "";
    }

    private static boolean pollPosture() {
        boolean folded = true;
        int rot = 0;
        Process proc = null;
        try {
            proc = new ProcessBuilder("/system/bin/sh", "-c",
                "timeout 1 dumpsys device_state 2>/dev/null | grep -m1 'mCommittedState='; echo '---'; timeout 1 dumpsys window displays 2>/dev/null | grep -m1 'mDisplayRotation='")
                .redirectErrorStream(true).start();
            try (BufferedReader br = new BufferedReader(new InputStreamReader(proc.getInputStream(), StandardCharsets.UTF_8))) {
                boolean afterSep = false;
                String line;
                while ((line = br.readLine()) != null) {
                    if ("---".equals(line.trim())) {
                        afterSep = true;
                    } else if (!afterSep) {
                        Matcher m = DEV_NAME_PATTERN.matcher(line);
                        if (m.find()) {
                            String name = m.group(1).toUpperCase(Locale.US);
                            folded = name.contains("CLOSE") || name.contains("REAR");
                        } else if (line.contains("identifier=0")) {
                            folded = true;
                        } else if (line.contains("identifier=")) {
                            folded = false;
                        }
                    } else {
                        Matcher m2 = ROT_PATTERN.matcher(line);
                        if (m2.find()) {
                            rot = Integer.parseInt(m2.group(1));
                        }
                    }
                }
            }
            proc.waitFor(1200L, TimeUnit.MILLISECONDS);
        } catch (Throwable ignored) {
        } finally {
            if (proc != null) {
                try {
                    proc.destroyForcibly();
                } catch (Throwable ignored) {
                }
            }
        }
        String posture;
        if (folded) {
            posture = "folded";
        } else if (rot == 90 || rot == 270) {
            posture = "unfolded_land";
        } else {
            posture = "unfolded_port";
        }
        boolean changed = !posture.equals(curPosture) || rot != curRot;
        curPosture = posture;
        curRot = rot;
        return changed;
    }

    private static String classifyScene(String pkg) {
        if (pkg == null || pkg.isEmpty()) {
            return "default";
        }
        String lower = pkg.toLowerCase(Locale.US);
        if (lower.contains("cloudmusic") || lower.contains("qqmusic") || lower.contains("kugou")
            || lower.contains("spotify") || lower.contains("apple.android.music")
            || lower.contains("luna.music") || lower.contains("mobilemusic") || lower.contains("kuwo")) {
            return "music";
        }
        if (lower.contains("netflix") || lower.contains("disney") || lower.contains("videolan.vlc")
            || lower.contains("mxtech") || lower.contains("videoplayer") || lower.contains("qqlive")
            || lower.contains("qiyi") || lower.contains("youku") || lower.contains("mgtv")) {
            return "cinema";
        }
        if (lower.contains("danmaku.bili") || lower.contains("ugc.aweme") || lower.contains("smile.gifmaker")
            || lower.contains("kuaishou") || lower.contains("ximalaya") || lower.contains("youtube")
            || lower.contains("twitch") || lower.contains("zhihu") || lower.contains("xiaohongshu")
            || lower.contains("xingin.xhs") || lower.contains("dragon.read") || lower.contains("article.news")
            || lower.contains("tencent.mm") || lower.contains("podcast")) {
            return "vocal";
        }
        return "default";
    }

    private static float getVolPct() {
        if (volIdx < 0 || volMax <= 0) {
            return 0.5f;
        }
        return clamp((float) volIdx / (float) volMax, 0.0f, 1.0f);
    }

    private static float computeDynGainDb() {
        if (!cfgDynLoudness || volIdx < 0) {
            return 0.0f;
        }
        float volPct = getVolPct();
        if (volPct <= 0.35f) {
            return 2.5f;
        }
        if (volPct >= 0.78f) {
            return 0.0f;
        }
        return (float) ((Math.cos((((double) volPct - 0.35d) / 0.43d) * Math.PI) + 1.0d) * 1.25d);
    }

    private static float computeMorphFactor() {
        if (!cfgDynLoudness || volIdx < 0) {
            return 0.0f;
        }
        float volPct = getVolPct();
        if (volPct <= 0.35f) {
            return 1.0f;
        }
        if (volPct >= 0.78f) {
            return 0.0f;
        }
        return (float) ((Math.cos((((double) volPct - 0.35d) / 0.43d) * Math.PI) + 1.0d) * 0.5d);
    }

    private static int computeEffLoudnessMb() {
        if (!cfgLoudnessEnh) {
            return 0;
        }
        int baseMb = (int) clamp(cfgLoudnessMb, 0.0f, 600.0f);
        if (!cfgDynLoudness || volIdx < 0) {
            return baseMb;
        }
        float volPct = getVolPct();
        int boosted = Math.min(600, baseMb + 150);
        if (volPct <= 0.35f) {
            return boosted;
        }
        if (volPct >= 0.85f) {
            return 0;
        }
        return (int) Math.round((double) boosted * 0.5d * (Math.cos((((double) volPct - 0.35d) / 0.5d) * Math.PI) + 1.0d));
    }

    private static float computeBassScale() {
        if (!cfgDynLoudness || volIdx < 0) {
            return 1.0f;
        }
        float volPct = getVolPct();
        if (volPct <= 0.78f) {
            return 1.0f;
        }
        return 1.0f - (clamp((volPct - 0.78f) / 0.22f, 0.0f, 1.0f) * 0.4f);
    }

    private static boolean isDynamicDeltaSignificant() {
        return Math.abs(computeDynGainDb() - lastDynGain) >= 0.15f
            || Math.abs(computeMorphFactor() - lastMorphFactor) >= 0.08f
            || Math.abs(computeEffLoudnessMb() - lastEffLoudnessMb) >= 20
            || Math.abs(computeBassScale() - lastBassScale) >= 0.05f;
    }

    private static String detectRoute() {
        if (isInCallOrRing()) {
            return "call";
        }
        if (mGetDevicesForStream == null) {
            return "unknown";
        }
        try {
            Object res = mGetDevicesForStream.invoke(null, STREAM_MUSIC);
            int mask = (res instanceof Integer) ? (Integer) res : 0;
            if ((mask & EXTERNAL_MASK) != 0) {
                return "external";
            }
            if ((mask & DEVICE_OUT_EARPIECE) != 0 && (mask & DEVICE_OUT_SPEAKER) == 0) {
                return "call";
            }
            if ((mask & DEVICE_OUT_SPEAKER) != 0) {
                return "speaker";
            }
        } catch (Throwable ignored) {
        }
        return "unknown";
    }

    private static void initEngine() {
        releaseEffects();
        lastErr = "";
        engineBroken = false;
        perChannelGainSupported = true;
        loggedPerChFallback = false;
        lastDynGain = -999.0f;
        lastMorphFactor = -999.0f;
        lastEffLoudnessMb = -999;
        lastBassScale = -1.0f;

        try {
            DynamicsProcessing.Config cfg = new DynamicsProcessing.Config.Builder(
                0, 2, true, 10, true, 3, false, 0, true
            ).build();
            dp = new DynamicsProcessing(100, 0, cfg);
            engineName = "DynamicsProcessing";
            log("Initialized DynamicsProcessing on global Session 0 successfully");
        } catch (Throwable th) {
            lastErr = "DP:" + th.getClass().getSimpleName() + ":" + th.getMessage();
            log("DynamicsProcessing init failed (" + lastErr + "), trying Equalizer fallback...");
            dp = null;
            try {
                eqFallback = new Equalizer(100, 0);
                engineName = "Equalizer";
                lastErr = "";
                log("Initialized fallback Equalizer on global Session 0 (bands=" + eqFallback.getNumberOfBands() + ")");
            } catch (Throwable th2) {
                engineName = "Error";
                lastErr = "EQ:" + th2.getClass().getSimpleName() + ":" + th2.getMessage();
                log("Fallback Equalizer init also failed: " + lastErr);
                eqFallback = null;
            }
        }

        try {
            le = new LoudnessEnhancer(0);
            log("Initialized LoudnessEnhancer on global Session 0 successfully");
        } catch (Throwable th3) {
            le = null;
            log("LoudnessEnhancer unavailable: " + th3.getMessage());
        }
    }

    private static boolean isEngineHealthy() {
        try {
            if (dp != null) {
                dp.getEnabled();
                return true;
            }
            if (eqFallback != null) {
                eqFallback.getEnabled();
                return true;
            }
            return false;
        } catch (Throwable ignored) {
            return false;
        }
    }

    private static void applyParameters(boolean active) {
        float dynGainDb = active ? computeDynGainDb() : 0.0f;
        float morphFactor = active ? computeMorphFactor() : 0.0f;
        int effLoudnessMb = active ? computeEffLoudnessMb() : 0;
        float bassScale = active ? computeBassScale() : 1.0f;

        float leFallbackGain = (le == null && active && cfgLoudnessEnh) ? (effLoudnessMb / 100.0f) * 0.65f : 0.0f;
        float totalInputGain = clamp(cfgInputGain + dynGainDb + leFallbackGain, -12.0f, 12.0f);

        float[] sceneBias = null;
        if (active && cfgSceneAuto) {
            if ("vocal".equals(curScene)) {
                sceneBias = SCENE_VOCAL_BIAS;
            } else if ("cinema".equals(curScene)) {
                sceneBias = SCENE_CINEMA_BIAS;
            }
        }

        float[] postureBias = null;
        float ch0Offset = 0.0f;
        float ch1Offset = 0.0f;
        if (active && cfgPostureAuto) {
            if ("unfolded_port".equals(curPosture)) {
                postureBias = POSTURE_UNFOLDED_PORT_BIAS;
                ch0Offset = -0.4f;
                ch1Offset = 0.4f;
            } else if ("unfolded_land".equals(curPosture)) {
                postureBias = POSTURE_UNFOLDED_LAND_BIAS;
            }
        }

        if (dp != null) {
            try {
                if (!active) {
                    dp.setEnabled(false);
                } else {
                    if (perChannelGainSupported && (ch0Offset != 0.0f || ch1Offset != 0.0f)) {
                        try {
                            dp.setInputGainbyChannel(0, clamp(totalInputGain + ch0Offset, -12.0f, 12.0f));
                            dp.setInputGainbyChannel(1, clamp(totalInputGain + ch1Offset, -12.0f, 12.0f));
                        } catch (Throwable th) {
                            perChannelGainSupported = false;
                            if (!loggedPerChFallback) {
                                loggedPerChFallback = true;
                                log("Per-channel inputGain unsupported, using symmetric fallback: " + th.getMessage());
                            }
                            dp.setInputGainAllChannelsTo(totalInputGain);
                        }
                    } else {
                        dp.setInputGainAllChannelsTo(totalInputGain);
                    }

                    DynamicsProcessing.Eq eq = new DynamicsProcessing.Eq(true, true, 10);
                    for (int i = 0; i < 10; i++) {
                        float gain = cfgBands[i] + (LOW_VOL_MORPH[i] * morphFactor);
                        if (sceneBias != null) {
                            gain += sceneBias[i];
                        }
                        if (postureBias != null) {
                            gain += postureBias[i];
                        }
                        if ((i == 2 || i == 3) && gain > 0.0f) {
                            gain *= bassScale;
                        }
                        gain = softCapHighFreq(i, cfgBands[i], gain);
                        eq.setBand(i, new DynamicsProcessing.EqBand(true, EQ_CUTOFFS[i], clamp(gain, -12.0f, 12.0f)));
                    }
                    dp.setPreEqAllChannelsTo(eq);

                    boolean effMbc = cfgMbc || cfgNightMode;
                    boolean effLim = cfgLimiter || cfgNightMode;
                    DynamicsProcessing.Mbc mbc = new DynamicsProcessing.Mbc(true, effMbc, 3);
                    if (cfgNightMode) {
                        // Night DRC: strong peak taming + low-volume dialogue lift (350-3500Hz)
                        mbc.setBand(0, new DynamicsProcessing.MbcBand(effMbc, MBC_CUTOFFS[0], 6.0f, 120.0f, 3.2f, -28.0f, 8.0f, -90.0f, 1.0f, 0.0f, 1.5f));
                        mbc.setBand(1, new DynamicsProcessing.MbcBand(effMbc, MBC_CUTOFFS[1], 5.0f, 100.0f, 2.8f, -30.0f, 10.0f, -90.0f, 1.0f, 1.5f, 3.2f));
                        mbc.setBand(2, new DynamicsProcessing.MbcBand(effMbc, MBC_CUTOFFS[2], 3.0f, 80.0f, 3.0f, -26.0f, 8.0f, -90.0f, 1.0f, 0.0f, 1.6f));
                    } else {
                        mbc.setBand(0, new DynamicsProcessing.MbcBand(effMbc, MBC_CUTOFFS[0], 10.0f, 100.0f, 1.7f, -24.0f, 6.0f, -90.0f, 1.0f, 0.0f, 1.0f));
                        mbc.setBand(1, new DynamicsProcessing.MbcBand(effMbc, MBC_CUTOFFS[1], 8.0f, 85.0f, 1.5f, -22.0f, 8.0f, -90.0f, 1.0f, 0.0f, 1.2f));
                        mbc.setBand(2, new DynamicsProcessing.MbcBand(effMbc, MBC_CUTOFFS[2], 5.0f, 70.0f, 1.7f, -20.0f, 6.0f, -90.0f, 1.0f, 0.0f, 0.8f));
                    }
                    dp.setMbcAllChannelsTo(mbc);

                    float limThresh = cfgNightMode ? -1.5f : -0.8f;
                    float limRel = cfgNightMode ? 100.0f : 80.0f;
                    dp.setLimiterAllChannelsTo(new DynamicsProcessing.Limiter(true, effLim, 0, 1.0f, limRel, 10.0f, limThresh, 0.0f));
                    dp.setEnabled(true);
                }
                lastDynGain = dynGainDb;
                lastMorphFactor = morphFactor;
                lastBassScale = bassScale;
                lastErr = "";
            } catch (Throwable th) {
                lastErr = "APPLY:" + th.getMessage();
                log("Failed applying DynamicsProcessing params (will auto-recover): " + th.getMessage());
                engineBroken = true;
            }
        } else if (eqFallback != null) {
            try {
                if (!active) {
                    eqFallback.setEnabled(false);
                } else {
                    short numBands = eqFallback.getNumberOfBands();
                    short[] range = eqFallback.getBandLevelRange();
                    for (short b = 0; b < numBands; b++) {
                        int idx = Math.min(9, (b * 10) / Math.max(1, (int) numBands));
                        float gain = cfgBands[idx] + (LOW_VOL_MORPH[idx] * morphFactor);
                        if (sceneBias != null) {
                            gain += sceneBias[idx];
                        }
                        if (postureBias != null) {
                            gain += postureBias[idx];
                        }
                        gain = softCapHighFreq(idx, cfgBands[idx], gain);
                        eqFallback.setBandLevel(b, (short) clamp(gain * 100.0f, range[0], range[1]));
                    }
                    eqFallback.setEnabled(true);
                }
                lastErr = "";
            } catch (Throwable th) {
                lastErr = "APPLY_EQ:" + th.getMessage();
                log("Failed applying Equalizer params: " + th.getMessage());
                engineBroken = true;
            }
        }

        if (le != null) {
            try {
                if (active && cfgLoudnessEnh && effLoudnessMb > 0) {
                    le.setTargetGain(effLoudnessMb);
                    le.setEnabled(true);
                } else {
                    le.setTargetGain(0);
                    le.setEnabled(false);
                }
                lastEffLoudnessMb = effLoudnessMb;
            } catch (Throwable th) {
                log("LoudnessEnhancer apply failed (will recover): " + th.getMessage());
                engineBroken = true;
            }
        } else {
            lastEffLoudnessMb = 0;
        }
    }

    private static void releaseEffects() {
        if (le != null) {
            try { le.setEnabled(false); } catch (Throwable ignored) {}
            try { le.release(); } catch (Throwable ignored) {}
            le = null;
        }
        if (dp != null) {
            try { dp.setEnabled(false); } catch (Throwable ignored) {}
            try { dp.release(); } catch (Throwable ignored) {}
            dp = null;
        }
        if (eqFallback != null) {
            try { eqFallback.setEnabled(false); } catch (Throwable ignored) {}
            try { eqFallback.release(); } catch (Throwable ignored) {}
            eqFallback = null;
        }
    }

    private static void loadConfig() {
        File f = new File(CONF_PATH);
        if (!f.isFile()) {
            return;
        }
        try (BufferedReader br = new BufferedReader(new InputStreamReader(new FileInputStream(f), StandardCharsets.UTF_8))) {
            String line;
            while ((line = br.readLine()) != null) {
                String trimmed = line.trim();
                if (trimmed.isEmpty() || trimmed.startsWith("#")) {
                    continue;
                }
                int eqIdx = trimmed.indexOf('=');
                if (eqIdx <= 0) {
                    continue;
                }
                String k = trimmed.substring(0, eqIdx).trim();
                String v = trimmed.substring(eqIdx + 1).trim();
                if (v.length() >= 2 && ((v.startsWith("'") && v.endsWith("'")) || (v.startsWith("\"") && v.endsWith("\"")))) {
                    v = v.substring(1, v.length() - 1);
                }
                switch (k) {
                    case "ENABLED": cfgEnabled = "1".equals(v); break;
                    case "AUTO_SPEAKER": cfgAutoSpeaker = "1".equals(v); break;
                    case "MBC_ENABLED": cfgMbc = "1".equals(v); break;
                    case "LIMITER_ENABLED": cfgLimiter = "1".equals(v); break;
                    case "NIGHT_MODE": cfgNightMode = "1".equals(v); break;
                    case "DYN_LOUDNESS": cfgDynLoudness = "1".equals(v); break;
                    case "SCENE_AUTO": cfgSceneAuto = "1".equals(v); break;
                    case "POSTURE_AUTO": cfgPostureAuto = "1".equals(v); break;
                    case "LOUDNESS_ENH": cfgLoudnessEnh = "1".equals(v); break;
                    case "LOUDNESS_MB": cfgLoudnessMb = (int) clamp(parseFloat(v, 100.0f), 0.0f, 600.0f); break;
                    case "INPUT_GAIN": cfgInputGain = clamp(parseFloat(v, 1.0f), -6.0f, 10.0f); break;
                    case "BANDS":
                        String[] parts = v.split(",");
                        if (parts.length == 10) {
                            float[] arr = new float[10];
                            for (int i = 0; i < 10; i++) {
                                arr[i] = clamp(parseFloat(parts[i], 0.0f), -12.0f, 12.0f);
                            }
                            cfgBands = arr;
                        }
                        break;
                    default:
                        break;
                }
            }
        } catch (Throwable th) {
            log("Error reading eq.conf: " + th.getMessage());
        }
    }

    private static void writeState(String route, boolean active) {
        try {
            File tmp = new File(STATE_TMP_PATH);
            File dst = new File(STATE_PATH);
            File parent = dst.getParentFile();
            if (parent != null && !parent.exists()) {
                parent.mkdirs();
            }
            boolean realActive = active && !engineBroken && isEngineHealthy() && !"Error".equals(engineName);
            float dynGain = realActive ? computeDynGainDb() : 0.0f;
            float morph = realActive ? computeMorphFactor() : 0.0f;
            int effLmb = realActive ? computeEffLoudnessMb() : 0;

            StringBuilder sb = new StringBuilder(256);
            sb.append("engine=").append(engineName)
              .append("\nroute=").append(route)
              .append("\neffect_active=").append(realActive ? "1" : "0")
              .append("\nvol_idx=").append(volIdx)
              .append("\nvol_max=").append(volMax)
              .append("\ndyn_gain=").append(String.format(Locale.US, "%.1f", dynGain))
              .append("\nmorph=").append(String.format(Locale.US, "%.2f", morph))
              .append("\neff_loudness_mb=").append(effLmb)
              .append("\nle_ready=").append(le != null ? "1" : "0")
              .append("\nscene=").append(curScene)
              .append("\nscene_src=").append(curSceneSrc)
              .append("\napp_pkg=").append(curAppPkg)
              .append("\nposture=").append(curPosture)
              .append("\nrot=").append(curRot)
              .append("\nscreen_on=").append(curScreenOn ? "1" : "0")
              .append("\nplaying=").append(curPlaying ? "1" : "0")
              .append("\npower_mode=").append(curPowerMode)
              .append("\nerr=").append(lastErr.replace('\n', ' '))
              .append('\n');

            try (OutputStreamWriter osw = new OutputStreamWriter(new FileOutputStream(tmp), StandardCharsets.UTF_8)) {
                osw.write(sb.toString());
            }
            tmp.renameTo(dst);
        } catch (Throwable ignored) {
        }
    }

    private static void log(String msg) {
        try {
            File file = new File(LOG_PATH);
            File parent = file.getParentFile();
            if (parent != null && !parent.exists()) {
                parent.mkdirs();
            }
            logCounter++;
            if (logCounter >= 25 && file.exists() && file.length() > MAX_LOG_BYTES) {
                logCounter = 0;
                trimLogFile(file);
            }
            String ts = new SimpleDateFormat("MM-dd HH:mm:ss", Locale.US).format(new Date());
            try (OutputStreamWriter osw = new OutputStreamWriter(new FileOutputStream(file, true), StandardCharsets.UTF_8)) {
                osw.write("[" + ts + "] " + msg + "\n");
            }
        } catch (Throwable ignored) {
        }
    }

    private static void trimLogFile(File file) {
        try {
            byte[] buf = new byte[12288];
            long len = file.length();
            if (len <= buf.length) {
                return;
            }
            try (FileInputStream fis = new FileInputStream(file)) {
                long skip = len - buf.length;
                while (skip > 0) {
                    long s = fis.skip(skip);
                    if (s <= 0) break;
                    skip -= s;
                }
                int n = fis.read(buf);
                if (n > 0) {
                    String content = new String(buf, 0, n, StandardCharsets.UTF_8);
                    int nl = content.indexOf('\n');
                    if (nl >= 0 && nl + 1 < content.length()) {
                        content = content.substring(nl + 1);
                    }
                    try (OutputStreamWriter osw = new OutputStreamWriter(new FileOutputStream(file, false), StandardCharsets.UTF_8)) {
                        osw.write(content);
                    }
                }
            }
        } catch (Throwable ignored) {
        }
    }

    private static long getFileMtime(String path) {
        try {
            return new File(path).lastModified();
        } catch (Throwable ignored) {
            return 0L;
        }
    }

    private static String getPid() {
        try {
            return new File("/proc/self").getCanonicalFile().getName();
        } catch (Throwable ignored) {
            return "?";
        }
    }

    private static float parseFloat(String s, float def) {
        try {
            return Float.parseFloat(s.trim());
        } catch (Throwable ignored) {
            return def;
        }
    }

    private static float softCapHighFreq(int bandIdx, float baseGain, float stackedGain) {
        if (bandIdx >= 6 && stackedGain > 4.5f) {
            float capped = Math.min(5.5f, 4.5f + ((stackedGain - 4.5f) * 0.35f));
            return Math.max(baseGain, capped);
        }
        return stackedGain;
    }

    private static float clamp(float v, float lo, float hi) {
        return Math.max(lo, Math.min(hi, v));
    }

    private static void sleepQuiet(long ms) {
        try {
            Thread.sleep(ms);
        } catch (InterruptedException ignored) {
        }
    }
}
