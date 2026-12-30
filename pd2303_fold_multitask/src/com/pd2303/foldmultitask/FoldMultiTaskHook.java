package com.pd2303.foldmultitask;

import android.app.KeyguardManager;
import android.content.BroadcastReceiver;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.res.Configuration;
import android.content.res.Resources;
import android.database.ContentObserver;
import android.graphics.Point;
import android.graphics.Rect;
import android.provider.Settings;
import android.util.SparseArray;

import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.List;

import de.robv.android.xposed.IXposedHookLoadPackage;
import de.robv.android.xposed.XC_MethodHook;
import de.robv.android.xposed.XposedBridge;
import de.robv.android.xposed.XposedHelpers;
import de.robv.android.xposed.callbacks.XC_LoadPackage;

/**
 * PD2303 (vivo X Fold3) Fold MultiTask Enabler v1.5.0.
 * Scope: android, com.android.systemui, com.bbk.launcher2
 */
public final class FoldMultiTaskHook implements IXposedHookLoadPackage {

    private static final String TAG = "PD2303FoldMT: ";
    private static final String CLS_COORD = "com.android.wm.shell.vivomultitask.VivoMultiTaskCoordinator";
    private static final String CLS_HELPER = "com.android.wm.shell.vivomultitask.utils.VivoMultiTaskHelper";
    private static final String CLS_UI_UTIL = "com.android.wm.shell.vivomultitask.vivomultitaskui.VivoMultiTaskUiUtil";
    private static final String CLS_UI_MGR = "com.android.wm.shell.vivomultitask.VivoMultiTaskUiManager";
    private static final String CLS_LOC_MGR = "com.android.wm.shell.vivomultitask.vivomultitaskui.VivoMultiTaskLocationManager";
    private static final String CLS_RECENT_CTRL = "com.android.wm.shell.recents.RecentTasksController";
    private static final String CLS_GESTURE_HELPER = "com.android.wm.shell.vivomultitask.VivoMultiTaskGestureHelper";
    private static final String CLS_RECENTS_VIEW = "com.vivo.recents.views.RecentsView";

    private static volatile boolean sRecentsViewHooked;
    private static final ThreadLocal<Integer> sGestureFoldBypassDepth = new ThreadLocal<Integer>() {
        @Override
        protected Integer initialValue() {
            return 0;
        }
    };

    private static final long CAPTURE_TTL_MS = 4500L;
    private static final long CAPTURE_DEDUP_MS = 1800L;
    private static final long REBUILD_DELAY_MS = 280L;

    private static volatile Object sCoordinator;
    private static volatile ArrayList<Integer> sPendingTaskIds;
    private static volatile long sCaptureTimeMs;
    private static volatile boolean sConfigReceiverRegistered;
    private static volatile boolean sHotRelayEnabled = true;
    private static volatile boolean sOuterGestureEnabled = true;
    private static volatile boolean sTopBottomPortraitEnabled = false;
    private static volatile int sLeftScalePct = 100;
    private static volatile int sTopScalePct = 108;

    @Override
    public void handleLoadPackage(XC_LoadPackage.LoadPackageParam lpparam) {
        final String pkg = lpparam.packageName;
        if ("android".equals(pkg)) {
            hookSystemServer(lpparam.classLoader);
        } else if ("com.android.systemui".equals(pkg)) {
            hookSystemUI(lpparam.classLoader);
        } else if ("com.bbk.launcher2".equals(pkg)) {
            hookLauncher(lpparam.classLoader);
        }
    }

    private void hookSystemServer(ClassLoader cl) {
        try {
            XposedHelpers.findAndHookMethod(
                "com.android.server.wm.VivoMultiTaskManagerService",
                cl,
                "isSupportVivoMultiTask",
                new XC_MethodHook() {
                    @Override
                    protected void afterHookedMethod(MethodHookParam param) {
                        if (Boolean.TRUE.equals(param.getResult())) {
                            return;
                        }
                        try {
                            boolean xspace = XposedHelpers.getBooleanField(param.thisObject, "mInXspaceStatus");
                            boolean sps = XposedHelpers.getBooleanField(param.thisObject, "mInSuperPowerSaveMode");
                            boolean child = XposedHelpers.getBooleanField(param.thisObject, "mInChildrenMode");
                            if (!xspace && !sps && !child) {
                                param.setResult(Boolean.TRUE);
                            }
                        } catch (Throwable t) {
                            param.setResult(Boolean.TRUE);
                        }
                    }
                }
            );
            XposedBridge.log(TAG + "system_server VivoMultiTaskManagerService.isSupportVivoMultiTask hooked");
        } catch (Throwable t) {
            XposedBridge.log(TAG + "hookSystemServer err: " + t);
        }
    }

