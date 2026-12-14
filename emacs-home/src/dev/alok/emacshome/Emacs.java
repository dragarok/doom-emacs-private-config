package dev.alok.emacshome;

import android.content.Context;
import android.util.Log;
import java.util.concurrent.TimeUnit;

/** Talks to the running Emacs through its own bundled emacsclient. */
final class Emacs {
    static final String PACKAGE = "org.gnu.emacs";

    static void eval(Context c, String form) {
        tryEval(c, form);
    }

    /** As eval; true when Emacs answered (it may not be running yet). */
    static boolean tryEval(Context c, String form) {
        return evalReply(c, form) != null;
    }

    /** What Emacs printed for FORM, or null when it didn't answer. */
    static String evalReply(Context c, String form) {
        try {
            String client = c.getPackageManager().getApplicationInfo(PACKAGE, 0)
                    .nativeLibraryDir + "/libemacsclient.so";
            // Emacs's server-socket-dir: its cache dir + emacs<uid>, and we share its uid.
            String socket = "/data/data/" + PACKAGE + "/cache/emacs"
                    + android.os.Process.myUid() + "/server";
            Process p = new ProcessBuilder(client, "-s", socket, "--eval", form)
                    .redirectErrorStream(true).start();
            if (!p.waitFor(10, TimeUnit.SECONDS)) { p.destroy(); return null; }
            // Not readAllBytes(): Android 11 (the BOOX) doesn't have it.
            java.io.ByteArrayOutputStream buf = new java.io.ByteArrayOutputStream();
            byte[] chunk = new byte[4096];
            for (int n; (n = p.getInputStream().read(chunk)) > 0; ) buf.write(chunk, 0, n);
            String out = new String(buf.toByteArray(), java.nio.charset.StandardCharsets.UTF_8);
            return p.exitValue() == 0 ? out.trim() : null;
        } catch (Exception e) {
            Log.w("EmacsHome", "eval " + form, e);
            return null;
        }
    }
}
