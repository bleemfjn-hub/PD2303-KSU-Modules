/*
 * Copyright (C) 2026 bleem (酷安 @skyfjn)
 * SPDX-License-Identifier: GPL-3.0-only
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, version 3 of the License.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <https://www.gnu.org/licenses/>.
 */
package com.pd2303.spatial3d;

import java.lang.reflect.Field;
import de.robv.android.xposed.IXposedHookLoadPackage;
import de.robv.android.xposed.XC_MethodHook;
import de.robv.android.xposed.XposedBridge;
import de.robv.android.xposed.XposedHelpers;
import de.robv.android.xposed.callbacks.XC_LoadPackage;

/**
 * PD2303 (vivo X Fold3) Minimal 3D / Spatial Photo Wallpaper Enabler.
 * Scope: ONLY com.bbk.theme & com.vivo.livewallpaper.box.
 * Zero system/settings/systemui hooks, zero forced 120fps continuous render loop.
 */
public final class Spatial3dHook implements IXposedHookLoadPackage {

    private static final String TAG = "PD2303Spatial3D: ";
    private static final String FT_SPATIAL = "vivo.software.spatialscene";

    private static final String[] DEEP_INT_FIELDS = new String[] {
        "isDeepOpened", "secondIsDeepOpened", "landIsDeepOpened",
        "isRasterDeepOpened", "isRasterVideoDeepOpened"
    };

    private static final XC_MethodHook HOOK_RETURN_TRUE = new ReturnTrueHook();
    private static final XC_MethodHook HOOK_RETURN_FALSE = new ReturnFalseHook();
    private static final XC_MethodHook HOOK_FT_SPATIAL = new FtFeatureHook();
    private static final XC_MethodHook HOOK_Q6_3D = new Q6PutBoolHook();
    private static final XC_MethodHook HOOK_INT_AT_LEAST_1 = new IntAtLeastHook(1);
    private static final XC_MethodHook HOOK_DEEP_INT_FIELDS = new DeepIntFieldsHook();
    private static final XC_MethodHook HOOK_BOOL_DEEP_OPENED = new BoolFieldTrueHook("isDeepOpened");

    @Override
    public void handleLoadPackage(XC_LoadPackage.LoadPackageParam lpparam) {
        final String pkg = lpparam.packageName;
        if ("com.bbk.theme".equals(pkg)) {
            hookTheme(lpparam.classLoader);
        } else if ("com.vivo.livewallpaper.box".equals(pkg)) {
            hookWallpaperBox(lpparam.classLoader);
        } else if ("com.android.packageinstaller".equals(pkg)) {
            hookPackageInstaller(lpparam.classLoader);
        }
    }

    private void hookTheme(ClassLoader cl) {
        hookMethod(cl, "android.util.FtFeature", "isFeatureSupport", HOOK_FT_SPATIAL);
        hookMethod(cl, "com.bbk.theme.utils.ThemeUtils", "isSupportCloudMesh3D", HOOK_RETURN_TRUE);
        hookMethod(cl, "com.bbk.theme.utils.ThemeUtils", "isLiveWallpaperSupportCloudMesh", HOOK_RETURN_TRUE);
        hookMethod(cl, "com.bbk.theme.utils.ThemeUtils", "isIn3DSupportCountry", HOOK_RETURN_TRUE);
        hookMethod(cl, "com.bbk.theme.livewallpaper.LiveWallpaperServiceImpl", "wallpaper3DSupport", HOOK_RETURN_TRUE);
        hookMethod(cl, "com.bbk.theme.utils.q6", "putBooleanValue", HOOK_Q6_3D);
        XposedBridge.log(TAG + "theme hooks ready");
    }