    private void hookSystemUI(final ClassLoader cl) {
        // 0. Hook VivoMultiTaskCoordinator constructors BEFORE body runs so sIsFold & isPhoneState()
        //    are already true when VivoMultiTaskLocationManager / UiModel initialize on outer screen!
        try {
            Class<?> coordClass = XposedHelpers.findClass(CLS_COORD, cl);
            XposedBridge.hookAllConstructors(coordClass, new XC_MethodHook() {
                @Override
                protected void beforeHookedMethod(MethodHookParam param) {
                    sCoordinator = param.thisObject;
                    boolean foldedNow = isNarrowScreenConfig(null);
                    syncHelperFoldState(cl, foldedNow);
                    try {
                        XposedHelpers.setBooleanField(param.thisObject, "mIsFolded", foldedNow);
                    } catch (Throwable ignored) {
                    }
                    try {
                        Configuration sysCfg = Resources.getSystem().getConfiguration();
                        if (sysCfg != null) {
                            Object winCfg = XposedHelpers.getObjectField(sysCfg, "windowConfiguration");
                            Rect bounds = winCfg != null ? (Rect) XposedHelpers.callMethod(winCfg, "getBounds") : null;
                            if (bounds != null && bounds.width() > 0 && bounds.height() > 0) {
                                Class<?> uiUtilCls = XposedHelpers.findClass(CLS_UI_UTIL, cl);
                                XposedHelpers.callStaticMethod(uiUtilCls, "setVivoMultiTaskBound", bounds);
                            }
                        }
                    } catch (Throwable ignored) {
                    }
                }

                @Override
                protected void afterHookedMethod(MethodHookParam param) {
                    sCoordinator = param.thisObject;
                    boolean foldedNow = isNarrowScreenConfig(null);
                    try {
                        XposedHelpers.setBooleanField(param.thisObject, "mIsFolded", foldedNow);
                    } catch (Throwable ignored) {
                    }
                    syncHelperFoldState(cl, foldedNow);
                    initSettingsAndObservers(cl, param.thisObject);
                    XposedBridge.log(TAG + "coordinator constructed, synced folded=" + foldedNow
                        + " topBottomPortrait=" + sTopBottomPortraitEnabled);
                }
            });
        } catch (Throwable t) {
            XposedBridge.log(TAG + "hook coordinator ctor err: " + t);
        }

        // 1. Ensure isPhoneState() returns true ONLY when folded (mIsFolded == true or narrow screen at startup)
        try {
            XposedHelpers.findAndHookMethod(
                CLS_HELPER,
                cl,
                "isPhoneState",
                new XC_MethodHook() {
                    @Override
                    protected void afterHookedMethod(MethodHookParam param) {
                        if (Boolean.TRUE.equals(param.getResult())) {
                            return;
                        }
                        try {
                            Object coord = sCoordinator;
                            if (coord != null) {
                                if (XposedHelpers.getBooleanField(coord, "mIsFolded")) {
                                    param.setResult(Boolean.TRUE);
                                }
                            } else if (isNarrowScreenConfig(null)) {
                                param.setResult(Boolean.TRUE);
                            }
                        } catch (Throwable ignored) {
                        }
                    }
                }
            );
        } catch (Throwable t) {
            XposedBridge.log(TAG + "hook isPhoneState err: " + t);
        }

        // 2. Sync VivoMultiTaskHelper.sIsFold early & capture tasks before fold exit
        try {
            Class<?> dsClass = XposedHelpers.findClass("android.hardware.devicestate.DeviceState", cl);
            XposedHelpers.findAndHookMethod(
                CLS_COORD + "$DeviceStateListener",
                cl,
                "onDeviceStateChanged",
                dsClass,
                new XC_MethodHook() {
                    @Override
                    protected void beforeHookedMethod(MethodHookParam param) {
                        try {
                            Object coord = XposedHelpers.getObjectField(param.thisObject, "this$0");
                            sCoordinator = coord;
                            if (coord == null || param.args[0] == null) return;
                            boolean willFold = isFoldedDeviceState(param.args[0]);
                            syncHelperFoldState(cl, willFold);
                            boolean wasFolded = XposedHelpers.getBooleanField(coord, "mIsFolded");
                            if (!willFold || wasFolded) return;
                            if (!sHotRelayEnabled) return;

                            captureActiveTasksIfUnfolded(coord, cl);
                        } catch (Throwable t) {
                            XposedBridge.log(TAG + "onDeviceStateChanged capture err: " + t);
                        }
                    }
                }
            );
            XposedBridge.log(TAG + "systemui DeviceStateListener hooked");
        } catch (Throwable t) {
            XposedBridge.log(TAG + "hook DeviceStateListener err: " + t);
        }

        // 3. Also capture multi-window tasks before RootManager tears down roots on fold
        try {
            XposedHelpers.findAndHookMethod(
                "com.android.wm.shell.vivomultiwindow.RootManager",
                cl,
                "updateUnFoldedState",
                Configuration.class,
                new XC_MethodHook() {
                    @Override
                    protected void beforeHookedMethod(MethodHookParam param) {
                        try {
                            Configuration cfg = (Configuration) param.args[0];
                            if (!isNarrowScreenConfig(cfg)) return;
                            boolean wasUnfolded = XposedHelpers.getBooleanField(param.thisObject, "mIsUnFolded");
                            if (!wasUnfolded) return;
                            if (!sHotRelayEnabled) return;

                            long now = System.currentTimeMillis();
                            if (sPendingTaskIds != null && (now - sCaptureTimeMs) < CAPTURE_DEDUP_MS) {
                                return;
                            }
                            ArrayList<Integer> splitIds = collectSplitScreenTaskIds(param.thisObject);
                            if (splitIds.size() < 2 && sCoordinator != null) {
                                splitIds = collectVisibleMultiTasks(sCoordinator);
                            }
                            if (splitIds.size() >= 2) {
                                sPendingTaskIds = splitIds;
                                sCaptureTimeMs = now;
                                XposedBridge.log(TAG + "captured multi tasks on RootManager fold: " + splitIds);
                            }
                        } catch (Throwable t) {
                            XposedBridge.log(TAG + "RootManager capture err: " + t);
                        }
                    }
                }
            );
            XposedBridge.log(TAG + "systemui RootManager.updateUnFoldedState hooked");
        } catch (Throwable t) {
            XposedBridge.log(TAG + "hook RootManager err: " + t);
        }

        // 4. Keep bounds/sIsFold/top-bottom synced & rebuild outer VivoMultiTask (on wmshell.main!)
        try {
            XposedHelpers.findAndHookMethod(
                CLS_COORD,
                cl,
                "onDisplayConfigurationChanged",
                int.class,
                Configuration.class,
                new XC_MethodHook() {
                    @Override
                    protected void afterHookedMethod(MethodHookParam param) {
                        sCoordinator = param.thisObject;
                        int displayId = (Integer) param.args[0];
                        Configuration newConfig = (Configuration) param.args[1];
                        if (displayId != 0 || newConfig == null) {
                            return;
                        }

                        boolean folded = false;
                        try {
                            folded = XposedHelpers.getBooleanField(param.thisObject, "mIsFolded");
                        } catch (Throwable ignored) {
                        }
                        syncHelperFoldState(cl, folded);
                        applyTopBottomUiFlags(cl, param.thisObject, sTopBottomPortraitEnabled);
                        syncMultiTaskBounds(cl, param.thisObject, newConfig);

                        if (!folded) {
                            return;
                        }

                        if (!isNarrowScreenConfig(newConfig)) {
                            return;
                        }
                        try {
                            Object uiModel = XposedHelpers.getObjectField(param.thisObject, "mVivoMultiTaskUiModel");
                            if (uiModel != null) {
                                int horVer = (newConfig.screenWidthDp > newConfig.screenHeightDp) ? 1 : 0;
                                XposedHelpers.callMethod(uiModel, "onDisplayChange", newConfig, horVer);
                            }
                        } catch (Throwable t) {
                            XposedBridge.log(TAG + "force uiModel.onDisplayChange err: " + t);
                        }

                        final ArrayList<Integer> pending = sPendingTaskIds;
                        final long capturedAt = sCaptureTimeMs;
                        if (pending == null || pending.isEmpty()) {
                            return;
                        }
                        if (System.currentTimeMillis() - capturedAt > CAPTURE_TTL_MS) {
                            sPendingTaskIds = null;
                            return;
                        }
                        sPendingTaskIds = null;
                        scheduleOuterRebuild(cl, param.thisObject, pending);
                    }
                }
            );
            XposedBridge.log(TAG + "systemui VivoMultiTaskCoordinator.onDisplayConfigurationChanged hooked");
        } catch (Throwable t) {
            XposedBridge.log(TAG + "hook onDisplayConfigurationChanged err: " + t);
        }

        // 5. Fix SurfaceControl crop on VivoMultiTaskUiManager.init & updateConfig (eliminates half-black screen)
        try {
            XposedHelpers.findAndHookMethod(
                CLS_UI_MGR,
                cl,
                "updateConfig",
                Rect.class,
                new XC_MethodHook() {
                    @Override
                    protected void afterHookedMethod(MethodHookParam param) {
                        Rect r = (Rect) param.args[0];
                        if (r != null) {
                            applyUiManagerFullCrop(cl, param.thisObject, r);
                        }
                    }
                }
            );
            XposedHelpers.findAndHookMethod(
                CLS_UI_MGR,
                cl,
                "init",
                Context.class,
                Configuration.class,
                boolean.class,
                new XC_MethodHook() {
                    @Override
                    protected void afterHookedMethod(MethodHookParam param) {
                        try {
                            Rect rootBounds = (Rect) XposedHelpers.getObjectField(param.thisObject, "mRootBounds");
                            Configuration sysCfg = Resources.getSystem().getConfiguration();
                            if (sysCfg != null) {
                                Object winCfg = XposedHelpers.getObjectField(sysCfg, "windowConfiguration");
                                Rect sysBounds = winCfg != null ? (Rect) XposedHelpers.callMethod(winCfg, "getBounds") : null;
                                if (sysBounds != null && sysBounds.width() > 0 && rootBounds != null
                                        && (rootBounds.width() != sysBounds.width() || rootBounds.height() != sysBounds.height())) {
                                    rootBounds.set(sysBounds);
                                    XposedHelpers.callMethod(param.thisObject, "updateConfig", rootBounds);
                                    return;
                                }
                            }
                            if (rootBounds != null) {
                                applyUiManagerFullCrop(cl, param.thisObject, rootBounds);
                            }
                        } catch (Throwable t) {
                            XposedBridge.log(TAG + "uiMgr init crop fix err: " + t);
                        }
                    }
                }
            );
            Class<?> uiMgrCls = XposedHelpers.findClass(CLS_UI_MGR, cl);
            XposedBridge.hookAllMethods(uiMgrCls, "recovery", new XC_MethodHook() {
                @Override
                protected void afterHookedMethod(MethodHookParam param) {
                    try {
                        Rect rootBounds = (Rect) XposedHelpers.getObjectField(param.thisObject, "mRootBounds");
                        Configuration sysCfg = Resources.getSystem().getConfiguration();
                        if (sysCfg != null) {
                            Object winCfg = XposedHelpers.getObjectField(sysCfg, "windowConfiguration");
                            Rect sysBounds = winCfg != null ? (Rect) XposedHelpers.callMethod(winCfg, "getBounds") : null;
                            if (sysBounds != null && sysBounds.width() > 0 && rootBounds != null
                                    && (rootBounds.width() != sysBounds.width() || rootBounds.height() != sysBounds.height())) {
                                rootBounds.set(sysBounds);
                                XposedHelpers.callMethod(param.thisObject, "updateConfig", rootBounds);
                            }
                        }
                    } catch (Throwable t) {
                        XposedBridge.log(TAG + "uiMgr recovery crop fix err: " + t);
                    }
                }
            });
            XposedBridge.log(TAG + "systemui VivoMultiTaskUiManager init/recovery/updateConfig crop hooked");
        } catch (Throwable t) {
            XposedBridge.log(TAG + "hook uiMgr err: " + t);
        }

        // 6. Allow RecentTasksController.generateList() to include VivoMultiTask group on outer screen
        try {
            XposedHelpers.findAndHookMethod(
                CLS_RECENT_CTRL,
                cl,
                "getFoldState",
                new XC_MethodHook() {
                    @Override
                    protected void afterHookedMethod(MethodHookParam param) {
                        if (Boolean.TRUE.equals(param.getResult())) {
                            param.setResult(Boolean.FALSE);
                        }
                    }
                }
            );
            XposedBridge.log(TAG + "systemui RecentTasksController.getFoldState hooked");
        } catch (Throwable t) {
            XposedBridge.log(TAG + "hook RecentTasksController.getFoldState err: " + t);
        }

        // 7. Allow bottom-right slide-up gesture to enter VivoMultiTask on outer screen
        try {
            Class<?> ghCls = XposedHelpers.findClass(CLS_GESTURE_HELPER, cl);
            XC_MethodHook bypassScope = new XC_MethodHook() {
                @Override
                protected void beforeHookedMethod(MethodHookParam param) {
                    if (!sOuterGestureEnabled) return;
                    Integer d = sGestureFoldBypassDepth.get();
                    sGestureFoldBypassDepth.set((d == null ? 0 : d) + 1);
                }

                @Override
                protected void afterHookedMethod(MethodHookParam param) {
                    if (!sOuterGestureEnabled) return;
                    Integer d = sGestureFoldBypassDepth.get();
                    int next = (d == null ? 0 : d) - 1;
                    sGestureFoldBypassDepth.set(next < 0 ? 0 : next);
                }
            };
            XC_MethodHook downScope = new XC_MethodHook() {
                @Override
                protected void beforeHookedMethod(MethodHookParam param) {
                    if (!sOuterGestureEnabled) return;
                    Integer d = sGestureFoldBypassDepth.get();
                    sGestureFoldBypassDepth.set((d == null ? 0 : d) + 1);
                    try {
                        int fw = XposedHelpers.getIntField(param.thisObject, "mFullscreenAppWidth");
                        if (fw <= 0) {
                            XposedHelpers.callMethod(param.thisObject, "updateEnterToMultiTaskRegion");
                        }
                    } catch (Throwable ignored) {
                    }
                }

                @Override
                protected void afterHookedMethod(MethodHookParam param) {
                    if (!sOuterGestureEnabled) return;
                    Integer d = sGestureFoldBypassDepth.get();
                    int next = (d == null ? 0 : d) - 1;
                    sGestureFoldBypassDepth.set(next < 0 ? 0 : next);
                }
            };
            XposedBridge.hookAllMethods(ghCls, "onSlideEnterDown", downScope);
            XposedBridge.hookAllMethods(ghCls, "onSlideEnterMove", bypassScope);
            XposedBridge.hookAllMethods(ghCls, "onSlideEnterUpOrCancel", bypassScope);

            XposedHelpers.findAndHookMethod(
                CLS_COORD,
                cl,
                "getFoldState",
                new XC_MethodHook() {
                    @Override
                    protected void afterHookedMethod(MethodHookParam param) {
                        Integer d = sGestureFoldBypassDepth.get();
                        if (d != null && d > 0 && Boolean.TRUE.equals(param.getResult())) {
                            param.setResult(Boolean.FALSE);
                        }
                    }
                }
            );
            XposedBridge.log(TAG + "systemui VivoMultiTaskGestureHelper outer slide-enter hooked");
        } catch (Throwable t) {
            XposedBridge.log(TAG + "hook outer slide-enter err: " + t);
        }

        // 8. Guard VivoMultiTaskUiUtil.getTaskSnapshot against 0x0 Bitmap.createBitmap crash
        try {
            Class<?> uiUtilCls = XposedHelpers.findClass(CLS_UI_UTIL, cl);
            XposedBridge.hookAllMethods(uiUtilCls, "getTaskSnapshot", new XC_MethodHook() {
                @Override
                protected void afterHookedMethod(MethodHookParam param) {
                    if (param.getThrowable() instanceof IllegalArgumentException) {
                        param.setResult(null);
                    }
                }
            });
            XposedBridge.log(TAG + "systemui VivoMultiTaskUiUtil.getTaskSnapshot crash guard hooked");
        } catch (Throwable t) {
            XposedBridge.log(TAG + "hook getTaskSnapshot err: " + t);
        }

        // 9. Optional user-adjustable main window scale for outer screen Left-Right & Top-Bottom layouts
        try {
            Class<?> locMgrCls = XposedHelpers.findClass(CLS_LOC_MGR, cl);
            XposedBridge.hookAllMethods(locMgrCls, "getMainTaskPointInfoLeftRight_phone", new XC_MethodHook() {
                @Override
                protected void afterHookedMethod(MethodHookParam param) {
                    if (param.getResult() == null || param.args == null || param.args.length < 3) return;
                    boolean isPortrait = Boolean.TRUE.equals(param.args[1]);
                    boolean isMinimize = Boolean.TRUE.equals(param.args[2]);
                    if (!isPortrait || isMinimize) return;
                    int pct = sLeftScalePct;
                    if (pct <= 100) return;
                    applyMainPointScale(cl, param.getResult(), pct, false);
                }
            });
            XposedBridge.hookAllMethods(locMgrCls, "getMainTaskPointInfoTopBottom_Phone", new XC_MethodHook() {
                @Override
                protected void afterHookedMethod(MethodHookParam param) {
                    if (param.getResult() == null || param.args == null || param.args.length < 3) return;
                    boolean isPortrait = Boolean.TRUE.equals(param.args[1]);
                    boolean isMinimize = Boolean.TRUE.equals(param.args[2]);
                    if (!isPortrait || isMinimize) return;
                    int pct = sTopScalePct;
                    if (pct <= 100) return;
                    applyMainPointScale(cl, param.getResult(), pct, true);
                }
            });
            XposedBridge.log(TAG + "systemui VivoMultiTaskLocationManager main-window scale hooked");
        } catch (Throwable t) {
            XposedBridge.log(TAG + "hook LocationManager scale err: " + t);
        }
    }

