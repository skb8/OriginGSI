package com.iqoofurry.gsi;

import android.content.Context;
import android.content.res.AssetFileDescriptor;
import android.net.Uri;
import android.os.SystemClock;
import android.util.Log;

import java.io.EOFException;
import java.io.File;
import java.io.InputStream;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.atomic.AtomicBoolean;

/** Состояние импорта образа и установки payload. */
public final class Pipeline {

    public static final String STAGE = "/data/local/tmp/z9_stage";

    public interface Listener {
        void onPipelineChanged();
    }

    private static final CopyOnWriteArrayList<Listener> LISTENERS = new CopyOnWriteArrayList<>();
    private static final StringBuilder LOG = new StringBuilder();
    private static final AtomicBoolean CANCEL = new AtomicBoolean(false);

    static int prepareCount = 0;
    public static volatile boolean running = false;
    public static volatile boolean success = false;
    public static volatile String step = "";
    public static volatile String status = "";
    public static volatile String error = "";
    public static volatile int percent = -1;
    public static volatile long done = 0;
    public static volatile long total = 0;
    public static volatile boolean cancellable = false;

    private Pipeline() {}

    public static void addListener(Listener l) {
        if (l != null && !LISTENERS.contains(l)) LISTENERS.add(l);
    }

    public static void removeListener(Listener l) {
        LISTENERS.remove(l);
    }

    public static synchronized boolean cancel() {
        if (!cancellable) return false;
        CANCEL.set(true);
        cancellable = false;
        return true;
    }

    private static synchronized void beginInstall() throws Exception {
        require(!CANCEL.get(), "Импорт отменён");
        cancellable = false;
    }

    public static String logText() {
        synchronized (LOG) {
            return LOG.toString();
        }
    }

    public static void logLine(String s) {
        Log.i("GSILauncher", s);
        synchronized (LOG) {
            LOG.append(s);
            if (LOG.length() > 0 && LOG.charAt(LOG.length() - 1) != '\n') LOG.append('\n');
        }
        changed();
    }

    private static void resetLog() {
        synchronized (LOG) {
            LOG.setLength(0);
        }
    }

    private static void changed() {
        for (Listener l : LISTENERS) {
            try {
                l.onPipelineChanged();
            } catch (Exception ignored) {
            }
        }
    }

    private static void setStep(String s) {
        step = s;
        status = "";
        percent = -1;
        done = 0;
        total = 0;
        logLine("== " + s);
    }

    private static String q(String s) {
        return "'" + s.replace("'", "'\\''") + "'";
    }

    private static void require(boolean ok, String msg) throws Exception {
        if (!ok) throw new Exception(msg);
    }

    /** Вызывается сервисом на главном потоке перед запуском фоновой задачи. */
    public static void beginPrepare() {
        prepareCount++;
        resetLog();
        success = false;
        error = "";
        CANCEL.set(false);
        cancellable = true;
        running = true;
        setStep("Подготовка импорта");
    }

    public static void runPrepare(Context context, Uri uri) {
        File image = new File(context.getFilesDir(), "system.import");
        try {
            setStep("Проверка root");
            require(RootShell.isRoot(), "root недоступен (нужен su)");
            require(!CANCEL.get(), "Импорт отменён");

            // Кэш незавершённых загрузок из предыдущих версий.
            new File(context.getCacheDir(), "gsi.7z").delete();
            new File(context.getCacheDir(), "gsi.7z.part").delete();

            setStep("Чтение и подготовка .img");
            long imageSize;
            try (AssetFileDescriptor source = context.getContentResolver()
                    .openAssetFileDescriptor(uri, "r")) {
                require(source != null, "Не удалось открыть выбранный файл");
                try (InputStream in = source.createInputStream()) {
                    final long[] lastUpdate = {0};
                    imageSize = GsiImage.prepare(in, source.getLength(), image, CANCEL::get,
                            (copied, size) -> {
                                long now = SystemClock.elapsedRealtime();
                                if (now - lastUpdate[0] < 250 && copied != size) return;
                                lastUpdate[0] = now;
                                done = copied;
                                total = size;
                                percent = size > 0 ? (int) Math.min(100, 100.0 * done / size) : -1;
                                changed();
                            });
                }
            }

            beginInstall();
            setStep("Установка payload");
            syncPayload(context);

            setStep("Установка образа");
            String script = context.getCacheDir().getAbsolutePath() + "/scripts/apk_import_gsi.sh";
            RootShell.Result result = RootShell.run(
                    "sh " + q(script) + " " + q(image.getAbsolutePath()) + " " + imageSize, 900);
            logLine(result.all());
            require(result.code == 0 && result.out.contains("IMPORT_OK"),
                    "Установка образа не удалась (код " + result.code + ")");

            setStep("Готово");
            percent = 100;
            status = "образ подготовлен";
            success = true;
        } catch (Exception e) {
            if (CANCEL.get()) {
                error = "Импорт отменён";
            } else if (e instanceof EOFException) {
                error = "Файл .img обрезан";
            } else {
                error = e.getMessage() != null ? e.getMessage() : e.toString();
            }
            Log.e("GSILauncher", "prepare failed", e);
            logLine("ОШИБКА: " + error);
        } finally {
            image.delete();
        }
    }

    public static void finishPrepare() {
        cancellable = false;
        running = false;
        changed();
    }

    /** Устанавливает скрипты и payload перед импортом образа. */
    public static void syncPayload(Context context) throws Exception {
        AssetInstaller.extractAll(context, null);
        String cacheDir = context.getCacheDir().getAbsolutePath();
        String installScript = cacheDir + "/scripts/apk_install_payload.sh";
        RootShell.Result inst = RootShell.run(
                "sh " + q(installScript) + " " + q(cacheDir), 900);
        if (inst.code != 0 || !inst.all().contains("INSTALL_OK")) {
            throw new Exception("обновление скриптов не удалось (код " + inst.code + ")");
        }
    }

    static RootShell.Result launchSession(Context context, int seconds, boolean wipe,
                                          String expectedSha) throws Exception {
        AssetInstaller.extractAll(context, null);
        String cacheDir = context.getCacheDir().getAbsolutePath();
        String script = cacheDir + "/scripts/apk_launch.sh";
        return RootShell.run("sh " + q(script) + " " + q(cacheDir) + " " + seconds + " "
                + (wipe ? "1" : "0") + " " + q(expectedSha), 900);
    }

    static String formatSize(long bytes) {
        double kib = bytes / 1024.0;
        if (kib < 1024) return String.format("%.0f КиБ", kib);
        double mib = kib / 1024.0;
        if (mib < 1024) return String.format("%.1f МиБ", mib);
        return String.format("%.2f ГиБ", mib / 1024.0);
    }
}