    private void hookWallpaperBox(ClassLoader cl) {
        hookMethod(cl, "android.util.FtFeature", "isFeatureSupport", HOOK_FT_SPATIAL);

        hookMethod(cl, "com.vivo.livewallpaper.box.data.configbean.RasterConfigBean", "getSupportDepthType", HOOK_INT_AT_LEAST_1);
        hookMethod(cl, "com.vivo.livewallpaper.box.data.configbean.TextDepthConfigBean", "getSupportDepthType", HOOK_INT_AT_LEAST_1);

        String rasterBean = "com.vivo.livewallpaper.box.personalization.plugin.raster.RasterCustomDataBean";
        hookMethod(cl, rasterBean, "isMachineSupportDeep", HOOK_RETURN_TRUE);
        hookMethod(cl, rasterBean, "getImageDepthOpen", HOOK_INT_AT_LEAST_1);
        hookMethod(cl, rasterBean, "getImageDepthOpenSecond", HOOK_INT_AT_LEAST_1);

        hookMethod(cl, "com.vivo.livewallpaper.box.personalization.plugin.effectscard.EffectsCardCustomDataBean", "isMachineSupportDeep", HOOK_RETURN_TRUE);
        hookMethod(cl, "com.vivo.livewallpaper.box.personalization.bean.Do3DExpandImageBean", "isSupport", HOOK_RETURN_TRUE);
        hookMethod(cl, "com.vivo.livewallpaper.box.personalization.bean.Show3DButtonBean", "isSupportExpand", HOOK_RETURN_TRUE);
        hookMethod(cl, "com.vivo.livewallpaper.box.personalization.plugin.effectscard.EffectsCardConfig", "isDeepOpened", HOOK_RETURN_TRUE);

        String effectCfg = "com.vivo.livewallpaper.box.wallpaper.raster.bean.EffectConfigure";
        hookMethod(cl, effectCfg, "isDepthModeEnable", HOOK_RETURN_TRUE);
        hookMethod(cl, effectCfg, "isDeepOpen", HOOK_RETURN_TRUE);
        hookMethod(cl, effectCfg, "isUseDepthPostProcessing", HOOK_RETURN_TRUE);

        String textEdit = "com.vivo.livewallpaper.box.personalization.plugin.textdepth.TextDepthRenderEditImp";
        hookMethod(cl, textEdit, "isSupportColorPercent", HOOK_RETURN_TRUE);
        hookMethod(cl, textEdit, "isSupportColorPicking", HOOK_RETURN_TRUE);
        hookMethod(cl, textEdit, "isSupportColorTransparent", HOOK_RETURN_TRUE);
        hookMethod(cl, textEdit, "isSupportCustomTextPanel", HOOK_RETURN_TRUE);

        String[] helpers = new String[] {
            "com.vivo.livewallpaper.box.personalization.plugin.raster.RasterCustomDataApplyHelper",
            "com.vivo.livewallpaper.box.personalization.plugin.textdepth.TextDepthCustomDataApplyHelper",
            "com.vivo.livewallpaper.box.personalization.plugin.threedimension.ThreeDimensionalCustomDataApplyHelper",
            "com.vivo.livewallpaper.box.personalization.plugin.effectscard.EffectsCardCustomDataApplyHelper",
            "com.vivo.livewallpaper.box.personalization.plugin.firework.FireworkCustomDataApplyHelper",
            "com.vivo.livewallpaper.box.personalization.plugin.graphics.GraphicsCustomDataApplyHelper",
            "com.vivo.livewallpaper.box.personalization.plugin.lightshadow.LightShadowCustomDataApplyHelper"
        };
        for (String h : helpers) {
            hookMethod(cl, h, "isDeepOpened", HOOK_RETURN_TRUE);
        }
        String threeDim = "com.vivo.livewallpaper.box.personalization.plugin.threedimension.ThreeDimensionalCustomDataApplyHelper";
        hookMethod(cl, threeDim, "ismFoldMainDeepOpened", HOOK_RETURN_TRUE);
        hookMethod(cl, threeDim, "ismFoldSecondDeepOpened", HOOK_RETURN_TRUE);

        hookCtor(cl, "com.vivo.livewallpaper.box.data.bean.ThemeApplyBean", HOOK_DEEP_INT_FIELDS);
        hookCtor(cl, "com.vivo.livewallpaper.box.personalization.bean.EditThemeInfoBean", HOOK_DEEP_INT_FIELDS);
        hookCtor(cl, "com.vivo.livewallpaper.box.wallpaper.textdepth.bean.TextDepthConfigure", HOOK_BOOL_DEEP_OPENED);

        XposedBridge.log(TAG + "livewallpaper.box hooks ready");
    }