    private void applyUiManagerFullCrop(ClassLoader cl, Object uiMgr, Rect bounds) {
        try {
            int w = bounds.width();
            int h = bounds.height();
            if (w <= 0 || h <= 0) return;
            Rect crop = new Rect(0, 0, w, h);
            Class<?> txCls = XposedHelpers.findClass("android.view.SurfaceControl$Transaction", cl);
            Object tx = XposedHelpers.newInstance(txCls);
            boolean changed = false;

            Object leash = XposedHelpers.getObjectField(uiMgr, "mLeash");
            if (leash != null && (Boolean) XposedHelpers.callMethod(leash, "isValid")) {
                XposedHelpers.callMethod(tx, "setCrop", leash, crop);
                changed = true;
            }
            Object mtView = XposedHelpers.getObjectField(uiMgr, "mVivoMultiTaskView");
            if (mtView != null) {
                Object viewSc = XposedHelpers.callMethod(uiMgr, "getSurfaceControl", mtView);
                if (viewSc != null && (Boolean) XposedHelpers.callMethod(viewSc, "isValid")) {
                    XposedHelpers.callMethod(tx, "setCrop", viewSc, crop);
                    changed = true;
                }
            }
            if (changed) {
                XposedHelpers.callMethod(tx, "apply");
            }
        } catch (Throwable t) {
            XposedBridge.log(TAG + "applyUiManagerFullCrop err: " + t);
        }
    }

