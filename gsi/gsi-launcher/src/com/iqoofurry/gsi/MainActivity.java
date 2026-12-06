package com.iqoofurry.gsi;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ActivityNotFoundException;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.View;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.ProgressBar;
import android.widget.Spinner;
import android.widget.TextView;
import android.widget.Toast;

import java.io.IOException;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public class MainActivity extends Activity {

    private static final int PICK_IMAGE = 2;
    private static final String PREFS = "gsi";
    private static final String PREF_AUTOROT = "autorot";
    private static final String PREF_WIPE = "wipe";

    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private final Handler ui = new Handler(Looper.getMainLooper());

    private TextView headerSub;
    private TextView sysStatus;
    private TextView sysDetail;
    private TextView imgStatus;
    private TextView imgDetail;
    private TextView sessStatus;
    private TextView sessDetail;
    private TextView progressText;
    private TextView logView;
    private ProgressBar progress;
    private Button btnPrepare;
    private Button btnCancel;
    private Button btnDelete;
    private Button btnStart;
    private Button btnReturn;
    private Button btnLog;
    private Spinner spinner;
    private CheckBox checkWipe;

    private final Map<String, String> status = new HashMap<>();
    private Map<String, GsiInfo> profiles;
    private boolean refreshing = false;
    private boolean refreshAgain = false;
    private int pendingImport = -1;
    private boolean showingImport = false;
    private boolean changingSession = false;

    private final Pipeline.Listener pipelineListener = new Pipeline.Listener() {
        @Override
        public void onPipelineChanged() {
            ui.post(new Runnable() {
                @Override
                public void run() {
                    renderPipeline();
                }
            });
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(R.layout.activity_main);

        headerSub = findViewById(R.id.header_sub);
        sysStatus = findViewById(R.id.sys_status);
        sysDetail = findViewById(R.id.sys_detail);
        imgStatus = findViewById(R.id.img_status);
        imgDetail = findViewById(R.id.img_detail);
        sessStatus = findViewById(R.id.sess_status);
        sessDetail = findViewById(R.id.sess_detail);
        progressText = findViewById(R.id.progress_text);
        logView = findViewById(R.id.log_view);
        progress = findViewById(R.id.progress);
        btnPrepare = findViewById(R.id.btn_prepare);
        btnCancel = findViewById(R.id.btn_cancel);
        btnDelete = findViewById(R.id.btn_delete);
        btnStart = findViewById(R.id.btn_start);
        btnReturn = findViewById(R.id.btn_return);
        btnLog = findViewById(R.id.btn_refresh_log);
        spinner = findViewById(R.id.spinner_autorot);
        checkWipe = findViewById(R.id.check_wipe);

        try {
            profiles = GsiInfo.loadProfiles(getAssets().open("image_profiles.list"));
        } catch (IOException e) {
            toast("Не удалось прочитать список профилей: " + e.getMessage());
        }

        setupSpinner();
        setupButtons();

        if (Build.VERSION.SDK_INT >= 33) {
            if (checkSelfPermission("android.permission.POST_NOTIFICATIONS")
                    != PackageManager.PERMISSION_GRANTED) {
                requestPermissions(new String[]{"android.permission.POST_NOTIFICATIONS"}, 1);
            }
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        Pipeline.addListener(pipelineListener);
        renderPipeline();
        refreshStatus();
        refreshLog();
    }

    @Override
    protected void onPause() {
        Pipeline.removeListener(pipelineListener);
        super.onPause();
    }

    private void setupSpinner() {
        String[] items = {"Выкл", "10 минут", "30 минут", "60 минут"};
        ArrayAdapter<String> a = new ArrayAdapter<>(this,
                android.R.layout.simple_spinner_item, items);
        a.setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item);
        spinner.setAdapter(a);

        int idx = getPreferences().getInt(PREF_AUTOROT, 0);
        if (idx < 0 || idx >= items.length) idx = 0;
        spinner.setSelection(idx);
        checkWipe.setChecked(getPreferences().getBoolean(PREF_WIPE, false));
    }

    private SharedPreferences getPreferences() {
        return getSharedPreferences(PREFS, MODE_PRIVATE);
    }

    private int autoReturnSeconds() {
        switch (spinner.getSelectedItemPosition()) {
            case 1: return 600;
            case 2: return 1800;
            case 3: return 3600;
            default: return 0;
        }
    }

    private void setupButtons() {
        btnPrepare.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                pickImage();
            }
        });
        btnCancel.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                if (Pipeline.cancel()) {
                    btnCancel.setVisibility(View.GONE);
                    toast("Отмена импорта…");
                }
            }
        });
        btnDelete.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                confirmDelete();
            }
        });
        btnStart.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                confirmStart();
            }
        });
        btnReturn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                doReturn();
            }
        });
        btnLog.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                refreshLog();
            }
        });
    }

    // ---------------------------------------------------------------- status

    private void refreshStatus() {
        if (refreshing) {
            refreshAgain = true;
            return;
        }
        refreshing = true;
        updateButtons();
        executor.execute(new Runnable() {
            @Override
            public void run() {
                final Map<String, String> m = collectStatus();
                ui.post(new Runnable() {
                    @Override
                    public void run() {
                        refreshing = false;
                        if (refreshAgain) {
                            refreshAgain = false;
                            refreshStatus();
                            return;
                        }
                        status.clear();
                        status.putAll(m);
                        renderStatus();
                    }
                });
            }
        });
    }

    private Map<String, String> collectStatus() {
        Map<String, String> m = new HashMap<>();
        RootShell.Result r = RootShell.run("sh " + Pipeline.STAGE + "/apk_status.sh", 30);
        if (r.code == 0 && r.all().contains("root=")) {
            for (String line : r.out.split("\n")) {
                int i = line.indexOf('=');
                if (i > 0) m.put(line.substring(0, i).trim(), line.substring(i + 1).trim());
            }
        } else {
            // Payload ещё не установлен — минимальный набор.
            RootShell.Result id = RootShell.run("id -u", 12);
            m.put("root", id.code == 0 ? id.out.trim() : "");
            RootShell.Result abi = RootShell.run("getprop ro.product.cpu.abi", 12);
            m.put("arch", abi.out.trim());
            RootShell.Result df = RootShell.run("df -k /data/local/tmp", 15);
            long freeKb = 0;
            for (String line : df.out.split("\n")) {
                String[] p = line.trim().split("\\s+");
                if (p.length >= 4 && p[3].matches("\\d+")) freeKb = Long.parseLong(p[3]);
            }
            m.put("free_kb", String.valueOf(freeKb));
            String imageSize = "0";
            if ("0".equals(m.get("root"))) {
                RootShell.Result image = RootShell.run("stat -c%s " + Pipeline.STAGE + "/system.raw", 15);
                if (image.code == 0) imageSize = image.out.trim();
            }
            m.put("image_present", num(imageSize) > 0 ? "1" : "0");
            m.put("image_size", imageSize);
            m.put("host_ui", "1");
        }
        if (profiles != null) GsiInfo.updateProfile(m, profiles);
        return m;
    }

    private void renderStatus() {
        boolean root = "0".equals(status.get("root"));
        String arch = str(status.get("arch"));
        long freeKb = num(status.get("free_kb"));
        long imageSize = num(status.get("image_size"));
        boolean imagePresent = "1".equals(status.get("image_present"));
        boolean imageOk = GsiInfo.hasImage(status);

        if (root) {
            sysStatus.setText("Root: есть");
            setColor(sysStatus, R.color.ok);
        } else {
            sysStatus.setText("Root: нет");
            setColor(sysStatus, R.color.err);
        }
        String free = freeKb > 0 ? Pipeline.formatSize(freeKb * 1024L) : "?";
        sysDetail.setText(arch + " • свободно " + free + " в /data");

        String profile = str(status.get("image_profile"));
        if ("unsupported".equals(profile)) {
            imgStatus.setText("Для образа нет профиля запуска");
            setColor(imgStatus, R.color.warn);
        } else if ("supported".equals(profile)) {
            imgStatus.setText("1".equals(status.get("image_experimental"))
                    ? "Пробный профиль XGSI" : "Образ готов к запуску");
            setColor(imgStatus, R.color.ok);
        } else if (imageOk) {
            imgStatus.setText("SHA-256 будет проверен перед запуском");
            setColor(imgStatus, R.color.warn);
        } else if (imagePresent) {
            imgStatus.setText("Образ повреждён");
            setColor(imgStatus, R.color.warn);
        } else {
            imgStatus.setText("Образ не выбран");
            setColor(imgStatus, R.color.text_dim);
        }
        StringBuilder d = new StringBuilder();
        if (imageSize > 0) d.append("Размер: ").append(Pipeline.formatSize(imageSize));
        else d.append("Выберите системный .img с файловой системой ext4.");
        String profileName = str(status.get("image_profile_name"));
        if (!profileName.isEmpty()) d.append("\nСборка: ").append(profileName);
        if ("unsupported".equals(profile)) {
            String hash = str(status.get("image_sha256"));
            if (!hash.isEmpty()) d.append("\nSHA-256 образа: ").append(hash);
        }
        long userdataUsedKb = num(status.get("userdata_used_kb"));
        if ("1".equals(str(status.get("userdata_present")))) {
            d.append("\nГостевые данные: ")
                    .append(Pipeline.formatSize(userdataUsedKb * 1024L))
                    .append(" из 16 ГиБ");
        }
        imgDetail.setText(d.toString());

        updateButtons();

        renderSession();

        boolean hostUi = "1".equals(status.get("host_ui"));
        headerSub.setText("GSI Launcher • " + (hostUi ? "OriginOS" : "гость/неизвестно"));
    }

    private void renderSession() {
        long start = num(status.get("session_start"));
        long end = num(status.get("session_end"));
        String reason = str(status.get("session_reason"));
        boolean active = "1".equals(status.get("active_guest")) && end == 0;

        if (start <= 0) {
            sessStatus.setText("Не запускалась");
            setColor(sessStatus, R.color.text_dim);
            sessDetail.setText("Выход из гостя: Vol Up + Vol Down 2 секунды.");
            return;
        }

        if (end >= start) {
            sessStatus.setText("Завершена");
            setColor(sessStatus, R.color.text);
            sessDetail.setText("Длительность: " + duration(end - start)
                    + "\nПричина: " + reasonText(reason));
        } else if (active) {
            sessStatus.setText("Сессия активна (метка)");
            setColor(sessStatus, R.color.warn);
            sessDetail.setText("Начало: " + dateTime(start)
                    + "\nЕсли host уже вернулся, сессия завершилась нештатно.");
        } else {
            sessStatus.setText("Завершена без метки");
            setColor(sessStatus, R.color.warn);
            sessDetail.setText("Начало: " + dateTime(start)
                    + "\nВыход: Vol Up + Vol Down 2 секунды.");
        }
    }

    private String reasonText(String reason) {
        if (reason == null || reason.length() == 0) return "вручную / кнопки";
        if ("timeout".equals(reason)) return "авто-возврат по таймеру";
        if ("vol_chord".equals(reason)) return "Vol Up + Vol Down";
        if (reason.startsWith("boot not completed")) return "сбой загрузки гостя";
        if (reason.startsWith("guest system_server not started")) return "контейнер не запустился";
        if (reason.startsWith("system_server restarted")) return "перезапуски system_server";
        if (reason.startsWith("battery")) return "низкий заряд (" + reason.substring(8) + ")";
        return reason;
    }

    // -------------------------------------------------------------- pipeline

    private boolean busy() {
        return Pipeline.running || pendingImport >= 0 || changingSession;
    }

    private void updateButtons() {
        boolean idle = !busy() && !refreshing;
        boolean root = "0".equals(status.get("root"));
        btnPrepare.setEnabled(idle && root);
        btnDelete.setEnabled(idle && root && "1".equals(status.get("image_present")));
        btnStart.setEnabled(idle && root && GsiInfo.hasImage(status)
                && !"unsupported".equals(status.get("image_profile")));
    }

    private void pickImage() {
        if (busy()) return;
        Intent picker = new Intent(Intent.ACTION_OPEN_DOCUMENT);
        picker.addCategory(Intent.CATEGORY_OPENABLE);
        // Поставщики документов по-разному маркируют .img. Формат проверяется при чтении.
        picker.setType("*/*");
        try {
            startActivityForResult(picker, PICK_IMAGE);
        } catch (ActivityNotFoundException e) {
            toast("Системный выбор файлов недоступен");
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode != PICK_IMAGE || resultCode != RESULT_OK || data == null
                || data.getData() == null || busy()) return;

        Intent prepare = new Intent(this, PipelineService.class);
        prepare.setAction(PipelineService.ACTION_PREPARE);
        prepare.setData(data.getData());
        prepare.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        try {
            startForegroundService(prepare);
            pendingImport = Pipeline.prepareCount;
            updateButtons();
        } catch (IllegalStateException | SecurityException e) {
            toast("Не удалось начать импорт: " + e.getMessage());
        }
    }

    private void renderPipeline() {
        boolean running = Pipeline.running;
        if (running) {
            pendingImport = -1;
            showingImport = true;
            progress.setVisibility(View.VISIBLE);
            progressText.setVisibility(View.VISIBLE);
            if (Pipeline.percent >= 0) {
                progress.setIndeterminate(false);
                progress.setProgress(Pipeline.percent);
            } else {
                progress.setIndeterminate(true);
            }
            StringBuilder t = new StringBuilder(Pipeline.step);
            if (Pipeline.status != null && Pipeline.status.length() > 0) {
                t.append(" • ").append(Pipeline.status);
            }
            if (Pipeline.done > 0 || Pipeline.total > 0) {
                t.append("\n").append(Pipeline.formatSize(Pipeline.done));
                if (Pipeline.total > 0) t.append(" / ").append(Pipeline.formatSize(Pipeline.total));
            }
            progressText.setText(t.toString());
            btnCancel.setVisibility(Pipeline.cancellable ? View.VISIBLE : View.GONE);
            btnCancel.setEnabled(Pipeline.cancellable);
            logView.setText(Pipeline.logText());
        } else {
            progress.setVisibility(View.GONE);
            progressText.setVisibility(View.GONE);
            btnCancel.setVisibility(View.GONE);
            if (showingImport || (pendingImport >= 0 && pendingImport != Pipeline.prepareCount)) {
                showingImport = false;
                pendingImport = -1;
                String text = Pipeline.success ? "Подготовка завершена" : "Ошибка: " + Pipeline.error;
                toast(text);
                if (Pipeline.logText().length() > 0) logView.setText(Pipeline.logText());
                refreshStatus();
            }
        }
        updateButtons();
    }

    // ---------------------------------------------------------------- actions

    private void confirmDelete() {
        new AlertDialog.Builder(this)
                .setTitle("Удалить образ?")
                .setMessage("Будет удалён /data/local/tmp/z9_stage/system.raw. "
                        + "Гостевые данные не затрагиваются.")
                .setNegativeButton("Отмена", null)
                .setPositiveButton("Удалить", (d, w) -> {
                    if (busy()) return;
                    changingSession = true;
                    updateButtons();
                    executor.execute(() -> {
                        RootShell.Result r = RootShell.run(
                                "if grep -Fq ' " + Pipeline.STAGE + "/rootfs ' /proc/self/mountinfo;"
                                        + " then exit 1; fi; rm -f " + Pipeline.STAGE + "/system.raw "
                                        + Pipeline.STAGE + "/system.raw.part "
                                        + Pipeline.STAGE + "/.image_verified", 60);
                        ui.post(() -> {
                            changingSession = false;
                            toast(r.code == 0 ? "Образ удалён" : "Не удалось удалить");
                            refreshStatus();
                        });
                    });
                })
                .show();
    }

    private void confirmStart() {
        if (!"0".equals(status.get("root"))) {
            toast("Нет root");
            return;
        }
        if (!GsiInfo.hasImage(status)) {
            toast("Сначала импортируйте образ");
            return;
        }

        int battery = (int) num(status.get("battery"));
        if (battery > 0 && battery < 10) {
            new AlertDialog.Builder(this)
                    .setTitle("Слишком низкий заряд")
                    .setMessage("Батарея: " + battery + "%.\n\n"
                            + "Для запуска GSI нужно минимум 10%. Иначе "
                            + "watchdog вернёт host почти сразу, и вы увидите "
                            + "чёрный экран.\n\nЗарядите телефон и попробуйте снова.")
                    .setPositiveButton("Понятно", null)
                    .show();
            return;
        }
        long freeKb = num(status.get("free_kb"));
        StringBuilder msg = new StringBuilder();
        msg.append("✓ Root\n✓ Образ подготовлен\n");
        msg.append(battery > 0 ? "✓ Заряд " + battery + "%" : "• Заряд неизвестен");
        msg.append("\n• Свободно ").append(freeKb > 0 ? Pipeline.formatSize(freeKb * 1024L) : "?");
        if ("1".equals(status.get("image_experimental"))) {
            msg.append("\n\nПробный профиль XGSI. Загрузка на iQOO ещё не подтверждена.");
        }
        msg.append("\n\nЭкран перейдёт в гостевую систему, приложение закроется.");
        msg.append("\nВыход: Vol Up + Vol Down 2 секунды.");
        if (autoReturnSeconds() == 0) {
            msg.append("\nАвто-возврат выключен (только при сбое).");
        } else {
            msg.append("\nАвто-возврат через ").append(autoReturnSeconds() / 60).append(" мин.");
        }
        if (checkWipe.isChecked()) {
            msg.append("\n\nВНИМАНИЕ: гостевые данные будут сброшены.");
        }
        if (battery > 0 && battery < 10) {
            msg.append("\n\nНизкий заряд: watchdog вернёт host при <5%.");
        }

        new AlertDialog.Builder(this)
                .setTitle("Запустить GSI?")
                .setMessage(msg.toString())
                .setNegativeButton("Отмена", null)
                .setPositiveButton("Запустить", (d, w) -> launchSession())
                .show();
    }

    private void launchSession() {
        if (busy()) return;
        changingSession = true;
        updateButtons();
        final int secs = autoReturnSeconds();
        final boolean wipe = checkWipe.isChecked();
        getPreferences().edit()
                .putInt(PREF_AUTOROT, spinner.getSelectedItemPosition())
                .putBoolean(PREF_WIPE, wipe)
                .putLong("launch_time", System.currentTimeMillis())
                .apply();

        toast("Запуск сессии…");
        executor.execute(() -> {
            // Сначала синхронизируем скрипты с текущим APK. Иначе после
            // обновления приложения stage запускал бы старую логику.
            try {
                Pipeline.syncPayload(MainActivity.this);
            } catch (Exception e) {
                ui.post(() -> sessionLaunchResult("Не удалось обновить скрипты: " + e.getMessage()));
                return;
            }
            RootShell.Result profile = RootShell.run(
                    "sh " + Pipeline.STAGE + "/apk_image_profile.sh launch", 900);
            if (profile.code != 0) {
                String details = profile.all().trim();
                ui.post(() -> {
                    sessionLaunchResult("Проверка профиля не пройдена");
                    if (!isFinishing() && !isDestroyed()) {
                        new AlertDialog.Builder(this)
                                .setTitle("Не удалось запустить GSI")
                                .setMessage(details.isEmpty() ? "Проверка профиля не завершилась" : details)
                                .setPositiveButton("Закрыть", null)
                                .show();
                    }
                });
                return;
            }
            if (wipe) {
                RootShell.Result wr = RootShell.run("sh " + Pipeline.STAGE + "/apk_wipe_data.sh", 120);
                if (wr.code != 0) {
                    ui.post(() -> sessionLaunchResult("Сброс данных не удался"));
                    return;
                }
            }
            String cmd = "cd " + Pipeline.STAGE
                    + " && AUTO_RETURN_SEC=" + secs
                    + " setsid sh start_bg.sh </dev/null >/dev/null 2>&1 &";
            RootShell.Result r = RootShell.run(cmd, 25);
            ui.post(() -> {
                if (r.code == 0) {
                    sessionLaunchResult("Сессия запускается. Экран скоро переключится.");
                } else {
                    sessionLaunchResult("Не удалось запустить: " + r.all());
                }
            });
        });
    }

    private void sessionLaunchResult(String message) {
        changingSession = false;
        toast(message);
        refreshStatus();
    }

    private void doReturn() {
        new AlertDialog.Builder(this)
                .setTitle("Вернуть OriginOS?")
                .setMessage("Будет выполнен 50_return.sh: остановка контейнера и "
                        + "восстановление host UI.")
                .setNegativeButton("Отмена", null)
                .setPositiveButton("Вернуть", (d, w) -> {
                    toast("Возврат host…");
                    executor.execute(() -> {
                        RootShell.Result r = RootShell.run(
                                "sh " + Pipeline.STAGE + "/50_return.sh", 180);
                        ui.post(() -> {
                            toast(r.code == 0 ? "Возврат выполнен" : "Возврат с ошибкой");
                            refreshStatus();
                        });
                    });
                })
                .show();
    }

    private void refreshLog() {
        executor.execute(() -> {
            RootShell.Result r = RootShell.run(
                    "tail -n 80 " + Pipeline.STAGE + "/data/run.log 2>/dev/null; "
                            + "echo '--- watchdog ---'; "
                            + "tail -n 30 " + Pipeline.STAGE + "/data/watchdog.log 2>/dev/null; "
                            + "echo '--- return ---'; "
                            + "tail -n 60 " + Pipeline.STAGE + "/data/return.log 2>/dev/null; "
                            + "echo '--- volpanic ---'; "
                            + "tail -n 30 " + Pipeline.STAGE + "/data/volpanic.log 2>/dev/null", 30);
            String text = r.out != null && r.out.length() > 0 ? r.out : "Журнал пуст";
            final String trimmed = trim(text, 50000);
            ui.post(() -> logView.setText(trimmed));
        });
    }

    // ---------------------------------------------------------------- utils

    private void setColor(TextView v, int colorRes) {
        v.setTextColor(getResources().getColor(colorRes, getTheme()));
    }

    private static String str(String s) {
        return s == null ? "" : s;
    }

    private static long num(String s) {
        try {
            return Long.parseLong(str(s).trim());
        } catch (Exception e) {
            return 0;
        }
    }

    private static String duration(long sec) {
        if (sec < 0) sec = 0;
        long h = sec / 3600;
        long m = (sec % 3600) / 60;
        long s = sec % 60;
        if (h > 0) return h + " ч " + m + " мин";
        if (m > 0) return m + " мин " + s + " с";
        return s + " с";
    }

    private static String dateTime(long epochSec) {
        try {
            java.text.SimpleDateFormat f =
                    new java.text.SimpleDateFormat("dd.MM.yyyy HH:mm", java.util.Locale.getDefault());
            return f.format(new java.util.Date(epochSec * 1000L));
        } catch (Exception e) {
            return String.valueOf(epochSec);
        }
    }

    private static String trim(String s, int max) {
        if (s == null) return "";
        return s.length() <= max ? s : s.substring(s.length() - max);
    }

    private void toast(String s) {
        Toast.makeText(this, s, Toast.LENGTH_LONG).show();
    }
}