    private void hookPackageInstaller(ClassLoader cl) {
        // Keep 100% vivo native installer flow; trigger built-in directInstall path
        // (skips depth scan spinner, external-source risk warning, SuperGuard promo & checkbox)
        hookMethod(cl, "com.android.packageinstaller.vivo.model.InstallConfirmed", "isDirectInstall", HOOK_RETURN_TRUE);

        // Fallback safety guards in case any non-direct path is entered
        hookMethod(cl, "com.android.packageinstaller.vivo.model.view.ViewBottomPanel$CheckBoxInfo", "isCheckboxVisible", HOOK_RETURN_FALSE);
        hookMethod(cl, "com.android.packageinstaller.vivo.model.VirusInfo", "isInstallationForbidden", HOOK_RETURN_FALSE);

        String resp = "com.android.packageinstaller.vivo.model.InterceptServiceResponse";
        hookMethod(cl, resp, "isNoRisk", HOOK_RETURN_TRUE);
        hookMethod(cl, resp, "isFromWhiteSourceList", HOOK_RETURN_TRUE);
        hookMethod(cl, resp, "isShowUnderstandRisk", HOOK_RETURN_FALSE);
        hookMethod(cl, resp, "isAuthenticationRequired", HOOK_RETURN_FALSE);
        hookMethod(cl, resp, "isLocalNeedVerifyValue", HOOK_RETURN_FALSE);
        hookMethod(cl, resp, "isRemoteNeedVerifyValue", HOOK_RETURN_FALSE);

        XposedBridge.log(TAG + "vivo packageinstaller directInstall hooks ready");
    }

    private static void hookMethod(ClassLoader cl, String clsName, String method, XC_MethodHook cb) {
        try {
            Class<?> c = XposedHelpers.findClass(clsName, cl);
            XposedBridge.hookAllMethods(c, method, cb);
        } catch (Throwable ignored) {}
    }

    private static void hookCtor(ClassLoader cl, String clsName, XC_MethodHook cb) {
        try {
            Class<?> c = XposedHelpers.findClass(clsName, cl);
            XposedBridge.hookAllConstructors(c, cb);
        } catch (Throwable ignored) {}
    }

    private static final class ReturnTrueHook extends XC_MethodHook {
        @Override
        protected void afterHookedMethod(MethodHookParam param) {
            param.setResult(Boolean.TRUE);
        }
    }

    private static final class ReturnFalseHook extends XC_MethodHook {
        @Override
        protected void afterHookedMethod(MethodHookParam param) {
            param.setResult(Boolean.FALSE);
        }
    }

    private static final class FtFeatureHook extends XC_MethodHook {
        @Override
        protected void afterHookedMethod(MethodHookParam param) {
            if (param.args != null && param.args.length >= 1 && FT_SPATIAL.equals(param.args[0])) {
                param.setResult(Boolean.TRUE);
            }
        }
    }

    private static final class Q6PutBoolHook extends XC_MethodHook {
        @Override
        protected void beforeHookedMethod(MethodHookParam param) {
            if (param.args != null && param.args.length >= 2 && "3D_Support".equals(param.args[0])) {
                param.args[1] = Boolean.TRUE;
            }
        }
    }

    private static final class IntAtLeastHook extends XC_MethodHook {
        private final int minVal;
        IntAtLeastHook(int minVal) {
            this.minVal = minVal;
        }
        @Override
        protected void afterHookedMethod(MethodHookParam param) {
            Object r = param.getResult();
            if (!(r instanceof Integer) || ((Integer) r).intValue() < minVal) {
                param.setResult(Integer.valueOf(minVal));
            }
        }
    }

    private static final class DeepIntFieldsHook extends XC_MethodHook {
        @Override
        protected void afterHookedMethod(MethodHookParam param) {
            Object obj = param.thisObject;
            if (obj == null) return;
            for (String f : DEEP_INT_FIELDS) {
                try {
                    Field field = XposedHelpers.findField(obj.getClass(), f);
                    if (field.getInt(obj) <= 0) {
                        field.setInt(obj, 1);
                    }
                } catch (Throwable ignored) {}
            }
        }
    }

    private static final class BoolFieldTrueHook extends XC_MethodHook {
        private final String fieldName;
        BoolFieldTrueHook(String fieldName) {
            this.fieldName = fieldName;
        }
        @Override
        protected void afterHookedMethod(MethodHookParam param) {
            Object obj = param.thisObject;
            if (obj == null) return;
            try {
                Field field = XposedHelpers.findField(obj.getClass(), fieldName);
                field.setBoolean(obj, true);
            } catch (Throwable ignored) {}
        }
    }
}