    private void syncHelperFoldState(ClassLoader cl, boolean folded) {
        try {
            Class<?> helperCls = XposedHelpers.findClass(CLS_HELPER, cl);
            XposedHelpers.setStaticBooleanField(helperCls, "sIsFold", folded);
        } catch (Throwable ignored) {
        }
    }

    private void initSettingsAndObservers(final ClassLoader cl, final Object coord) {
        try {
            final Context ctx = (Context) XposedHelpers.getObjectField(coord, "mContext");
            if (ctx == null) return;
            final ContentResolver cr = ctx.getContentResolver();

            try {
                Settings.Secure.putLong(cr, SettingsActivity.KEY_HOOK_HEARTBEAT, System.currentTimeMillis());
            } catch (Throwable ignored) {
            }

            sTopBottomPortraitEnabled = Settings.Secure.getInt(cr, SettingsActivity.KEY_TOP_BOTTOM_PORTRAIT, 0) == 1;
            sHotRelayEnabled = Settings.Secure.getInt(cr, SettingsActivity.KEY_HOT_RELAY, 1) == 1;
            sOuterGestureEnabled = Settings.Secure.getInt(cr, SettingsActivity.KEY_OUTER_GESTURE, 1) == 1;
            sLeftScalePct = clampScalePct(Settings.Secure.getInt(cr, SettingsActivity.KEY_LEFT_SCALE_PCT, 100), 100, 112);
            sTopScalePct = clampScalePct(Settings.Secure.getInt(cr, SettingsActivity.KEY_TOP_SCALE_PCT, 108), 100, 118);
            applyTopBottomUiFlags(cl, coord, sTopBottomPortraitEnabled);

            // Register native mTopBottomUIObserver on foldable devices too (stock only registers when IS_PHONE)
            try {
                Object obs = XposedHelpers.getObjectField(coord, "mTopBottomUIObserver");
                if (obs instanceof ContentObserver) {
                    cr.registerContentObserver(
                        Settings.Secure.getUriFor(SettingsActivity.KEY_TOP_BOTTOM_PORTRAIT),
                        false,
                        (ContentObserver) obs
                    );
                }
            } catch (Throwable ignored) {
            }

            if (!sConfigReceiverRegistered) {
                sConfigReceiverRegistered = true;
                IntentFilter filter = new IntentFilter();
                filter.addAction("com.pd2303.foldmultitask.ACTION_UPDATE_CONFIG");
                filter.addAction("com.xfold.atomicworkbench.ACTION_UPDATE_CONFIG");
                BroadcastReceiver receiver = new BroadcastReceiver() {
                    @Override
                    public void onReceive(Context context, Intent intent) {
                        if (intent == null) return;
                        String key = intent.getStringExtra(SettingsActivity.EXTRA_KEY);
                        int val = intent.getIntExtra(SettingsActivity.EXTRA_VALUE, 0);
                        if (key == null) return;
                        try {
                            Settings.Secure.putInt(cr, key, val);
                        } catch (Throwable t) {
                            XposedBridge.log(TAG + "put Secure " + key + " err: " + t);
                        }
                        if (SettingsActivity.KEY_TOP_BOTTOM_PORTRAIT.equals(key)) {
                            sTopBottomPortraitEnabled = (val == 1);
                            applyTopBottomUiFlags(cl, sCoordinator != null ? sCoordinator : coord, sTopBottomPortraitEnabled);
                        } else if (SettingsActivity.KEY_HOT_RELAY.equals(key)) {
                            sHotRelayEnabled = (val == 1);
                        } else if (SettingsActivity.KEY_OUTER_GESTURE.equals(key)) {
                            sOuterGestureEnabled = (val == 1);
                        } else if (SettingsActivity.KEY_LEFT_SCALE_PCT.equals(key)) {
                            sLeftScalePct = clampScalePct(val, 100, 112);
                        } else if (SettingsActivity.KEY_TOP_SCALE_PCT.equals(key)) {
                            sTopScalePct = clampScalePct(val, 100, 118);
                        }
                        XposedBridge.log(TAG + "config updated: " + key + "=" + val);
                    }
                };
                try {
                    // Context.RECEIVER_EXPORTED = 2 (Android 13+)
                    ctx.registerReceiver(receiver, filter, 2);
                } catch (Throwable t) {
                    ctx.registerReceiver(receiver, filter);
                }
            }
        } catch (Throwable t) {
            XposedBridge.log(TAG + "initSettingsAndObservers err: " + t);
        }
    }

