package dev.alok.emacshome;

import android.animation.Animator;
import android.animation.AnimatorListenerAdapter;
import android.animation.ArgbEvaluator;
import android.animation.ValueAnimator;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.app.usage.UsageEvents;
import android.app.usage.UsageStatsManager;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.graphics.PixelFormat;
import android.graphics.Rect;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.hardware.display.DisplayManager;
import android.os.Build;
import android.os.FileObserver;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.provider.Settings;
import android.text.TextUtils;
import android.view.Display;
import android.view.DisplayCutout;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.view.WindowManager;
import android.view.animation.DecelerateInterpolator;
import android.view.animation.OvershootInterpolator;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.TextView;
import java.io.File;
import java.io.FileOutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * The floating clock: an island round the camera hole showing the org clock,
 * which grows into a card with the task and its buttons when tapped; the
 * same in an ongoing notification.
 * Emacs writes clock.tsv from its clock hooks and we watch it; buttons go
 * back through emacsclient to `emacs-home-clock-action'.  While running it
 * also logs every app that comes to the foreground into foreground.tsv, and
 * the presses Emacs never hears about (opening the island, Lock) into the
 * phone's usage log (usage-log.el).
 */
public class FloatService extends Service {
    private static final String CHANNEL = "clock";
    private static final File CLOCK = new File(Catalog.DIR, "clock.tsv");
    /** What the card offers, written by Emacs (island.el): now/person/with/back lines. */
    private static final File ISLAND = new File(Catalog.DIR, "island.tsv");
    /** Each tap on the card, with when it was made: Emacs drains it (island-drain). */
    private static final File QUEUE = new File(Catalog.DIR, "island-queue.tsv");
    // Voice: Emacs writes voice-ask when its toolbar's Voice button is
    // pressed, and voice-said.tsv for what a voice command did, which the
    // island says (from the island, Emacs is not on screen).
    private static final File VOICE_ASK = new File(Catalog.DIR, "voice-ask");
    private static final File VOICE_SAID = new File(Catalog.DIR, "voice-said.tsv");
    // "Did you mean ...?": Emacs writes the question here when it nearly
    // understood, and empties it once answered.  It comes down out of the
    // island to the middle of the screen (AskCard) with Yes and No, and the
    // island listens for the answer; a tap answers as saying it would.
    private static final File VOICE_CONFIRM = new File(Catalog.DIR, "voice-confirm.tsv");
    // In org, so it syncs to the Mac and is backed up; read by day-log.el.
    // Named for the machine, as Emacs names its logs: the phone and the BOOX
    // must not write one synced file.
    private static final String HOST = "ONYX".equals(Build.MANUFACTURER) ? "boox" : "localhost";
    private static final File FOREGROUND = new File("/sdcard/org/logs/foreground_" + HOST + ".tsv");
    // usage-log.el's file for this machine: Emacs's `system-name' here is
    // "localhost".  We share Emacs's user, so its storage access too.
    private static final File USAGE = new File("/sdcard/org/logs/usage_log_" + HOST + ".tsv");

    private final Handler main = new Handler(Looper.getMainLooper());
    private final ExecutorService bg = Executors.newSingleThreadExecutor();
    private WindowManager wm;
    private Context ui;               // IslandAccess when enabled, else this
    // The island: one window round the camera hole, collapsed or grown.
    private LinearLayout island, details, buttons;
    private WindowManager.LayoutParams lp;
    private GradientDrawable shape;
    private TextView minutes, title, sub;
    private final Mark mark = new Mark();
    private ImageView markView;
    private int pillH, cardW, gapW;   // collapsed height; grown width; camera gap
    private float open;               // 0 collapsed .. 1 grown, mid-morph between
    private boolean opening;
    private ValueAnimator morph;
    private final Runnable autoHide = () -> setOpen(false);
    private FileObserver observer;
    private Widgets widgets;

    // The island's voice: it grows in place into what it hears, then what
    // was done, and shrinks back -- one place for all of it, no toasts.
    private enum Voice { OFF, LISTENING, THINKING, RESULT }
    private Voice voice = Voice.OFF;
    private Hear hear;                // the utterance being heard
    private String hearing;           // where it goes: island, toolbar, field, keyboard
    private long held;                // when the long press began (hold to talk)
    private FrameLayout leftBox, rightBox;
    private VoiceBars bars;
    private TextView check, close, words;
    private LinearLayout wordsRow;
    private AskCard ask;
    private boolean askListened;      // the question card has listened by itself since your last press
    private long lastSpoke;           // when the island last heard words
    private final Runnable voiceAway = this::voiceOff;

    // Locked: shrunk to a dot that touches pass through (games), until
    // Emacs is back in front -- Home, or the foreground log seeing it.
    private volatile boolean locked;
    boolean clocked;             // these three are read by StatusStrip too
    long start;          // epoch seconds, when clocked
    String task = "";    // clocked task, or the last one when idle
    // From island.tsv: tasks to clock into, recent people, who you're with,
    // and what "Back" returns to.  Each String[] is {id, title, hint}.
    private final java.util.ArrayList<String[]> nowTasks = new java.util.ArrayList<>();
    private final java.util.ArrayList<String[]> people = new java.util.ArrayList<>();
    private String[] with, back;
    private LinearLayout nowList, withRow;
    private String question;     // Emacs's "did you mean", while open

    private long usageSince = System.currentTimeMillis();
    private String lastForeground;

    /** The BOOX: no camera to wrap and an e-ink screen that ghosts every
     *  animation, so no island; the rest (logs, alarms, unlock) still runs. */
    static final boolean EINK = "ONYX".equals(Build.MANUFACTURER);
    /** The BOOX's clock instead: a line in the status bar (EINK only). */
    private StatusStrip strip;

    @Override public IBinder onBind(Intent i) { return null; }

    @Override
    public void onCreate() {
        super.onCreate();
        getSystemService(NotificationManager.class).createNotificationChannel(
                new NotificationChannel(CHANNEL, "Clock", NotificationManager.IMPORTANCE_LOW));
        readClock();
        readIsland();
        startForeground(1, notification());
        if (EINK) { strip = new StatusStrip(this, main); strip.attach(); }
        else if (Settings.canDrawOverlays(this)) addOverlay();
        observer = new FileObserver(Catalog.DIR.getPath(),
                                    FileObserver.CLOSE_WRITE | FileObserver.MOVED_TO) {
            @Override public void onEvent(int event, String path) {
                if (CLOCK.getName().equals(path) || ISLAND.getName().equals(path))
                    main.post(FloatService.this::refresh);
                if (Widgets.WANTED.getName().equals(path)) main.post(widgets::sync);
                if (Reminders.FILE.getName().equals(path)) bg.execute(() -> Reminders.schedule(FloatService.this));
                if (VOICE_ASK.getName().equals(path)) main.post(() -> listen("toolbar"));
                if (VOICE_SAID.getName().equals(path)) bg.execute(FloatService.this::toastSaid);
                if (VOICE_CONFIRM.getName().equals(path)) bg.execute(FloatService.this::readQuestion);
            }
        };
        observer.startWatching();
        // The screen going off is the end of anything being said: never a microphone left on.
        registerReceiver(screenOff, new android.content.IntentFilter(Intent.ACTION_SCREEN_OFF));
        registerReceiver(unlocked, new android.content.IntentFilter(Intent.ACTION_USER_PRESENT));
        if (EINK) {
            android.content.IntentFilter f = new android.content.IntentFilter(BRIDGE_SYNCING);
            f.addAction(BRIDGE_SYNCED);
            registerReceiver(bridge, f);
        }
        bg.execute(() -> Reminders.schedule(this));  // alarms don't outlive a reboot
        // Restarted: Android may have stopped binding the island's accessibility
        // service, leaving the island under the status bar, deaf to taps.
        main.postDelayed(() -> bg.execute(() -> IslandAccess.heal(this)), 4_000);
        widgets = new Widgets(this, main);
        widgets.start();
        main.post(tick);
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int id) {
        String action = intent == null ? null : intent.getStringExtra("action");
        if (action != null) act(action);
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        main.removeCallbacks(tick);
        if (observer != null) observer.stopWatching();
        try { unregisterReceiver(screenOff); } catch (Exception e) { /* not registered */ }
        try { unregisterReceiver(unlocked); } catch (Exception e) { /* not registered */ }
        try { unregisterReceiver(bridge); } catch (Exception e) { /* not registered */ }
        if (widgets != null) widgets.stop();
        if (island != null) wm.removeView(island);
        if (strip != null) strip.detach();
        super.onDestroy();
    }

    /** Every 30s: the pill's minutes, and who has been in the foreground. */
    private final Runnable tick = new Runnable() {
        @Override public void run() {
            updateIsland();
            if (strip != null) strip.update();
            bg.execute(FloatService.this::logForeground);
            main.postDelayed(this, locked ? 10_000 : 30_000);
        }
    };

    private final android.content.BroadcastReceiver screenOff = new android.content.BroadcastReceiver() {
        @Override public void onReceive(Context c, Intent i) {
            if (hear != null) { hear.cancel(); hear = null; }
            if (voice != Voice.OFF) voiceOff();
        }
    };

    /** Unlocked: the first time from 3am on, Emacs comes forward with the
     *  morning ritual (morning-ritual.el says what it opens, and whether
     *  today's has run). */
    private final android.content.BroadcastReceiver unlocked = new android.content.BroadcastReceiver() {
        @Override public void onReceive(Context c, Intent i) {
            if (!EINK) { bg.execute(FloatService.this::morning); return; }
            // The BOOX syncs only now and then: Boox Bridge starts a sync on
            // an unlock when its last is over 3 hours old.  Wait for it, so
            // what the phone did today (Hacker News read, review written)
            // counts here; with none starting, what's here is fresh enough.
            main.postDelayed(() -> {
                if (!syncing) bg.execute(FloatService.this::fresh);
                else main.postDelayed(staleSync, 7 * 60_000);
            }, 4_000);
        }
    };

    /** Boox Bridge's sync sessions, start and end (the BOOX). */
    static final String BRIDGE_SYNCING = "local.boox.bridge.SYNCING", BRIDGE_SYNCED = "local.boox.bridge.SYNCED";
    private volatile boolean syncing;
    private final android.content.BroadcastReceiver bridge = new android.content.BroadcastReceiver() {
        @Override public void onReceive(Context c, Intent i) {
            if (BRIDGE_SYNCING.equals(i.getAction())) { syncing = true; return; }
            syncing = false;
            main.removeCallbacks(staleSync);
            // How it went, for Emacs to say if you asked for it (boox-sync-now).
            String line = i.getStringExtra("line") == null ? "" : i.getStringExtra("line");
            String form = "(when (fboundp 'boox-sync-done) (boox-sync-done "
                    + (i.getBooleanExtra("ok", false) ? "t" : "nil") + " \""
                    + line.replace("\\", "\\\\").replace("\"", "\\\"") + "\"))";
            bg.execute(() -> Emacs.eval(FloatService.this, form));
            // Only with someone there to see it: a sync at screen off waits for the unlock.
            if (getSystemService(android.os.PowerManager.class).isInteractive())
                bg.execute(FloatService.this::fresh);
        }
    };
    /** A sync that never said it ended. */
    private final Runnable staleSync = () -> {
        if (syncing) { syncing = false; bg.execute(this::fresh); }
    };

    /** The BOOX's notes are as fresh as they get: what is once a day for all
     *  devices, if none has done it yet (emacs-home-synced). */
    private void fresh() {
        String due = Emacs.evalReply(this, "(and (fboundp 'morning-ritual-due-p) (morning-ritual-due-p))");
        if ("t".equals(due)) {
            Intent emacs = getPackageManager().getLaunchIntentForPackage(Emacs.PACKAGE);
            if (emacs != null) startActivity(emacs.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
        }
        Emacs.eval(this, "(when (fboundp 'emacs-home-synced) (emacs-home-synced))");
    }

    private void morning() {
        String due = Emacs.evalReply(this, "(and (fboundp 'morning-ritual-due-p) (morning-ritual-due-p))");
        if (!"t".equals(due)) return;
        Intent emacs = getPackageManager().getLaunchIntentForPackage(Emacs.PACKAGE);
        if (emacs != null) startActivity(emacs.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
        Emacs.eval(this, "(morning-ritual-run)");
    }

    void act(String action) {
        if (action.equals("voice-keyboard")) { listen("keyboard"); return; }
        if (action.equals("voice-yes")) { answer("yes"); return; }
        if (action.equals("voice-no")) { answer("no"); return; }
        if (action.equals("lock")) { press("island-lock"); lock(); return; }
        if (action.equals("unlock")) { unlock(); return; }
        if (action.equals("reattach")) { reattach(); return; }
        // Done, Flow and Clock in prompt in the minibuffer, so they need Emacs on screen.
        if (action.equals("done") || action.equals("flow") || action.equals("clockin")) {
            Intent emacs = getPackageManager().getLaunchIntentForPackage(Emacs.PACKAGE);
            if (emacs != null) startActivity(emacs.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
        }
        setOpen(false);
        if (strip != null) strip.closeCard();
        bg.execute(() -> Emacs.eval(this, "(emacs-home-clock-action '" + action + ")"));
    }

    private void readIsland() {
        nowTasks.clear();
        people.clear();
        with = null;
        back = null;
        try {
            for (String line : new String(Files.readAllBytes(ISLAND.toPath()), StandardCharsets.UTF_8).split("\n")) {
                String[] f = line.split("\t", -1);
                if (f.length < 3) continue;
                String[] item = {f[1], f[2], f.length > 3 ? f[3] : ""};
                switch (f[0]) {
                    case "now": nowTasks.add(item); break;
                    case "person": people.add(item); break;
                    case "with": with = item; break;
                    case "back": back = item; break;
                }
            }
        } catch (Exception e) { /* no file yet: nothing to offer */ }
    }

    /**
     * A tap on the card: queued with the moment it was made, shown at once,
     * then Emacs is asked to do the queue.  If Emacs is busy or not running
     * the tap waits in the file and is done at its own time later.
     */
    private void tap(String action, String arg, String label) {
        String line = System.currentTimeMillis() + "\t" + action + "\t" + (arg == null ? "" : arg) + "\n";
        try (FileOutputStream f = new FileOutputStream(QUEUE, true)) {
            f.write(line.getBytes(StandardCharsets.UTF_8));
        } catch (Exception e) {
            android.util.Log.w("EmacsHome", "island queue", e);
        }
        press("island-" + action);
        long now = System.currentTimeMillis() / 1000;
        switch (action) {
            case "go": clocked = true; task = label; start = now; break;
            case "with": with = (with != null && with[0].equals(arg)) ? null : new String[] {arg, label, ""};
                         if (!clocked && with != null) { clocked = true; task = label; start = now; }
                         break;
            case "cameup": if (clocked && back == null) back = new String[] {"", task, ""};
                           clocked = true; start = now;
                           task = "Came up " + new SimpleDateFormat("HH:mm", Locale.US).format(new Date());
                           break;
            case "back": if (back != null) { task = back[1]; start = now; } back = null; break;
        }
        setOpen(false);
        updateIsland();
        bg.execute(() -> Emacs.eval(this, "(island-drain-soon)"));
    }

    /** One task in the card's list: its title, and a hint (a time, "late", its project). */
    private View nowRow(String[] t) {
        LinearLayout row = new LinearLayout(ui);
        row.setGravity(Gravity.CENTER_VERTICAL);
        TextView name = text(15, "sans-serif");
        name.setText(t[1]);
        name.setSingleLine(true);
        name.setEllipsize(TextUtils.TruncateAt.END);
        name.setTextColor(onSurface());
        TextView hint = text(12, "sans-serif");
        hint.setText(t[2]);
        hint.setSingleLine(true);
        hint.setTextColor(t[2].equals("late") ? 0xFFE57373 : muted());
        hint.setPadding(dp(10), 0, 0, 0);
        row.addView(name, new LinearLayout.LayoutParams(0, -2, 1f));
        row.addView(hint, new LinearLayout.LayoutParams(-2, -2));
        row.setLayoutParams(new LinearLayout.LayoutParams(-1, dp(42)));
        row.setOnClickListener(v -> tap("go", t[0], t[1]));
        return row;
    }

    /** A person: tap to be with them (again to end it). */
    private TextView personChip(String[] p, boolean isWith) {
        String first = p[1].split(" ")[0];
        TextView t = chip(isWith ? "With " + first + "  \u2715" : first, null);
        t.setOnClickListener(v -> tap("with", p[0], p[1]));
        if (isWith) {
            GradientDrawable bg = new GradientDrawable();
            bg.setColor(accent());
            bg.setCornerRadius(dp(18));
            t.setBackground(bg);
            t.setTextColor(surface());
        }
        return t;
    }

    /** clock.tsv is one line: clocked|idle TAB start-epoch TAB task. */
    private void readClock() {
        try {
            String[] f = new String(Files.readAllBytes(CLOCK.toPath()), StandardCharsets.UTF_8)
                    .trim().split("\t", 3);
            clocked = f[0].equals("clocked");
            start = Long.parseLong(f[1]);
            task = f.length > 2 ? f[2] : "";
        } catch (Exception e) {
            clocked = false;
            task = "";
        }
    }

    private void refresh() {
        readClock();
        readIsland();
        updateIsland();
        if (strip != null) strip.update();
        getSystemService(NotificationManager.class).notify(1, notification());
    }

    String elapsed() {
        long m = Math.max(0, System.currentTimeMillis() / 1000 - start) / 60;
        return m < 60 ? m + "m" : String.format(Locale.US, "%dh%02d", m / 60, m % 60);
    }

    // ---- notification ---------------------------------------------------

    private Notification notification() {
        Notification.Builder b = new Notification.Builder(this, CHANNEL)
                .setSmallIcon(android.R.drawable.ic_menu_recent_history)
                .setOngoing(true)
                .setOnlyAlertOnce(true);
        if (clocked) {
            b.setContentTitle(task)
             .setWhen(start * 1000).setUsesChronometer(true).setShowWhen(true)
             .addAction(action("Pause", "pause"))
             .addAction(action("Done", "done"))
             .addAction(action("Cancel", "cancel"));
        } else {
            b.setContentTitle("No clock")
             .setContentText(task.isEmpty() ? null : "Last: " + task)
             .setShowWhen(false)
             .addAction(action("Resume", "resume"))
             .addAction(action("Clock in", "clockin"))
             .addAction(action("Flow", "flow"));
        }
        return b.build();
    }

    private Notification.Action action(String label, String action) {
        Intent i = new Intent(this, FloatService.class).putExtra("action", action);
        PendingIntent p = PendingIntent.getService(this, action.hashCode(), i,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        return new Notification.Action.Builder(null, label, p).build();
    }

    // ---- the island round the camera hole ----------------------------------

    private int dp(int v) { return Math.round(v * getResources().getDisplayMetrics().density); }

    private boolean dark() {
        return (getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK)
               == Configuration.UI_MODE_NIGHT_YES;
    }

    // The collapsed island is black in either theme -- the camera hole is
    // part of it.  The grown card takes the system theme's Material You colours.
    // Before Android 12 (the BOOX's 11) there are none: greys instead.
    private int you(int id, int grey) { return Build.VERSION.SDK_INT >= 31 ? getColor(id) : grey; }
    private int surface() { return dark() ? you(android.R.color.system_neutral1_900, 0xFF1B1B1B)
                                          : you(android.R.color.system_neutral1_10, 0xFFFBFBFB); }
    private int onSurface() { return dark() ? you(android.R.color.system_neutral1_50, 0xFFF0F0F0)
                                            : you(android.R.color.system_neutral1_900, 0xFF1B1B1B); }
    private int muted() { return dark() ? you(android.R.color.system_neutral2_300, 0xFFB0B0B0)
                                        : you(android.R.color.system_neutral2_600, 0xFF5E5E5E); }
    private int accent() { return dark() ? you(android.R.color.system_accent1_200, 0xFFFFFFFF)
                                         : you(android.R.color.system_accent1_600, 0xFF000000); }
    private int pillAccent() { return you(android.R.color.system_accent1_200, 0xFFFFFFFF); }

    @Override
    public void onConfigurationChanged(Configuration c) {
        super.onConfigurationChanged(c);
        updateIsland();               // light/dark switched: recolour
    }

    /** The camera hole at the top centre, or a notional one if there's none.
     *  Its bounding rect runs from the screen's edge; the hole is the bottom
     *  of it, as tall as it is wide. */
    private Rect cutout() {
        DisplayCutout c = getSystemService(DisplayManager.class)
                .getDisplay(Display.DEFAULT_DISPLAY).getCutout();
        if (c != null && !c.getBoundingRectTop().isEmpty()) {
            Rect r = c.getBoundingRectTop();
            return new Rect(r.left, Math.max(0, r.bottom - r.width()), r.right, r.bottom);
        }
        int mid = getResources().getDisplayMetrics().widthPixels / 2;
        return new Rect(mid - dp(12), dp(10), mid + dp(12), dp(34));
    }

    /** Take the island down and put it back up, in whichever window we may. */
    private void reattach() {
        if (island == null) {
            if (EINK) { if (strip != null) strip.attach(); return; }
            if (Settings.canDrawOverlays(this) || IslandAccess.instance != null) addOverlay();
            return;
        }
        if (morph != null) morph.cancel();
        // Not isAttachedToWindow(): just after addView it isn't yet, and the
        // first window would be left behind under the second.
        try { wm.removeView(island); } catch (IllegalArgumentException x) { /* gone */ }
        island = null;
        opening = false;
        open = 0f;
        addOverlay();
    }

    private TextView text(float size, String family) {
        TextView t = new TextView(ui);
        t.setTextSize(size);
        t.setTypeface(Typeface.create(family, Typeface.NORMAL));
        t.setSingleLine(true);
        t.setEllipsize(TextUtils.TruncateAt.END);
        t.setIncludeFontPadding(false);
        return t;
    }

    private void addOverlay() {
        // Above the status bar if IslandAccess is on; under it otherwise.
        IslandAccess access = IslandAccess.instance;
        ui = access != null ? access : this;
        wm = ui.getSystemService(WindowManager.class);
        Rect hole = cutout();
        pillH = Math.max(dp(26), hole.height() + dp(4));
        gapW = hole.width() + dp(8);
        cardW = Math.min(getResources().getDisplayMetrics().widthPixels - dp(24), dp(400));

        // Top row: mark | camera | minutes -- all the collapsed island shows.
        markView = new ImageView(ui);
        markView.setImageDrawable(mark);
        minutes = text(13, "sans-serif-medium");
        minutes.setGravity(Gravity.CENTER);
        LinearLayout top = new LinearLayout(ui);
        top.setGravity(Gravity.CENTER);
        top.setLayoutParams(new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, pillH));

        // Voice, either side of the camera: the bars (or a tick) | the close.
        bars = new VoiceBars(ui);
        bars.color(pillAccent());
        check = text(17, "sans-serif-medium");
        check.setText("\u2713");
        check.setTextColor(pillAccent());
        check.setVisibility(View.GONE);
        leftBox = new FrameLayout(ui);
        leftBox.setPadding(dp(18), 0, 0, 0);
        leftBox.addView(bars, new FrameLayout.LayoutParams(dp(30), dp(16), Gravity.START | Gravity.CENTER_VERTICAL));
        leftBox.addView(check, new FrameLayout.LayoutParams(-2, -2, Gravity.START | Gravity.CENTER_VERTICAL));
        close = text(15, "sans-serif-medium");
        close.setText("\u2715");
        close.setTextColor(0xFF8E8E93);
        close.setGravity(Gravity.CENTER);
        close.setOnClickListener(v -> cancelVoice());
        rightBox = new FrameLayout(ui);
        rightBox.setPadding(0, 0, dp(8), 0);
        rightBox.addView(close, new FrameLayout.LayoutParams(dp(40), dp(40), Gravity.END | Gravity.CENTER_VERTICAL));
        leftBox.setVisibility(View.GONE);
        rightBox.setVisibility(View.GONE);

        top.addView(leftBox, new LinearLayout.LayoutParams(0, pillH, 1f));
        top.addView(markView);
        top.addView(new View(ui), new LinearLayout.LayoutParams(gapW, 1));
        top.addView(minutes);
        top.addView(rightBox, new LinearLayout.LayoutParams(0, pillH, 1f));

        // What it hears, then what was done: under the camera, the latest words in view.
        words = text(16, "sans-serif-medium");
        words.setTextColor(0xFFF5F5F7);
        words.setGravity(Gravity.CENTER);
        words.setEllipsize(TextUtils.TruncateAt.START);
        wordsRow = new LinearLayout(ui);
        wordsRow.setGravity(Gravity.CENTER);
        wordsRow.setPadding(dp(22), 0, dp(22), dp(12));
        wordsRow.addView(words, new LinearLayout.LayoutParams(-1, dp(30)));
        wordsRow.setVisibility(View.GONE);

        title = text(17, "sans-serif-medium");
        sub = text(13, "sans-serif");
        sub.setPadding(0, dp(6), 0, dp(14));
        buttons = new LinearLayout(ui);
        details = new LinearLayout(ui);
        details.setOrientation(LinearLayout.VERTICAL);
        details.setPadding(dp(20), dp(4), dp(20), dp(18));
        nowList = new LinearLayout(ui);
        nowList.setOrientation(LinearLayout.VERTICAL);
        nowList.setPadding(0, 0, 0, dp(8));
        withRow = new LinearLayout(ui);
        withRow.setPadding(0, 0, 0, dp(10));
        details.addView(title);
        details.addView(sub);
        details.addView(nowList);
        details.addView(withRow);
        details.addView(buttons);
        details.setVisibility(View.GONE);

        island = new LinearLayout(ui);
        island.setOrientation(LinearLayout.VERTICAL);
        shape = new GradientDrawable();
        island.setBackground(shape);
        island.addView(top);
        island.addView(wordsRow);
        island.addView(details);

        lp = new WindowManager.LayoutParams(
                WindowManager.LayoutParams.WRAP_CONTENT, pillH,
                access != null ? WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY
                               : WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                | WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL
                | WindowManager.LayoutParams.FLAG_WATCH_OUTSIDE_TOUCH
                | WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS
                | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
                PixelFormat.TRANSLUCENT);
        lp.gravity = Gravity.TOP | Gravity.CENTER_HORIZONTAL;
        lp.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS;
        lp.setFitInsetsTypes(0);
        lp.y = Math.max(0, hole.centerY() - pillH / 2);

        // Tap the top row to grow or shrink; a touch anywhere else shrinks it.
        // A long press listens, and Emacs does what is said: held, letting go
        // is the end of it; let go at once, it stops when you do.  While it
        // listens a tap means "that's all", the cross means never mind.
        top.setOnClickListener(v -> tapIsland());
        // While it listens the whole island is the stop button, not just its top row.
        wordsRow.setOnClickListener(v -> { if (voice != Voice.OFF) tapIsland(); });
        top.setOnLongClickListener(v -> {
            if (voice == Voice.LISTENING || voice == Voice.THINKING) return true;
            press("island-voice");
            held = System.currentTimeMillis();
            listen("island");
            return true;
        });
        top.setOnTouchListener((v, e) -> {
            int a = e.getActionMasked();
            if ((a == MotionEvent.ACTION_UP || a == MotionEvent.ACTION_CANCEL) && held > 0) {
                if (System.currentTimeMillis() - held > 650 && voice == Voice.LISTENING && hear != null)
                    hear.finish();
                held = 0;
            }
            return false;
        });
        island.setOnTouchListener((v, e) -> {
            if (e.getAction() == MotionEvent.ACTION_OUTSIDE) setOpen(false);
            else if (opening) keepOpen();
            return false;
        });
        ask = new AskCard(ui, wm, lp.type);

        updateIsland();
        wm.addView(island, lp);
    }

    /** A tap on the island: while listening, that's all (decode now); deciding or
     *  saying a result, never mind; else open or close the card. */
    private void tapIsland() {
        if (voice == Voice.LISTENING && hear != null) {
            press("island-voice-stop");
            hear.finish();
            voice = Voice.THINKING;
            bars.mode(VoiceBars.Mode.THINKING);
        } else if (voice != Voice.OFF) cancelVoice();
        else setOpen(!opening);
    }

    private void keepOpen() {
        main.removeCallbacks(autoHide);
        main.postDelayed(autoHide, question != null ? 30_000 : 8_000);
    }

    /** Grow into the card or shrink back into the pill, morphing the window. */
    private void setOpen(boolean want) {
        main.removeCallbacks(autoHide);
        if (island == null || want == opening || (want && (locked || voice != Voice.OFF))) return;
        opening = want;
        if (want) {
            press("island-open");
            keepOpen();
        }
        details.setVisibility(View.VISIBLE);
        updateIsland();
        int fromW = lp.width, fromH = lp.height;
        island.measure(View.MeasureSpec.makeMeasureSpec(cardW, View.MeasureSpec.EXACTLY),
                       View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED));
        int toW = want ? cardW : collapsedWidth(), toH = want ? island.getMeasuredHeight() : pillH;
        float from = open, to = want ? 1f : 0f;
        if (morph != null) morph.cancel();
        morph = ValueAnimator.ofFloat(0f, 1f).setDuration(want ? 320 : 220);
        morph.setInterpolator(want ? new OvershootInterpolator(0.8f)
                                   : new DecelerateInterpolator(1.5f));
        morph.addUpdateListener(a -> {
            float f = (float) a.getAnimatedValue();
            open = Math.max(0f, Math.min(1f, from + (to - from) * f));
            lp.width = Math.round(fromW + (toW - fromW) * f);
            lp.height = Math.max(pillH, Math.round(fromH + (toH - fromH) * f));
            paint();
            if (island.isAttachedToWindow()) wm.updateViewLayout(island, lp);
        });
        morph.addListener(new AnimatorListenerAdapter() {
            @Override public void onAnimationEnd(Animator a) {
                if (!opening && open == 0f) details.setVisibility(View.GONE);
            }
        });
        morph.start();
    }

    /** Colours and corners for how far open the island is. */
    private void paint() {
        ArgbEvaluator mix = new ArgbEvaluator();
        shape.setColor((int) mix.evaluate(open, 0xFF000000, surface()));
        shape.setCornerRadius(voice != Voice.OFF ? Math.min(lp.height / 2f, dp(30))
                              : pillH / 2f + (dp(26) - pillH / 2f) * open);
        int fg = (int) mix.evaluate(open, 0xFFF2F2F2, onSurface());
        mark.colors(fg, (int) mix.evaluate(open, pillAccent(), accent()));
        minutes.setTextColor(fg);
        details.setAlpha(Math.max(0f, open * 1.4f - 0.4f));   // text in once there's room
        title.setTextColor(onSurface());
        sub.setTextColor(muted());
    }

    private int collapsedWidth() {
        return 2 * (sideWidth() + dp(10)) + gapW;
    }

    private int markSize() { return Math.round(pillH * (locked ? 0.22f : 0.3f)); }

    /** Width of each side of the camera: the wider of mark and minutes. */
    private int sideWidth() {
        int m = markSize();
        if (minutes.getVisibility() != View.VISIBLE) return m;
        minutes.measure(View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED),
                        View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED));
        return Math.max(m, minutes.getMeasuredWidth());
    }

    private void lock() {
        if (island == null) return;
        setOpen(false);
        locked = true;
        island.setAlpha(0.35f);
        lp.flags |= WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE;
        updateIsland();
        main.removeCallbacks(tick);
        main.postDelayed(tick, 10_000);
    }

    private void unlock() {
        if (island == null || !locked) return;
        locked = false;
        island.setAlpha(1f);
        lp.flags &= ~WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE;
        updateIsland();
    }

    private TextView chip(String label, String action) {
        TextView t = text(14, "sans-serif-medium");
        t.setText(label);
        t.setGravity(Gravity.CENTER);
        t.setTextColor(accent());
        GradientDrawable bg = new GradientDrawable();
        bg.setColor((accent() & 0x00FFFFFF) | 0x24000000);   // the accent, faintly
        bg.setCornerRadius(dp(18));
        t.setBackground(bg);
        t.setPadding(dp(4), dp(10), dp(4), dp(10));
        if (action != null) t.setOnClickListener(v -> act(action));
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(0, dp(38), 1f);
        p.setMarginEnd(dp(8));
        t.setLayoutParams(p);
        return t;
    }

    /** Mark, minutes, and the card's task and buttons, from the clock state. */
    private void updateIsland() {
        if (island == null) return;
        if (voice != Voice.OFF) return;      // the voice has the island; voiceOff() brings the clock back
        mark.set(locked ? Mark.Kind.LOCKED : clocked ? Mark.Kind.CLOCKED
                 : task.isEmpty() ? Mark.Kind.IDLE : Mark.Kind.PAUSED);
        int m = markSize();
        boolean showMinutes = clocked && !locked;
        minutes.setText(showMinutes ? elapsed() : "");
        minutes.setVisibility(showMinutes ? View.VISIBLE : View.GONE);
        // Both sides as wide as the wider, so the camera stays centred.
        int side = sideWidth();
        markView.setLayoutParams(new LinearLayout.LayoutParams(side, m));
        if (showMinutes) minutes.setLayoutParams(new LinearLayout.LayoutParams(side, pillH));

        title.setText(task.isEmpty() ? "Nothing clocked" : task);
        sub.setText(clocked ? "Clocked in · " + elapsed()
                    : task.isEmpty() ? "Tap a task, or who you are with" : "Paused");
        if (with != null) sub.setText(sub.getText() + " · with " + with[1]);
        // Tasks to clock into, one tap each; not the one running.
        nowList.removeAllViews();
        for (String[] t : nowTasks)
            if (!(clocked && t[1].equals(task)) && nowList.getChildCount() < 5) nowList.addView(nowRow(t));
        // Who you're with, or your latest people to be with.
        withRow.removeAllViews();
        if (with != null) withRow.addView(personChip(with, true));
        for (String[] p : people)
            if (withRow.getChildCount() < 3 && (with == null || !with[0].equals(p[0])))
                withRow.addView(personChip(p, false));
        withRow.setVisibility(withRow.getChildCount() > 0 ? View.VISIBLE : View.GONE);
        buttons.removeAllViews();
        String[][] bs = clocked && back != null
                ? new String[][] {{"Back", "q:back"}, {"Pause", "pause"}, {"Done", "done"}, {"Lock", "lock"}}
                : clocked
                ? new String[][] {{"Came up", "q:cameup"}, {"Pause", "pause"}, {"Done", "done"},
                                  {"Cancel", "cancel"}, {"Lock", "lock"}}
                : task.isEmpty()
                ? new String[][] {{"Came up", "q:cameup"}, {"Other", "clockin"}, {"Flow", "flow"}, {"Lock", "lock"}}
                : new String[][] {{"Resume", "resume"}, {"Came up", "q:cameup"}, {"Other", "clockin"},
                                  {"Lock", "lock"}};
        for (String[] b : bs) {
            if (b[1].startsWith("q:")) {
                String a = b[1].substring(2);
                TextView c = chip(b[0], null);
                c.setOnClickListener(v -> tap(a, "", ""));
                buttons.addView(c);
            } else buttons.addView(chip(b[0], b[1]));
        }
        paint();
        if (!opening && voice == Voice.OFF && (morph == null || !morph.isRunning())) {
            lp.width = collapsedWidth();
            lp.height = pillH;
            if (island.isAttachedToWindow()) wm.updateViewLayout(island, lp);
        }
    }

    // ---- foreground log ---------------------------------------------------

    /**
     * Append app switches since the last call: TIME TAB PACKAGE TAB LABEL.
     * The screen turning off and on is logged as package "-" and "+", so
     * the day log can tell an app in use from a phone in a pocket.
     */
    private void logForeground() {
        long now = System.currentTimeMillis();
        UsageEvents events = getSystemService(UsageStatsManager.class).queryEvents(usageSince, now);
        usageSince = now;
        UsageEvents.Event e = new UsageEvents.Event();
        StringBuilder out = new StringBuilder();
        SimpleDateFormat time = new SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US);
        PackageManager pm = getPackageManager();
        while (events != null && events.hasNextEvent()) {
            events.getNextEvent(e);
            String pkg = e.getPackageName();
            int type = e.getEventType();
            if (type == UsageEvents.Event.SCREEN_NON_INTERACTIVE
                || type == UsageEvents.Event.SCREEN_INTERACTIVE) {
                boolean on = type == UsageEvents.Event.SCREEN_INTERACTIVE;
                out.append(time.format(new Date(e.getTimeStamp()))).append('\t')
                   .append(on ? "+\tscreen on\n" : "-\tscreen off\n");
                // Whatever comes up after the screen is back is a fresh session.
                lastForeground = null;
                continue;
            }
            if (type != UsageEvents.Event.MOVE_TO_FOREGROUND
                || pkg.equals(lastForeground) || pkg.equals(getPackageName())) continue;
            lastForeground = pkg;
            String label;
            try {
                label = pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)).toString();
            } catch (Exception x) {
                label = pkg;
            }
            out.append(time.format(new Date(e.getTimeStamp()))).append('\t')
               .append(pkg).append('\t').append(label).append('\n');
        }
        if (locked && Emacs.PACKAGE.equals(lastForeground)) main.post(this::unlock);
        if (out.length() == 0) return;
        try (FileOutputStream f = new FileOutputStream(FOREGROUND, true)) {
            f.write(out.toString().getBytes(StandardCharsets.UTF_8));
        } catch (Exception x) {
            android.util.Log.w("EmacsHome", "foreground log", x);
        }
    }

    // ---- voice ----------------------------------------------------------

    /** Listen once, the words going where SOURCE says: island and toolbar to
     *  Emacs; keyboard typed where you are; from the island while a text
     *  field of another app has the cursor, field: Emacs does it if it is
     *  clearly a command, else it is typed.  Heard by our engine (Hear); if
     *  it isn't up, Emacs starts it while the audio waits. */
    private void listen(String source) { listen(source, true); }

    /** GESTURE: you asked for it (a press, the keyboard's mic), not a question
     *  card listening for its answer by itself, which it does once per gesture. */
    private void listen(String source, boolean gesture) {
        if (locked || island == null) return;
        if (gesture) askListened = false;
        if (hear != null) hear.cancel();
        String where = source;
        if (source.equals("island")) {
            String pkg = IslandAccess.editorPackage();
            if (pkg != null && !pkg.equals(Emacs.PACKAGE) && !pkg.equals(getPackageName())) where = "field";
        }
        final String to = where;
        boolean answering = ask != null && ask.showing();
        boolean typing = to.equals("keyboard") || to.equals("field");
        // Commands are short: 12 s at most.  Typing may pause to think: 2 s of quiet ends it, 30 s at most.
        String options = "tag=" + to
                + (answering ? " nospeech=4000 maxsec=8 hangover=600"
                   : typing ? " partial=400 hangover=1600 maxsec=32 boost=2.5"
                   : " partial=400 maxsec=14");
        long most = answering ? 6_000 : typing ? 30_000 : 12_000;
        hearing = to;
        final Hear[] self = new Hear[1];
        final Hear h = new Hear(this, options, most, new Hear.Listener() {
            boolean live() { return self[0] != null && self[0] == hear; }
            @Override public void level(float l) {
                if (bars != null) bars.level(l);
                if (ask != null) ask.level(l);
            }
            @Override public void waiting() {
                main.post(() -> { if (!live()) return;
                    if (ask.showing()) ask.listening(VoiceBars.Mode.HEARING, "Starting the voice engine…");
                    else setWords("Starting the voice engine · keep talking", true); });
            }
            @Override public void speech() {
                main.post(() -> { if (!live()) return;
                    if (ask.showing()) ask.listening(VoiceBars.Mode.HEARING, null);
                    else bars.mode(VoiceBars.Mode.HEARING); });
            }
            @Override public void partial(String w) {
                main.post(() -> { if (!live()) return;
                    if (ask.showing()) ask.listening(VoiceBars.Mode.HEARING, w);
                    else setWords(w, false); });
            }
            @Override public void end() {
                main.post(() -> { if (!live()) return;
                    island.performHapticFeedback(android.view.HapticFeedbackConstants.CONTEXT_CLICK);
                    if (ask.showing()) ask.listening(VoiceBars.Mode.THINKING, null);
                    else { voice = Voice.THINKING; bars.mode(VoiceBars.Mode.THINKING); }
                    // Whatever happens after, the island doesn't stay deciding.
                    main.removeCallbacks(voiceAway);
                    main.postDelayed(voiceAway, 15_000); });
            }
            @Override public void heard(String text, List<String> alts) {
                main.post(() -> { if (!live()) return; lastSpoke = System.currentTimeMillis(); heardWords(to, text, alts); });
            }
            @Override public void nothing() {
                main.post(() -> { if (!live()) return;
                    hear = null;
                    if (ask.showing()) ask.listening(VoiceBars.Mode.DONE, "Didn't catch that · tap here to say it");
                    else result("Didn't catch that", false); });
            }
            @Override public void failed(String why) {
                main.post(() -> { if (!live()) return;
                    hear = null;
                    String said = why.equals("engine") ? "The voice engine isn't answering"
                                : why.equals("muted") ? "The microphone is off"
                                : "The microphone is busy";
                    if (ask.showing()) ask.listening(VoiceBars.Mode.DONE, said + " · tap yes or no");
                    else result(said, false); });
            }
        });
        self[0] = h;
        hear = h;
        if (!answering) voiceUp();
        h.start();
    }

    /** What was heard: typed, or to Emacs (with the engine's other readings). */
    private void heardWords(String to, String text, List<String> alts) {
        hear = null;
        if (to.equals("keyboard")) { typeIt(text); return; }
        if (!ask.showing()) setWords(text, false);
        StringBuilder line = new StringBuilder().append(System.currentTimeMillis() / 1000)
                .append('\t').append(to).append('\t').append(clean(text));
        for (String a : alts) line.append('\t').append(clean(a));
        line.append('\n');
        final Context app = getApplicationContext();
        bg.execute(() -> {
            String reply = VoiceActivity.deliver(app, line.toString());
            main.post(() -> {
                if (reply != null && reply.contains("type")) typeIt(text);
                else if (reply != null && reply.contains("front")) voiceOff();
                else if (voice == Voice.THINKING) {
                    // Emacs says what it did in voice-said.tsv; if it says nothing, go.
                    main.removeCallbacks(voiceAway);
                    main.postDelayed(voiceAway, 2500);
                }
            });
        });
    }

    private static String clean(String s) { return s.replaceAll("[\\t\\r\\n]+", " ").trim(); }

    /** Into the text field that has the cursor, in whatever app. */
    private void typeIt(String text) {
        if (IslandAccess.type(text)) result(text, true);
        else {
            android.content.ClipboardManager cb = getSystemService(android.content.ClipboardManager.class);
            cb.setPrimaryClip(android.content.ClipData.newPlainText("voice", text));
            result("Copied · " + text, true);
        }
    }

    private void setWords(String w, boolean muted) {
        if (words == null) return;
        words.setTextColor(muted ? 0xFF8E8E93 : 0xFFF5F5F7);
        if (w.equals(words.getText().toString())) return;
        words.setText(w);
        words.setAlpha(0.55f);
        words.animate().alpha(1f).setDuration(140).start();
    }

    /** Grow from the pill into the voice island: bars, the cross, the words. */
    private void voiceUp() {
        if (island == null) return;
        main.removeCallbacks(voiceAway);
        main.removeCallbacks(autoHide);
        if (opening) { opening = false; open = 0f; details.setVisibility(View.GONE); paint(); }
        voice = Voice.LISTENING;
        bars.mode(VoiceBars.Mode.WAITING);
        bars.setVisibility(View.VISIBLE);
        check.setVisibility(View.GONE);
        setWords(hearing.equals("keyboard") || hearing.equals("field") ? "Listening · typing" : "Listening", true);
        markView.setVisibility(View.GONE);
        minutes.setVisibility(View.GONE);
        for (View v : new View[] {leftBox, rightBox, wordsRow}) { v.setVisibility(View.VISIBLE); v.setAlpha(0f); }
        morphVoice(true);
    }

    /** Say a result in the island -- growing into it first if it was a pill. */
    private void result(String said, boolean done) {
        if (island == null) return;
        if (voice == Voice.OFF) { hearing = "island"; voiceUp(); }
        voice = Voice.RESULT;
        bars.mode(VoiceBars.Mode.DONE);
        bars.setVisibility(done ? View.GONE : View.VISIBLE);
        check.setVisibility(done ? View.VISIBLE : View.GONE);
        if (done) { check.setScaleX(0.4f); check.setScaleY(0.4f);
                    check.animate().scaleX(1f).scaleY(1f).setDuration(420).setInterpolator(Spring.GROW).start(); }
        setWords(said, !done);
        main.removeCallbacks(voiceAway);
        main.postDelayed(voiceAway, done ? Math.min(4000, 1600 + 25L * said.length()) : 1300);
    }

    private void cancelVoice() {
        press("island-voice-cancel");
        if (hear != null) hear.cancel();
        hear = null;
        voiceOff();
    }

    /** Back to the pill. */
    private void voiceOff() {
        main.removeCallbacks(voiceAway);
        if (hear != null && !hear.done()) hear.cancel();
        hear = null;
        if (voice == Voice.OFF || island == null) return;
        morphVoice(false);
    }

    private int voiceHeight() { return pillH + dp(42); }

    /** The window grows or shrinks on a spring; the voice fades in once there's room, out first. */
    private void morphVoice(boolean grow) {
        int fromW = lp.width, fromH = lp.height;
        int toW = grow ? cardW : collapsedWidthPlain(), toH = grow ? voiceHeight() : pillH;
        if (morph != null) morph.cancel();
        morph = ValueAnimator.ofFloat(0f, 1f).setDuration(grow ? 560 : 420);
        morph.setInterpolator(grow ? Spring.GROW : Spring.SETTLE);
        morph.addUpdateListener(a -> {
            float f = (float) a.getAnimatedValue();
            lp.width = Math.max(pillH, Math.round(fromW + (toW - fromW) * f));
            lp.height = Math.max(pillH, Math.round(fromH + (toH - fromH) * f));
            float in = grow ? Math.max(0f, Math.min(1f, f * 1.8f - 0.6f)) : Math.max(0f, 1f - f * 2.5f);
            for (View v : new View[] {leftBox, rightBox, wordsRow}) v.setAlpha(in);
            shape.setCornerRadius(Math.min(lp.height / 2f, dp(30)));
            if (island.isAttachedToWindow()) wm.updateViewLayout(island, lp);
        });
        morph.addListener(new AnimatorListenerAdapter() {
            boolean cancelled;
            @Override public void onAnimationCancel(Animator a) { cancelled = true; }
            @Override public void onAnimationEnd(Animator a) {
                if (grow || cancelled) return;
                voice = Voice.OFF;
                for (View v : new View[] {leftBox, rightBox, wordsRow}) v.setVisibility(View.GONE);
                markView.setVisibility(View.VISIBLE);
                updateIsland();
            }
        });
        morph.start();
    }

    /** The pill's width with the clock showing as it will once the voice is gone. */
    private int collapsedWidthPlain() {
        boolean showMinutes = clocked && !locked;
        minutes.setText(showMinutes ? elapsed() : "");
        minutes.setVisibility(showMinutes ? View.VISIBLE : View.GONE);
        int w = collapsedWidth();
        minutes.setVisibility(View.GONE);
        return w;
    }

    /** The island where it is now, on screen: where the question card comes from and goes back to. */
    private Rect islandRect() {
        int sw = getResources().getDisplayMetrics().widthPixels;
        int w = lp.width > 0 ? lp.width : collapsedWidth();
        return new Rect((sw - w) / 2, lp.y, (sw + w) / 2, lp.y + Math.max(pillH, lp.height));
    }

    /** Emacs asked "did you mean ...?" (or took it back, the file empty):
     *  the card comes down out of the island, and the island listens. */
    private void readQuestion() {
        String q;
        try {
            q = new String(Files.readAllBytes(VOICE_CONFIRM.toPath()), StandardCharsets.UTF_8).trim();
        } catch (Exception x) {
            q = "";
        }
        final String asked = q.isEmpty() ? null : q;
        main.post(() -> {
            question = asked;
            if (island == null) return;
            if (asked == null) {
                if (hear != null && !hear.done() && ask.showing()) { hear.cancel(); hear = null; }
                ask.dismiss(islandRect());
                return;
            }
            boolean fresh = !ask.showing();
            if (voice != Voice.OFF) { main.removeCallbacks(voiceAway); if (hear != null && !hear.done()) hear.cancel(); hear = null; voiceOff(); }
            ask.show(asked, islandRect(), pillAccent(), this::answer, () -> listen("island"));
            // Asked just after you spoke: it listens for the answer, once.  Never again by
            // itself: a card that keeps opening the microphone is one you can't get away from.
            if (fresh && !askListened && System.currentTimeMillis() - lastSpoke < 10_000) {
                askListened = true;
                main.postDelayed(() -> { if (ask.showing() && hear == null) listen("island", false); }, 380);
            } else ask.listening(VoiceBars.Mode.DONE, "Tap here to answer by voice");
        });
    }

    /** The card's Yes or No: to Emacs as if said from the island. */
    private void answer(String word) {
        press("island-" + word);
        question = null;
        if (hear != null) { hear.cancel(); hear = null; }
        ask.dismiss(islandRect());
        final String line = (System.currentTimeMillis() / 1000) + "\tisland\t" + word + "\n";
        final Context app = getApplicationContext();
        bg.execute(() -> VoiceActivity.deliver(app, line));
    }

    /** What Emacs said a voice command did: the island says it. */
    private void toastSaid() {
        try {
            String said = new String(Files.readAllBytes(VOICE_SAID.toPath()), StandardCharsets.UTF_8).trim();
            if (!said.isEmpty()) main.post(() -> { if (ask == null || !ask.showing()) result(said, true); });
        } catch (Exception x) {
            android.util.Log.w("EmacsHome", "voice-said", x);
        }
    }

    /** Log an island press to the usage log: TIME TAB island TAB NAME. */
    private void press(String name) {
        String line = new SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US).format(new Date())
                + "\tisland\t" + name + "\n";
        bg.execute(() -> {
            try (FileOutputStream f = new FileOutputStream(USAGE, true)) {
                f.write(line.getBytes(StandardCharsets.UTF_8));
            } catch (Exception x) {
                android.util.Log.w("EmacsHome", "press log", x);
            }
        });
    }
}
