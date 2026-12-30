package com.pd2303.foldmultitask;

import android.app.Activity;
import android.content.ComponentName;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.os.Bundle;
import android.os.SystemClock;
import android.provider.Settings;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.widget.CompoundButton;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.SeekBar;
import android.widget.Switch;
import android.widget.TextView;
import android.widget.Toast;

public final class SettingsActivity extends Activity {

    public static final String ACTION_UPDATE_CONFIG = "com.pd2303.foldmultitask.ACTION_UPDATE_CONFIG";
    public static final String EXTRA_KEY = "key";
    public static final String EXTRA_VALUE = "value";

    public static final String KEY_TOP_BOTTOM_PORTRAIT = "vivo_multi_task_top_bottom_ui_for_portrait";
    public static final String KEY_HOT_RELAY = "xfold_workbench_hot_relay";
    public static final String KEY_OUTER_GESTURE = "xfold_workbench_outer_gesture";
    public static final String KEY_HOOK_HEARTBEAT = "xfold_workbench_hook_boot_ms";
    public static final String KEY_LEFT_SCALE_PCT = "xfold_workbench_left_scale_pct";
    public static final String KEY_TOP_SCALE_PCT = "xfold_workbench_top_scale_pct";

    private static final String LAUNCHER_ALIAS = "com.pd2303.foldmultitask.LauncherAlias";

    private boolean mDark;
    private boolean mUpdatingUi;
    private Switch mSwTopBottom;
    private Switch mSwHotRelay;
    private Switch mSwOuterGesture;
    private Switch mSwHideIcon;
    private SeekBar mSbLeftScale;
    private SeekBar mSbTopScale;
    private TextView mTvLeftScaleVal;
    private TextView mTvTopScaleVal;
    private TextView mStatusBadge;
    private TextView mStatusDesc;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        requestWindowFeature(Window.FEATURE_NO_TITLE);

        int nightMode = getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK;
        mDark = (nightMode == Configuration.UI_MODE_NIGHT_YES);

        int bgColor = mDark ? Color.parseColor("#0D0F14") : Color.parseColor("#F3F5F9");
        int cardColor = mDark ? Color.parseColor("#171A22") : Color.parseColor("#FFFFFF");
        int textPrimary = mDark ? Color.parseColor("#F1F4FA") : Color.parseColor("#141824");
        int textSecondary = mDark ? Color.parseColor("#9AA3B5") : Color.parseColor("#636B7E");
        int dividerColor = mDark ? Color.parseColor("#252A36") : Color.parseColor("#E9EDF4");

        getWindow().setStatusBarColor(bgColor);
        getWindow().setNavigationBarColor(bgColor);
        if (!mDark) {
            View decor = getWindow().getDecorView();
            decor.setSystemUiVisibility(decor.getSystemUiVisibility() | View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR);
        }

        ScrollView scroll = new ScrollView(this);
        scroll.setBackgroundColor(bgColor);
        scroll.setFillViewport(true);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(dp(18), dp(22), dp(18), dp(28));
        scroll.addView(root, new ViewGroup.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        // Header
        TextView title = new TextView(this);
        title.setText("PD2303 折叠原子工作台");
        title.setTextColor(textPrimary);
        title.setTextSize(TypedValue.COMPLEX_UNIT_SP, 24);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        root.addView(title);

        TextView subtitle = new TextView(this);
        subtitle.setText("v1.8.1 · 工具箱内置版 · 外屏工作台与热接力");
        subtitle.setTextColor(textSecondary);
        subtitle.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13);
        LinearLayout.LayoutParams subLp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        subLp.topMargin = dp(4);
        subLp.bottomMargin = dp(16);
        root.addView(subtitle, subLp);

        // Status Card
        LinearLayout statusCard = makeCard(cardColor);
        LinearLayout statusHeader = new LinearLayout(this);
        statusHeader.setOrientation(LinearLayout.HORIZONTAL);
        statusHeader.setGravity(Gravity.CENTER_VERTICAL);