    private int clampScalePct(int val, int min, int max) {
        if (val < min) return min;
        if (val > max) return max;
        return val;
    }

    private void applyMainPointScale(ClassLoader cl, Object pointInfo, int scalePct, boolean isTopBottom) {
        try {
            Point lt = (Point) XposedHelpers.callMethod(pointInfo, "getPointLT");
            Point rt = (Point) XposedHelpers.callMethod(pointInfo, "getPointRT");
            Point rb = (Point) XposedHelpers.callMethod(pointInfo, "getPointRB");
            Point lb = (Point) XposedHelpers.callMethod(pointInfo, "getPointLB");
            if (lt == null || rt == null || rb == null || lb == null) return;

            int left = lt.x;
            int top = lt.y;
            int right = rt.x;
            int bottom = rb.y;
            int w = right - left;
            int h = bottom - top;
            if (w <= 0 || h <= 0) return;

            int sw = 0;
            int sh = 0;
            try {
                Class<?> uiUtilCls = XposedHelpers.findClass(CLS_UI_UTIL, cl);
                Rect disp = (Rect) XposedHelpers.callStaticMethod(uiUtilCls, "getVivoMultiTaskBound");
                if (disp != null && disp.width() > 0 && disp.height() > 0) {
                    sw = Math.min(disp.width(), disp.height());
                    sh = Math.max(disp.width(), disp.height());
                }
            } catch (Throwable ignored) {
            }
            if (sw <= 0 || sh <= 0) {
                sw = right + left;
                sh = bottom + top;
            }

            float factor = scalePct / 100.0f;
            int sideSafe = Math.max(12, sw / 45);
            int bottomSafe = Math.max(24, sh / 48);
            int topSafe = Math.max(48, sh / 18);

            // Clamp factor so aspect ratio stays 100% preserved without clipping screen bounds
            int maxW = isTopBottom ? (sw - sideSafe * 2) : (right - sideSafe);
            int maxH = sh - topSafe - bottomSafe;
            float maxFactorW = maxW > 0 ? ((float) maxW / (float) w) : factor;
            float maxFactorH = maxH > 0 ? ((float) maxH / (float) h) : factor;
            float f = Math.min(factor, Math.min(maxFactorW, maxFactorH));
            if (f <= 1.001f) return;

            int newW = Math.round(w * f);
            int newH = Math.round(h * f);
            int newLeft;
            int newRight;
            int newTop;
            int newBottom;

            if (isTopBottom) {
                int cx = (left + right) / 2;
                newLeft = cx - (newW / 2);
                newRight = newLeft + newW;
                if (newLeft < sideSafe) {
                    newLeft = sideSafe;
                    newRight = newLeft + newW;
                }
                if (newRight > sw - sideSafe) {
                    newRight = sw - sideSafe;
                    newLeft = newRight - newW;
                }
                // Bias expansion downward to reclaim bottom whitespace without covering top mini-windows
                int dh = newH - h;
                newBottom = bottom + Math.round(dh * 0.72f);
                if (newBottom > sh - bottomSafe) {
                    newBottom = sh - bottomSafe;
                }
                newTop = newBottom - newH;
                if (newTop < topSafe) {
                    newTop = topSafe;
                    newBottom = newTop + newH;
                }
            } else {
                // Anchor right edge and expand slightly downward to reduce bottom gap
                newRight = right;
                newLeft = newRight - newW;
                int cy = (top + bottom) / 2;
                int dh = newH - h;
                newTop = cy - (newH / 2) + Math.round(dh * 0.2f);
                newBottom = newTop + newH;
                if (newBottom > sh - bottomSafe) {
                    newBottom = sh - bottomSafe;
                    newTop = newBottom - newH;
                }
                if (newTop < topSafe) {
                    newTop = topSafe;
                    newBottom = newTop + newH;
                }
            }

            lt.set(newLeft, newTop);
            rt.set(newRight, newTop);
            rb.set(newRight, newBottom);
            lb.set(newLeft, newBottom);
        } catch (Throwable t) {
            XposedBridge.log(TAG + "applyMainPointScale err: " + t);
        }
    }

