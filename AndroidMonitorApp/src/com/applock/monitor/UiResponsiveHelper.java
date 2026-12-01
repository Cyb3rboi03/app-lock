package com.applock.monitor;

import android.app.Activity;
import android.graphics.Insets;
import android.os.Build;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowInsets;
import android.widget.FrameLayout;

public final class UiResponsiveHelper {
    private UiResponsiveHelper() {}

    public static void applyEdgeToEdgeInsets(final View targetView) {
        if (targetView == null) return;
        final int baseLeft = targetView.getPaddingLeft();
        final int baseTop = targetView.getPaddingTop();
        final int baseRight = targetView.getPaddingRight();
        final int baseBottom = targetView.getPaddingBottom();

        targetView.setOnApplyWindowInsetsListener((v, insets) -> {
            int insetLeft;
            int insetTop;
            int insetRight;
            int insetBottom;

            if (Build.VERSION.SDK_INT >= 30) {
                Insets bars = insets.getInsets(
                    WindowInsets.Type.systemBars()
                        | WindowInsets.Type.displayCutout()
                        | WindowInsets.Type.ime()
                );
                insetLeft = bars.left;
                insetTop = bars.top;
                insetRight = bars.right;
                insetBottom = bars.bottom;
            } else {
                @SuppressWarnings("deprecation")
                int oldLeft = insets.getSystemWindowInsetLeft();
                @SuppressWarnings("deprecation")
                int oldTop = insets.getSystemWindowInsetTop();
                @SuppressWarnings("deprecation")
                int oldRight = insets.getSystemWindowInsetRight();
                @SuppressWarnings("deprecation")
                int oldBottom = insets.getSystemWindowInsetBottom();
                insetLeft = oldLeft;
                insetTop = oldTop;
                insetRight = oldRight;
                insetBottom = oldBottom;
            }

            v.setPadding(
                baseLeft + insetLeft,
                baseTop + insetTop,
                baseRight + insetRight,
                baseBottom + insetBottom
            );
            return insets;
        });

        targetView.requestApplyInsets();
    }

    public static void capContentWidth(Activity activity, View contentRoot, int maxWidthDp) {
        if (activity == null || contentRoot == null) return;
        float density = activity.getResources().getDisplayMetrics().density;
        int screenWidthPx = activity.getResources().getDisplayMetrics().widthPixels;
        int maxWidthPx = Math.round(maxWidthDp * density);

        ViewGroup.LayoutParams rawLp = contentRoot.getLayoutParams();
        if (rawLp instanceof FrameLayout.LayoutParams) {
            FrameLayout.LayoutParams lp = (FrameLayout.LayoutParams) rawLp;
            if (screenWidthPx > maxWidthPx) {
                lp.width = maxWidthPx;
                lp.gravity = Gravity.CENTER_HORIZONTAL;
            } else {
                lp.width = ViewGroup.LayoutParams.MATCH_PARENT;
            }
            contentRoot.setLayoutParams(lp);
        }
    }

    public static boolean isCompactPhone(Activity activity) {
        if (activity == null) return false;
        float density = activity.getResources().getDisplayMetrics().density;
        float widthDp = activity.getResources().getDisplayMetrics().widthPixels / Math.max(density, 1f);
        return widthDp < 380f;
    }
}