        TextView statusTitle = new TextView(this);
        statusTitle.setText("模块运行状态");
        statusTitle.setTextColor(textPrimary);
        statusTitle.setTextSize(TypedValue.COMPLEX_UNIT_SP, 15);
        statusTitle.setTypeface(Typeface.DEFAULT_BOLD);
        statusHeader.addView(statusTitle, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        mStatusBadge = new TextView(this);
        mStatusBadge.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12);
        mStatusBadge.setTypeface(Typeface.DEFAULT_BOLD);
        mStatusBadge.setPadding(dp(10), dp(4), dp(10), dp(4));
        statusHeader.addView(mStatusBadge);
        statusCard.addView(statusHeader);

        mStatusDesc = new TextView(this);
        mStatusDesc.setTextColor(textSecondary);
        mStatusDesc.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f);
        mStatusDesc.setLineSpacing(dp(2), 1f);
        LinearLayout.LayoutParams sdLp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        sdLp.topMargin = dp(8);
        statusCard.addView(mStatusDesc, sdLp);
        root.addView(statusCard, cardParams());

        // Outer Screen Layout & Feature Card
        addSectionTitle(root, "外屏原子工作台设置", textSecondary);
        LinearLayout featCard = makeCard(cardColor);

        mSwTopBottom = addSwitchRow(
            featCard,
            "外屏小窗置顶（上下布局）",
            "默认关闭（小窗在左侧）；开启后外屏竖屏将 4 个小窗放到顶部，主窗口在下方，横屏自动切回左右",
            textPrimary, textSecondary, true, dividerColor,
            new CompoundButton.OnCheckedChangeListener() {
                @Override
                public void onCheckedChanged(CompoundButton buttonView, boolean isChecked) {
                    if (mUpdatingUi) return;
                    sendConfigUpdate(KEY_TOP_BOTTOM_PORTRAIT, isChecked ? 1 : 0);
                    toast(isChecked ? "已切换为小窗置顶（上下布局）" : "已恢复默认（小窗在左侧）");
                }
            }
        );

        mSwHotRelay = addSwitchRow(
            featCard,
            "合盖热接力",
            "内屏多任务或分屏状态下合盖，自动无缝接力到外屏原子工作台",
            textPrimary, textSecondary, true, dividerColor,
            new CompoundButton.OnCheckedChangeListener() {
                @Override
                public void onCheckedChanged(CompoundButton buttonView, boolean isChecked) {
                    if (mUpdatingUi) return;
                    sendConfigUpdate(KEY_HOT_RELAY, isChecked ? 1 : 0);
                    toast(isChecked ? "已开启合盖热接力" : "已关闭合盖热接力");
                }
            }
        );

        mSwOuterGesture = addSwitchRow(
            featCard,
            "外屏右下角上滑呼出",
            "允许在外屏通过右下角上滑手势进入原子工作台（需先在系统设置中开启该手势）",
            textPrimary, textSecondary, false, dividerColor,
            new CompoundButton.OnCheckedChangeListener() {
                @Override
                public void onCheckedChanged(CompoundButton buttonView, boolean isChecked) {
                    if (mUpdatingUi) return;
                    sendConfigUpdate(KEY_OUTER_GESTURE, isChecked ? 1 : 0);
                    toast(isChecked ? "已开启外屏手势呼出" : "已关闭外屏手势呼出");
                }
            }
        );
        root.addView(featCard, cardParams());

        // Main Window Scale Card
        addSectionTitle(root, "外屏主窗口大小微调（松手即保存，重进工作台生效）", textSecondary);
        LinearLayout scaleCard = makeCard(cardColor);

        mTvLeftScaleVal = new TextView(this);
        mSbLeftScale = addSliderRow(
            scaleCard,
            "左侧布局主窗缩放",
            "原厂 100%，适度放大可压缩底部留白（略微叠压左侧小窗边缘）",
            mTvLeftScaleVal, 100, 112, textPrimary, textSecondary, true, dividerColor,
            new SeekBar.OnSeekBarChangeListener() {
                @Override
                public void onProgressChanged(SeekBar seekBar, int progress, boolean fromUser) {
                    int pct = 100 + progress;
                    mTvLeftScaleVal.setText(pct == 100 ? "100% (原厂)" : (pct + "%"));
                }

                @Override
                public void onStartTrackingTouch(SeekBar seekBar) {}

                @Override
                public void onStopTrackingTouch(SeekBar seekBar) {
                    if (mUpdatingUi) return;
                    int pct = 100 + seekBar.getProgress();
                    sendConfigUpdate(KEY_LEFT_SCALE_PCT, pct);
                    toast("左侧布局主窗缩放已设为 " + pct + "%");
                }
            }
        );

        mTvTopScaleVal = new TextView(this);
        mSbTopScale = addSliderRow(
            scaleCard,
            "上侧布局主窗缩放",
            "默认 108% 轻度放大，可减少左右灰边与底部空白（100% 为原厂）",
            mTvTopScaleVal, 100, 118, textPrimary, textSecondary, false, dividerColor,
            new SeekBar.OnSeekBarChangeListener() {
                @Override
                public void onProgressChanged(SeekBar seekBar, int progress, boolean fromUser) {
                    int pct = 100 + progress;
                    mTvTopScaleVal.setText(pct == 100 ? "100% (原厂)" : (pct + "%"));
                }

                @Override
                public void onStartTrackingTouch(SeekBar seekBar) {}

                @Override
                public void onStopTrackingTouch(SeekBar seekBar) {
                    if (mUpdatingUi) return;
                    int pct = 100 + seekBar.getProgress();
                    sendConfigUpdate(KEY_TOP_SCALE_PCT, pct);
                    toast("上侧布局主窗缩放已设为 " + pct + "%");
                }
            }
        );
        root.addView(scaleCard, cardParams());

        // App Appearance Card
        addSectionTitle(root, "外观与说明", textSecondary);
        LinearLayout appCard = makeCard(cardColor);

        mSwHideIcon = addSwitchRow(
            appCard,
            "隐藏桌面图标",
            "隐藏后仍可在 LSPosed 管理器模块页点击本模块进入设置",
            textPrimary, textSecondary, true, dividerColor,
            new CompoundButton.OnCheckedChangeListener() {
                @Override
                public void onCheckedChanged(CompoundButton buttonView, boolean isChecked) {
                    if (mUpdatingUi) return;
                    setLauncherIconHidden(isChecked);
                    toast(isChecked ? "已隐藏桌面图标" : "已显示桌面图标");
                }
            }
        );

        TextView guide = new TextView(this);
        guide.setText(
            "使用说明：\n" +
            "1. 在 LSPosed 中启用本模块，并勾选作用域：系统框架 (android)、系统界面 (com.android.systemui)、桌面 (com.bbk.launcher2)。\n" +
            "2. 重启手机（或软重启）使 Hook 生效。\n" +
            "3. 以上所有开关修改后实时生效并自动持久保存，无需重启。"
        );
        guide.setTextColor(textSecondary);
        guide.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f);
        guide.setLineSpacing(dp(3), 1f);
        LinearLayout.LayoutParams gLp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        gLp.topMargin = dp(12);
        appCard.addView(guide, gLp);
        root.addView(appCard, cardParams());

        setContentView(scroll);
    }

    @Override
    protected void onResume() {
        super.onResume();
        refreshState();
    }

    private void refreshState() {
        mUpdatingUi = true;
        try {
            boolean topBottom = getSecureInt(KEY_TOP_BOTTOM_PORTRAIT, 0) == 1;
            boolean hotRelay = getSecureInt(KEY_HOT_RELAY, 1) == 1;
            boolean outerGesture = getSecureInt(KEY_OUTER_GESTURE, 1) == 1;
            int leftScale = Math.max(100, Math.min(112, getSecureInt(KEY_LEFT_SCALE_PCT, 100)));
            int topScale = Math.max(100, Math.min(118, getSecureInt(KEY_TOP_SCALE_PCT, 108)));

            mSwTopBottom.setChecked(topBottom);
            mSwHotRelay.setChecked(hotRelay);
            mSwOuterGesture.setChecked(outerGesture);
            mSwHideIcon.setChecked(isLauncherIconHidden());
            mSbLeftScale.setProgress(leftScale - 100);
            mTvLeftScaleVal.setText(leftScale == 100 ? "100% (原厂)" : (leftScale + "%"));
            mSbTopScale.setProgress(topScale - 100);
            mTvTopScaleVal.setText(topScale == 100 ? "100% (原厂)" : (topScale + "%"));

            boolean active = isHookActiveThisBoot();
            if (active) {
                setBadge(mStatusBadge, "已激活",
                    mDark ? Color.parseColor("#153B2B") : Color.parseColor("#E6F7EE"),
                    mDark ? Color.parseColor("#34D399") : Color.parseColor("#0F9D58"));
                mStatusDesc.setText("SystemUI Hook 运行正常，当前外屏布局：" + (topBottom ? "小窗置顶（上下布局）" : "小窗在左侧（默认）") + "。修改开关即时生效。");
            } else {
                setBadge(mStatusBadge, "未检测到激活",
                    mDark ? Color.parseColor("#3B2814") : Color.parseColor("#FFF4E5"),
                    mDark ? Color.parseColor("#FBBF24") : Color.parseColor("#D97706"));
                mStatusDesc.setText("未收到 SystemUI 激活心跳。请确认已在 LSPosed 启用模块并勾选 android / com.android.systemui / com.bbk.launcher2 后重启。");
            }
        } finally {
            mUpdatingUi = false;
        }
    }

    private boolean isHookActiveThisBoot() {
        try {
            long recorded = Settings.Secure.getLong(getContentResolver(), KEY_HOOK_HEARTBEAT, 0L);
            if (recorded <= 0L) return false;
            long bootEpochMs = System.currentTimeMillis() - SystemClock.elapsedRealtime();
            return recorded >= (bootEpochMs - 60000L);
        } catch (Throwable ignored) {
            return false;
        }
    }

    private int getSecureInt(String key, int defVal) {
        try {
            return Settings.Secure.getInt(getContentResolver(), key, defVal);
        } catch (Throwable ignored) {
            return defVal;
        }
    }

    private void sendConfigUpdate(String key, int value) {
        Intent intent = new Intent(ACTION_UPDATE_CONFIG);
        intent.setPackage("com.android.systemui");
        intent.putExtra(EXTRA_KEY, key);
        intent.putExtra(EXTRA_VALUE, value);
        sendBroadcast(intent);

        if (KEY_TOP_BOTTOM_PORTRAIT.equals(key) && isHookActiveThisBoot()) {
            mStatusDesc.setText("SystemUI Hook 运行正常，当前外屏布局：" + (value == 1 ? "小窗置顶（上下布局）" : "小窗在左侧（默认）") + "。修改开关即时生效。");
        }
    }

    private boolean isLauncherIconHidden() {
        try {
            ComponentName cn = new ComponentName(this, LAUNCHER_ALIAS);
            int state = getPackageManager().getComponentEnabledSetting(cn);
            return state == PackageManager.COMPONENT_ENABLED_STATE_DISABLED;
        } catch (Throwable ignored) {
            return false;
        }
    }

    private void setLauncherIconHidden(boolean hide) {
        try {
            ComponentName cn = new ComponentName(this, LAUNCHER_ALIAS);
            int state = hide
                ? PackageManager.COMPONENT_ENABLED_STATE_DISABLED
                : PackageManager.COMPONENT_ENABLED_STATE_ENABLED;
            getPackageManager().setComponentEnabledSetting(cn, state, PackageManager.DONT_KILL_APP);
        } catch (Throwable ignored) {
        }
    }

    private void addSectionTitle(LinearLayout parent, String text, int color) {
        TextView tv = new TextView(this);
        tv.setText(text);
        tv.setTextColor(color);
        tv.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f);
        tv.setTypeface(Typeface.DEFAULT_BOLD);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(10);
        lp.bottomMargin = dp(8);
        lp.leftMargin = dp(4);
        parent.addView(tv, lp);
    }

    private LinearLayout makeCard(int bgColor) {
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setPadding(dp(16), dp(14), dp(16), dp(14));
        GradientDrawable gd = new GradientDrawable();
        gd.setColor(bgColor);
        gd.setCornerRadius(dp(18));
        card.setBackground(gd);
        return card;
    }

    private LinearLayout.LayoutParams cardParams() {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.bottomMargin = dp(12);
        return lp;
    }

    private Switch addSwitchRow(
            LinearLayout card,
            String titleStr,
            String descStr,
            int titleColor,
            int descColor,
            boolean withDivider,
            int dividerColor,
            CompoundButton.OnCheckedChangeListener listener) {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setPadding(0, dp(6), 0, dp(6));

        LinearLayout textBox = new LinearLayout(this);
        textBox.setOrientation(LinearLayout.VERTICAL);
        LinearLayout.LayoutParams tbLp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        tbLp.rightMargin = dp(12);

        TextView tvTitle = new TextView(this);
        tvTitle.setText(titleStr);
        tvTitle.setTextColor(titleColor);
        tvTitle.setTextSize(TypedValue.COMPLEX_UNIT_SP, 15);
        tvTitle.setTypeface(Typeface.DEFAULT_BOLD);
        textBox.addView(tvTitle);

        TextView tvDesc = new TextView(this);
        tvDesc.setText(descStr);
        tvDesc.setTextColor(descColor);
        tvDesc.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12);
        tvDesc.setLineSpacing(dp(2), 1f);
        LinearLayout.LayoutParams dLp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        dLp.topMargin = dp(3);
        textBox.addView(tvDesc, dLp);

        row.addView(textBox, tbLp);

        Switch sw = new Switch(this);
        sw.setOnCheckedChangeListener(listener);
        row.addView(sw);

        card.addView(row);

        if (withDivider) {
            View div = new View(this);
            div.setBackgroundColor(dividerColor);
            LinearLayout.LayoutParams divLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 1);
            divLp.topMargin = dp(8);
            divLp.bottomMargin = dp(8);
            card.addView(div, divLp);
        }
        return sw;
    }

    private SeekBar addSliderRow(
            LinearLayout card,
            String titleStr,
            String descStr,
            TextView valView,
            int minVal,
            int maxVal,
            int titleColor,
            int descColor,
            boolean withDivider,
            int dividerColor,
            SeekBar.OnSeekBarChangeListener listener) {
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(0, dp(4), 0, dp(4));

        LinearLayout head = new LinearLayout(this);
        head.setOrientation(LinearLayout.HORIZONTAL);
        head.setGravity(Gravity.CENTER_VERTICAL);

        TextView tvTitle = new TextView(this);
        tvTitle.setText(titleStr);
        tvTitle.setTextColor(titleColor);
        tvTitle.setTextSize(TypedValue.COMPLEX_UNIT_SP, 15);
        tvTitle.setTypeface(Typeface.DEFAULT_BOLD);
        head.addView(tvTitle, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        valView.setTextColor(mDark ? Color.parseColor("#818CF8") : Color.parseColor("#4338CA"));
        valView.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13);
        valView.setTypeface(Typeface.DEFAULT_BOLD);
        head.addView(valView);
        box.addView(head);

        TextView tvDesc = new TextView(this);
        tvDesc.setText(descStr);
        tvDesc.setTextColor(descColor);
        tvDesc.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12);
        tvDesc.setLineSpacing(dp(2), 1f);
        LinearLayout.LayoutParams dLp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        dLp.topMargin = dp(3);
        dLp.bottomMargin = dp(8);
        box.addView(tvDesc, dLp);

        SeekBar sb = new SeekBar(this);
        sb.setMax(maxVal - minVal);
        sb.setOnSeekBarChangeListener(listener);
        box.addView(sb, new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        card.addView(box);

        if (withDivider) {
            View div = new View(this);
            div.setBackgroundColor(dividerColor);
            LinearLayout.LayoutParams divLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, 1);
            divLp.topMargin = dp(10);
            divLp.bottomMargin = dp(10);
            card.addView(div, divLp);
        }
        return sb;
    }

    private void setBadge(TextView tv, String text, int bg, int fg) {
        tv.setText(text);
        tv.setTextColor(fg);
        GradientDrawable gd = new GradientDrawable();
        gd.setColor(bg);
        gd.setCornerRadius(dp(99));
        tv.setBackground(gd);
    }

    private void toast(String msg) {
        Toast.makeText(this, msg, Toast.LENGTH_SHORT).show();
    }

    private int dp(int v) {
        return Math.round(TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics()));
    }
}