    private void applyTopBottomUiFlags(ClassLoader cl, Object coord, boolean topBottomPortrait) {
        try {
            Class<?> uiUtilCls = XposedHelpers.findClass(CLS_UI_UTIL, cl);
            XposedHelpers.setStaticBooleanField(uiUtilCls, "sIsUseTopBottomUIForPortrait", topBottomPortrait);
        } catch (Throwable ignored) {
        }
        if (coord != null) {
            try {
                XposedHelpers.setBooleanField(coord, "mIsSupportTopBottomUI", true);
            } catch (Throwable ignored) {
            }
        }
    }

    private void syncMultiTaskBounds(ClassLoader cl, Object coord, Configuration newConfig) {
        try {
            Object winCfg = XposedHelpers.getObjectField(newConfig, "windowConfiguration");
            if (winCfg == null) return;
            Object bounds = XposedHelpers.callMethod(winCfg, "getBounds");
            if (bounds == null) return;
            Class<?> uiUtilCls = XposedHelpers.findClass(CLS_UI_UTIL, cl);
            XposedHelpers.callStaticMethod(uiUtilCls, "setVivoMultiTaskBound", bounds);
            Object uiModel = XposedHelpers.getObjectField(coord, "mVivoMultiTaskUiModel");
            if (uiModel != null) {
                Object uiMgr = XposedHelpers.getObjectField(uiModel, "mVivoMultiTaskUiManager");
                if (uiMgr != null) {
                    XposedHelpers.callMethod(uiMgr, "setConfiguration", newConfig);
                    XposedHelpers.callMethod(uiMgr, "updateConfig", bounds);
                }
            }
        } catch (Throwable ignored) {
        }
    }

    private void captureActiveTasksIfUnfolded(Object coord, ClassLoader cl) {
        long now = System.currentTimeMillis();
        if (sPendingTaskIds != null && (now - sCaptureTimeMs) < CAPTURE_DEDUP_MS) {
            return;
        }

        boolean mtActive = (Boolean) XposedHelpers.callMethod(coord, "isVivoMultiTaskActive");
        if (mtActive) {
            ArrayList<Integer> mtIds = collectMultiTaskIds(coord);
            if (!mtIds.isEmpty()) {
                sPendingTaskIds = mtIds;
                sCaptureTimeMs = now;
                XposedBridge.log(TAG + "captured VivoMultiTask tasks on fold: " + mtIds);
                return;
            }
        }

        ArrayList<Integer> multiIds = new ArrayList<Integer>();
        try {
            Class<?> rmClass = XposedHelpers.findClass("com.android.wm.shell.vivomultiwindow.RootManager", cl);
            Object rm = XposedHelpers.callStaticMethod(rmClass, "getInstance");
            if (rm != null) {
                multiIds = collectSplitScreenTaskIds(rm);
            }
        } catch (Throwable ignored) {
        }
        if (multiIds.size() < 2) {
            multiIds = collectVisibleMultiTasks(coord);
        }
        if (multiIds.size() >= 2) {
            sPendingTaskIds = multiIds;
            sCaptureTimeMs = now;
            XposedBridge.log(TAG + "captured multi-window/split tasks on fold: " + multiIds);
        }
    }

    private ArrayList<Integer> collectVisibleMultiTasks(Object coord) {
        ArrayList<Integer> ids = new ArrayList<Integer>();
        try {
            int multiRootId = -1;
            try {
                Object mrti = XposedHelpers.getObjectField(coord, "mMultiRootTaskInfo");
                if (mrti != null) {
                    multiRootId = XposedHelpers.getIntField(mrti, "taskId");
                }
            } catch (Throwable ignored) {
            }
            Object organizer = XposedHelpers.getObjectField(coord, "mTaskOrganizer");
            if (organizer == null) return ids;
            List<?> tasks = (List<?>) XposedHelpers.callMethod(organizer, "getRunningTasks", 0);
            if (tasks == null) return ids;
            for (Object rti : tasks) {
                if (rti == null) continue;
                boolean visible = XposedHelpers.getBooleanField(rti, "isVisible");
                if (!visible) continue;
                int actType = (Integer) XposedHelpers.callMethod(rti, "getActivityType");
                if (actType != 1) continue;
                Object topAct = XposedHelpers.getObjectField(rti, "topActivity");
                if (topAct == null) continue;
                String topStr = topAct.toString();
                if (topStr.contains("com.bbk.launcher2") || topStr.contains("com.android.systemui")) continue;
                int tid = XposedHelpers.getIntField(rti, "taskId");
                if (tid <= 0 || tid == multiRootId) continue;
                int parentId = -1;
                try {
                    parentId = (Integer) XposedHelpers.callMethod(rti, "getParentTaskId");
                } catch (Throwable ignored) {
                }
                if (multiRootId > 0 && parentId == multiRootId) continue;
                if (!ids.contains(tid)) {
                    ids.add(tid);
                    if (ids.size() >= 4) break;
                }
            }
        } catch (Throwable t) {
            XposedBridge.log(TAG + "collectVisibleMultiTasks err: " + t);
        }
        return ids;
    }

