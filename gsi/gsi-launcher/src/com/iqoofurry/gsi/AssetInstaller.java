package com.iqoofurry.gsi;

import android.content.Context;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;

/** Распаковка ассетов APK в кэш приложения + sha256. */
public final class AssetInstaller {

    private AssetInstaller() {}

    /** payload.list: dest|asset|sha256|mode — генерируется build_apk.sh. */
    public static void extractAll(Context context, ProgressSink sink) throws Exception {
        byte[] manifest;
        try (InputStream in = context.getAssets().open("payload.list");
             ByteArrayOutputStream out = new ByteArrayOutputStream()) {
            byte[] buf = new byte[4096];
            int n;
            while ((n = in.read(buf)) != -1) out.write(buf, 0, n);
            manifest = out.toByteArray();
        }
        String list = new String(manifest, "UTF-8");
        File cache = context.getCacheDir();

        // payload.list нужен root-скрипту установки, который запускается из
        // кэша приложения. Сам он в списке файлов не перечислен.
        File listFile = new File(cache, "payload.list");
        try (FileOutputStream os = new FileOutputStream(listFile)) {
            os.write(manifest);
            os.flush();
        }

        String[] lines = list.split("\n");
        int total = 0;
        for (String line : lines) if (line.trim().length() > 0) total++;
        int done = 0;

        for (String line : lines) {
            line = line.trim();
            if (line.length() == 0) continue;
            String[] f = line.split("\\|");
            if (f.length < 4) throw new Exception("payload.list: " + line);
            String asset = f[1];
            String sha = f[2];

            File out = new File(cache, asset);
            File parent = out.getParentFile();
            if (parent != null && !parent.exists() && !parent.mkdirs())
                throw new Exception("не создать каталог " + parent);

            boolean ok = out.isFile() && sha.equals(HashUtil.sha256(out));
            if (!ok) {
                out.delete();
                copyAsset(context, asset, out);
                if (!sha.equals(HashUtil.sha256(out))) {
                    out.delete();
                    throw new Exception("sha256 ассета не совпал: " + asset);
                }
            }
            done++;
            if (sink != null) sink.onPayloadFile(done, total, asset);
        }
    }

    private static void copyAsset(Context context, String asset, File out) throws Exception {
        try (InputStream in = context.getAssets().open(asset);
             FileOutputStream os = new FileOutputStream(out)) {
            byte[] buf = new byte[131072];
            int n;
            while ((n = in.read(buf)) > 0) os.write(buf, 0, n);
            os.flush();
        }
    }

    public interface ProgressSink {
        void onPayloadFile(int done, int total, String asset);
    }
}
