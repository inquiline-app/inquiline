package io.github.inquiline.notifications;

import android.os.Binder;
import android.os.IBinder;
import android.os.Looper;
import android.os.Parcel;

import java.lang.reflect.Field;
import java.lang.reflect.Method;

/**
 * Says when Android's assistant (Gemini) listens, as in Gemini Live, and when it stops: a line
 * "listening" or "quiet" each time, and one for how it is now. It hears it as the microphone
 * indicator does, from app ops (RECORD_AUDIO active). Inquiline keeps Android's main screen on
 * while the assistant listens, as a phone's screen is while its assistant talks: Gemini hides
 * Live's button over other apps while the main screen is off, as on a folded phone. Runs as
 * the system user, which may watch app ops:
 *   su 1000 app_process / io.github.inquiline.notifications.AssistantWatch <assistant package>
 */
public final class AssistantWatch {
    private static final String CALLBACK = "com.android.internal.app.IAppOpsActiveCallback";
    private static final int RECORD_AUDIO = 27; // AppOpsManager.OP_RECORD_AUDIO

    public static void main(String[] args) throws Exception {
        Looper.prepareMainLooper();
        final String assistant = args[0];
        IBinder service = (IBinder) Class.forName("android.os.ServiceManager")
                .getMethod("getService", String.class).invoke(null, "appops");
        final Object appOps = Class.forName("com.android.internal.app.IAppOpsService$Stub")
                .getMethod("asInterface", IBinder.class).invoke(null, service);
        final Method active = appOps.getClass()
                .getMethod("isOperationActive", int.class, int.class, String.class);
        Class<?> stub = Class.forName(CALLBACK + "$Stub");
        final int changed = transaction(stub, "TRANSACTION_opActiveChanged");
        Binder binder = new Binder() {
            @Override
            protected boolean onTransact(int code, Parcel data, Parcel reply, int flags) {
                if (code != changed) return true;
                data.enforceInterface(CALLBACK);
                data.readInt(); // the op, always RECORD_AUDIO here
                int uid = data.readInt();
                String app = data.readString();
                if (!assistant.equals(app)) return true;
                // Asked again rather than read from the call, whose later fields differ between
                // Android versions: the assistant may record in more than one way at once.
                try {
                    say((Boolean) active.invoke(appOps, RECORD_AUDIO, uid, app) ? "listening" : "quiet");
                } catch (Exception e) {
                    say("quiet");
                }
                return true;
            }
        };
        Object callback = stub.getMethod("asInterface", IBinder.class).invoke(null, binder);
        appOps.getClass().getMethod("startWatchingActive", int[].class, Class.forName(CALLBACK))
                .invoke(appOps, new int[] { RECORD_AUDIO }, callback);
        Object packages = Class.forName("android.content.pm.IPackageManager$Stub")
                .getMethod("asInterface", IBinder.class).invoke(null, Class.forName("android.os.ServiceManager")
                        .getMethod("getService", String.class).invoke(null, "package"));
        int uid = (Integer) packages.getClass().getMethod("getPackageUid", String.class, long.class, int.class)
                .invoke(packages, assistant, 0L, 0);
        say(uid >= 0 && (Boolean) active.invoke(appOps, RECORD_AUDIO, uid, assistant) ? "listening" : "quiet");
        Looper.loop();
    }

    private static int transaction(Class<?> stub, String name) throws Exception {
        Field field = stub.getDeclaredField(name);
        field.setAccessible(true);
        return field.getInt(null);
    }

    private static synchronized void say(String line) {
        System.out.println(line);
        System.out.flush();
        // Inquiline stopped listening: nothing is left to tell.
        if (System.out.checkError()) System.exit(0);
    }
}