    private ArrayList<Integer> collectMultiTaskIds(Object coord) {
        ArrayList<Integer> ids = new ArrayList<Integer>();
        try {
            List<?> states = (List<?>) XposedHelpers.callMethod(coord, "getVivoMultiTaskStatesList");
            if (states == null || states.isEmpty()) return ids;
            List<Object> sorted = new ArrayList<Object>(states);
            Collections.sort(sorted, new Comparator<Object>() {
                @Override
                public int compare(Object a, Object b) {
                    return Integer.compare(getPosIdSafe(a), getPosIdSafe(b));
                }
            });
            for (Object st : sorted) {
                int tid = (Integer) XposedHelpers.callMethod(st, "getTaskId");
                if (tid > 0 && !ids.contains(tid)) {
                    ids.add(tid);
                    if (ids.size() >= 4) break;
                }
            }
        } catch (Throwable t) {
            XposedBridge.log(TAG + "collectMultiTaskIds err: " + t);
        }
        return ids;
    }

    private int getPosIdSafe(Object state) {
        try {
            return (Integer) XposedHelpers.callMethod(state, "getPositionID");
        } catch (Throwable ignored) {
            return 99;
        }
    }

    private ArrayList<Integer> collectSplitScreenTaskIds(Object rootManager) {
        ArrayList<Integer> ids = new ArrayList<Integer>();
        try {
            boolean active = (Boolean) XposedHelpers.callMethod(rootManager, "isMultiWindowActive", 0);
            if (!active) return ids;
            SparseArray<?> roots = (SparseArray<?>) XposedHelpers.callMethod(rootManager, "getRoots");
            if (roots == null) return ids;
            for (int i = 0; i < roots.size(); i++) {
                Object root = roots.valueAt(i);
                if (root == null) continue;
                boolean rootActive = (Boolean) XposedHelpers.callMethod(root, "isActive");
                if (!rootActive) continue;
                // 1. Read live Stage children first (accurate for active 2/3/4 split)
                try {
                    SparseArray<?> stages = (SparseArray<?>) XposedHelpers.callMethod(root, "getStage");
                    if (stages != null) {
                        for (int j = 0; j < stages.size(); j++) {
                            Object st = stages.valueAt(j);
                            if (st == null) continue;
                            int tid = (Integer) XposedHelpers.callMethod(st, "getTopVisibleChildTaskId");
                            if (tid <= 0) {
                                tid = (Integer) XposedHelpers.callMethod(st, "getTopChildTaskId");
                            }
                            if (tid > 0 && !ids.contains(tid)) {
                                ids.add(tid);
                                if (ids.size() >= 4) break;
                            }
                        }
                    }
                } catch (Throwable ignored) {
                }
                // 2. Fallback to getLastAppTaskIds if stages yielded < 2
                if (ids.size() < 2) {
                    List<?> lastIds = (List<?>) XposedHelpers.callMethod(root, "getLastAppTaskIds");
                    if (lastIds != null) {
                        for (Object o : lastIds) {
                            if (o instanceof Integer) {
                                int tid = (Integer) o;
                                if (tid > 0 && !ids.contains(tid)) {
                                    ids.add(tid);
                                    if (ids.size() >= 4) break;
                                }
                            }
                        }
                    }
                }
                if (ids.size() >= 2) break;
            }
        } catch (Throwable t) {
            XposedBridge.log(TAG + "collectSplitScreenTaskIds err: " + t);
        }
        return ids;
    }

    private void scheduleOuterRebuild(final ClassLoader cl, final Object coord, final ArrayList<Integer> taskIds) {
        try {
            final Object mainExec = XposedHelpers.getObjectField(coord, "mMainExecutor");
            if (mainExec == null) {
                XposedBridge.log(TAG + "skip rebuild: mMainExecutor is null");
                return;
            }
            Runnable task = new Runnable() {
                @Override
                public void run() {
                    try {
                        boolean folded = XposedHelpers.getBooleanField(coord, "mIsFolded");
                        if (!folded) {
                            XposedBridge.log(TAG + "skip rebuild: unfolded again");
                            return;
                        }
                        boolean alreadyActive = (Boolean) XposedHelpers.callMethod(coord, "isVivoMultiTaskActive");
                        if (alreadyActive) {
                            XposedBridge.log(TAG + "skip rebuild: already active");
                            return;
                        }
                        Context ctx = (Context) XposedHelpers.getObjectField(coord, "mContext");
                        if (ctx != null) {
                            KeyguardManager km = (KeyguardManager) ctx.getSystemService(Context.KEYGUARD_SERVICE);
                            if (km != null && km.isKeyguardLocked()) {
                                XposedBridge.log(TAG + "skip rebuild: keyguard locked");
                                return;
                            }
                        }
                        Object controller = XposedHelpers.getObjectField(coord, "mVivoMultiTaskController");
                        if (controller == null) {
                            XposedBridge.log(TAG + "skip rebuild: controller is null");
                            return;
                        }
                        Object ok = XposedHelpers.callMethod(controller, "moveTasksToVivoMultiTask", taskIds);
                        XposedBridge.log(TAG + "outer rebuild moveTasksToVivoMultiTask(" + taskIds + ") -> " + ok);
                    } catch (Throwable t) {
                        XposedBridge.log(TAG + "outer rebuild err: " + t);
                    }
                }
            };
            XposedHelpers.callMethod(mainExec, "executeDelayed", task, REBUILD_DELAY_MS);
        } catch (Throwable t) {
            XposedBridge.log(TAG + "scheduleOuterRebuild err: " + t);
        }
    }

