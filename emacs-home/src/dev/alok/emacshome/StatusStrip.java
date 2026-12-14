package dev.alok.emacshome;

import android.content.Context;
import android.graphics.PixelFormat;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.os.Handler;
import android.provider.Settings;
import android.text.TextUtils;
import android.util.Log;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.view.WindowManager;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.TextView;

/**
 * The BOOX's clock, in place of the phone's island: the phone's tiny mark
 * (ring: nothing clocked, two bars: paused, dot: running, with the minutes)
 * in the middle of the status bar, and a tap opens a card of the clock's
 * buttons under it.  Nothing moves -- every frame of an animation is a
 * refresh on e-ink -- and it changes once a minute at most.  Its white
 * backing is unseen on a white status bar and keeps it readable on a black
 * one (Emacs's).
 *
 * Above the status bar only as an accessibility overlay (IslandAccess); an
 * app overlay sits under it, so without the service it is hidden.
 */
final class StatusStrip {
    private static final int INK = 0xFF000000, PAPER = 0xFFFFFFFF, GREY = 0xFF555555;

    private final FloatService svc;
    private final Handler main;
    private final Mark mark = new Mark();
    private WindowManager wm;
    private Context ui;
    private LinearLayout line;
    private TextView minutes;
    private LinearLayout card;
    private String shown;
    private final Runnable autoClose = this::closeCard;

    StatusStrip(FloatService svc, Handler main) {
        this.svc = svc;
        this.main = main;
        mark.colors(INK, INK);
    }

    /** (Re)add the mark in the best window we may have. */
    void attach() {
        detach();
        IslandAccess access = IslandAccess.instance;
        if (access == null && !Settings.canDrawOverlays(svc)) return;
        ui = access != null ? access : svc;
        wm = ui.getSystemService(WindowManager.class);
        int type = access != null ? WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY
                                  : WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY;
        int h = statusBarHeight() - dp(6);
        line = new LinearLayout(ui);
        line.setOrientation(LinearLayout.HORIZONTAL);
        line.setGravity(Gravity.CENTER);
        line.setPadding(dp(6), 0, dp(6), 0);
        GradientDrawable backing = new GradientDrawable();
        backing.setColor(PAPER);
        backing.setCornerRadius(h / 2f);
        line.setBackground(backing);
        ImageView markView = new ImageView(ui);
        markView.setImageDrawable(mark);
        int m = h - dp(4);
        line.addView(markView, new LinearLayout.LayoutParams(m, m));
        minutes = new TextView(ui);
        minutes.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14);
        minutes.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        minutes.setTextColor(INK);
        minutes.setPadding(dp(4), 0, dp(2), 0);
        line.addView(minutes, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT));
        line.setOnClickListener(v -> { if (card == null) openCard(); else closeCard(); });
        WindowManager.LayoutParams lp = new WindowManager.LayoutParams(h, h, type,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                        | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
                        | WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
                PixelFormat.TRANSLUCENT);
        lp.gravity = Gravity.TOP | Gravity.CENTER_HORIZONTAL;
        lp.y = dp(3);
        lp.setTitle("EmacsHomeStatus");
        try {
            wm.addView(line, lp);
        } catch (Exception e) {
            Log.w("EmacsHome", "status mark", e);
            line = null;
            return;
        }
        shown = null;
        update();
    }

    void detach() {
        closeCard();
        if (line != null) {
            try { wm.removeView(line); } catch (Exception e) { /* gone */ }
            line = null;
        }
    }

    /** The mark and minutes, from the clock; redrawn only when they change. */
    void update() {
        if (line == null) return;
        Mark.Kind kind = svc.clocked ? Mark.Kind.CLOCKED
                       : !svc.task.isEmpty() ? Mark.Kind.PAUSED : Mark.Kind.IDLE;
        String text = svc.clocked ? svc.elapsed() : "";
        String state = kind + text;
        if (state.equals(shown)) return;
        shown = state;
        mark.set(kind);
        minutes.setText(text);
        minutes.setVisibility(text.isEmpty() ? View.GONE : View.VISIBLE);
        // A window set to wrap its content grows but never shrinks: set its width.
        WindowManager.LayoutParams lp = (WindowManager.LayoutParams) line.getLayoutParams();
        int width = lp.height + dp(8) + (text.isEmpty() ? 0
                : (int) minutes.getPaint().measureText(text) + minutes.getPaddingLeft()
                  + minutes.getPaddingRight() + dp(4));
        if (lp.width != width) {
            lp.width = width;
            try { wm.updateViewLayout(line, lp); } catch (Exception e) { /* gone */ }
        }
    }

    private void openCard() {
        if (line == null) return;
        int pad = dp(18);
        card = new LinearLayout(ui);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setPadding(pad, pad, pad, pad);
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(PAPER);
        bg.setStroke(dp(2), INK);
        bg.setCornerRadius(dp(14));
        card.setBackground(bg);

        boolean paused = !svc.clocked && !svc.task.isEmpty();
        TextView title = text(20, INK, true);
        title.setText(svc.task.isEmpty() ? "Nothing clocked" : svc.task);
        title.setMaxLines(3);
        title.setEllipsize(TextUtils.TruncateAt.END);
        card.addView(title);
        TextView sub = text(15, GREY, false);
        sub.setText(svc.clocked ? svc.elapsed() + " so far" : paused ? "Paused" : "Start something");
        sub.setPadding(0, dp(4), 0, dp(14));
        card.addView(sub);

        LinearLayout row = new LinearLayout(ui);
        row.setOrientation(LinearLayout.HORIZONTAL);
        String[][] buttons = svc.clocked ? new String[][] {{"Pause", "pause"}, {"Done", "done"}, {"Cancel", "cancel"}}
                           : paused ? new String[][] {{"Resume", "resume"}, {"Flow", "flow"}, {"Clock in", "clockin"}}
                           : new String[][] {{"Flow", "flow"}, {"Clock in", "clockin"}};
        for (String[] b : buttons) row.addView(button(b[0], b[1]));
        card.addView(row);

        card.setOnTouchListener((v, e) -> {
            if (e.getActionMasked() == MotionEvent.ACTION_OUTSIDE) { closeCard(); return true; }
            return false;
        });
        int width = Math.min(svc.getResources().getDisplayMetrics().widthPixels - dp(48), dp(560));
        WindowManager.LayoutParams lp = new WindowManager.LayoutParams(width,
                WindowManager.LayoutParams.WRAP_CONTENT,
                ((WindowManager.LayoutParams) line.getLayoutParams()).type,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                        | WindowManager.LayoutParams.FLAG_WATCH_OUTSIDE_TOUCH
                        | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
                PixelFormat.TRANSLUCENT);
        lp.gravity = Gravity.TOP | Gravity.CENTER_HORIZONTAL;
        lp.y = statusBarHeight() + dp(6);
        lp.setTitle("EmacsHomeStatusCard");
        try {
            wm.addView(card, lp);
        } catch (Exception e) {
            Log.w("EmacsHome", "status card", e);
            card = null;
            return;
        }
        main.postDelayed(autoClose, 10_000);
    }

    void closeCard() {
        main.removeCallbacks(autoClose);
        if (card != null) {
            try { wm.removeView(card); } catch (Exception e) { /* gone */ }
            card = null;
        }
    }

    private TextView button(String label, String action) {
        TextView b = text(17, INK, true);
        b.setText(label);
        b.setGravity(Gravity.CENTER);
        b.setPadding(dp(18), dp(12), dp(18), dp(12));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(PAPER);
        bg.setStroke(dp(2), INK);
        bg.setCornerRadius(dp(10));
        b.setBackground(bg);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f);
        lp.setMarginEnd(dp(10));
        b.setLayoutParams(lp);
        b.setOnClickListener(v -> { closeCard(); svc.act(action); });
        return b;
    }

    private TextView text(int sp, int color, boolean bold) {
        TextView t = new TextView(ui);
        t.setTextSize(TypedValue.COMPLEX_UNIT_SP, sp);
        t.setTextColor(color);
        if (bold) t.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        return t;
    }

    private int statusBarHeight() {
        int id = svc.getResources().getIdentifier("status_bar_height", "dimen", "android");
        return id > 0 ? svc.getResources().getDimensionPixelSize(id) : dp(24);
    }

    private int dp(int v) { return Math.round(v * svc.getResources().getDisplayMetrics().density); }
}