    private boolean isFoldedDeviceState(Object deviceState) {
        if (deviceState == null) return false;
        try {
            int stateId = (Integer) XposedHelpers.callMethod(deviceState, "getIdentifier");
            if (stateId == 0) {
                return true;
            }
            if (stateId == 1 || stateId == 2 || stateId == 3 || stateId == 100 || stateId == 101) {
                return false;
            }
            try {
                Object nameObj = XposedHelpers.callMethod(deviceState, "getName");
                if (nameObj != null) {
                    String name = nameObj.toString().toUpperCase();
                    if ((name.contains("CLOSE") || name.contains("FOLD"))
                            && !name.contains("UNFOLD") && !name.contains("OPEN") && !name.contains("HALF")) {
                        return true;
                    }
                    if (name.contains("UNFOLD") || name.contains("OPEN") || name.contains("HALF")) {
                        return false;
                    }
                }
            } catch (Throwable ignored) {
            }
            return false;
        } catch (Throwable ignored) {
            return isNarrowScreenConfig(null);
        }
    }

    private boolean isNarrowScreenConfig(Configuration cfg) {
        try {
            if (cfg == null) {
                cfg = Resources.getSystem().getConfiguration();
            }
            if (cfg == null) {
                return false;
            }
            try {
                Object winCfg = XposedHelpers.getObjectField(cfg, "windowConfiguration");
                Rect bounds = winCfg != null ? (Rect) XposedHelpers.callMethod(winCfg, "getBounds") : null;
                if (bounds != null) {
                    int w = bounds.width();
                    int h = bounds.height();
                    if (w > 0 && h > 0) {
                        int longSide = Math.max(w, h);
                        int shortSide = Math.min(w, h);
                        // Outer screen is ~21:9 (ratio ~2.3), inner unfolded screen is near-square (~1.1-1.25).
                        // Aspect ratio is immune to custom developer-options DPI / smallestScreenWidthDp overrides.
                        return (longSide * 100) >= (shortSide * 155);
                    }
                }
            } catch (Throwable ignored) {
            }
            return cfg.smallestScreenWidthDp > 0 && cfg.smallestScreenWidthDp < 560;
        } catch (Throwable ignored) {
            return false;
        }
    }

    private boolean isSlideEnterGestureEnabled(Object navMode) {
        if (navMode == null) return true;
        String[] candidates = new String[] {
            "mVivoMultiTaskSlideEnterGestureEnabled",
            "mVivoMultiTashSlideEnterGestureEnabled"
        };
        for (String field : candidates) {
            try {
                return XposedHelpers.getBooleanField(navMode, field);
            } catch (Throwable ignored) {
            }
        }
        // If ROM renamed the field, don't silently block; fall through to touch-region check.
        return true;
    }

    private void hookLauncher(ClassLoader cl) {
        try {
            XposedHelpers.findAndHookMethod(
                "com.android.quickstep.utils.FeatureUtils",
                cl,
                "isSupportVivoMultiTask",
                new XC_MethodHook() {
                    @Override
                    protected void afterHookedMethod(MethodHookParam param) {
                        if (!Boolean.TRUE.equals(param.getResult())) {
                            param.setResult(Boolean.TRUE);
                        }
                    }
                }
            );
        } catch (Throwable t) {
            XposedBridge.log(TAG + "hookLauncher err: " + t);
        }

        // Allow bottom-right slide-up gesture to trigger VivoMultiTask on outer screen
        try {
            Class<?> navCls = XposedHelpers.findClass("com.android.quickstep.SysUINavigationMode", cl);
            XposedBridge.hookAllMethods(navCls, "canTriggerMultiTaskGestureAction", new XC_MethodHook() {
                @Override
                protected void afterHookedMethod(MethodHookParam param) {
                    if (Boolean.TRUE.equals(param.getResult())) {
                        return;
                    }
                    try {
                        try {
                            Context navCtx = (Context) XposedHelpers.getObjectField(param.thisObject, "mContext");
                            if (navCtx != null && Settings.Secure.getInt(navCtx.getContentResolver(), SettingsActivity.KEY_OUTER_GESTURE, 1) == 0) {
                                return;
                            }
                        } catch (Throwable ignored) {
                        }
                        boolean enabled = isSlideEnterGestureEnabled(param.thisObject);
                        if (!enabled) return;
                        Object helper = XposedHelpers.getObjectField(param.thisObject, "mNavigationTouchRegionHelper");
                        if (helper != null && param.args != null && param.args.length > 0
                                && Boolean.TRUE.equals(XposedHelpers.callMethod(helper, "isInMultiTaskGestureArea", param.args[0]))) {
                            param.setResult(Boolean.TRUE);
                        }
                    } catch (Throwable ignored) {
                    }
                }
            });
            XposedBridge.log(TAG + "launcher SysUINavigationMode.canTriggerMultiTaskGestureAction hooked");
        } catch (Throwable t) {
            XposedBridge.log(TAG + "hook canTriggerMultiTaskGestureAction err: " + t);
        }

        // Hook QuickstepPlugin (com.vivo.recents) RecentsView.shouldIgnoreAtomicTask
        tryHookRecentsView(cl);
        try {
            Class<?> dexCl = Class.forName("dalvik.system.BaseDexClassLoader");
            XposedBridge.hookAllConstructors(dexCl, new XC_MethodHook() {
                @Override
                protected void afterHookedMethod(MethodHookParam param) {
                    if (!sRecentsViewHooked && param.thisObject instanceof ClassLoader) {
                        tryHookRecentsView((ClassLoader) param.thisObject);
                    }
                }
            });
        } catch (Throwable t) {
            XposedBridge.log(TAG + "hook BaseDexClassLoader err: " + t);
        }
    }

    private void tryHookRecentsView(ClassLoader cl) {
        if (sRecentsViewHooked || cl == null) {
            return;
        }
        try {
            Class<?> rvCls;
            try {
                rvCls = Class.forName(CLS_RECENTS_VIEW, false, cl);
            } catch (ClassNotFoundException e) {
                return;
            }
            XposedBridge.hookAllMethods(rvCls, "shouldIgnoreAtomicTask", new XC_MethodHook() {
                @Override
                protected void afterHookedMethod(MethodHookParam param) {
                    if (Boolean.TRUE.equals(param.getResult())) {
                        param.setResult(Boolean.FALSE);
                    }
                }
            });
            sRecentsViewHooked = true;
            XposedBridge.log(TAG + "launcher RecentsView.shouldIgnoreAtomicTask hooked");
        } catch (Throwable t) {
            XposedBridge.log(TAG + "tryHookRecentsView err: " + t);
        }
    }
}
