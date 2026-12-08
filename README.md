# OriginGSI

**LineageOS 23.2 (Android 16) как userspace-контейнер на iQOO Z9 Turbo.**
Без перепрошивки, без изменения разделов и без затрагивания стоковых данных.

Проект запускает распакованный GSI-образ в отдельном mount namespace поверх
OriginOS: ядро и часть HAL остаются стоковыми, а framework, SurfaceFlinger,
zygote и приложения — гостевыми. Управление вынесено в Android-приложение
**OriginGSI** (Java + XML, без Gradle).

> English: a userspace LineageOS 23.2 GSI container for the iQOO Z9 Turbo
> (OriginOS 16 / Android 16), controlled by a small sideloaded APK. No stock
> partitions are modified.

---

## Возможности

- Загрузка LineageOS 23.2 до рабочего стола (SetupWizard → launcher).
- Гостевые `surfaceflinger`, `bootanimation`, `zygote64`, `system_server`.
- Тач, аппаратные кнопки, навигация, звук.
- Wi-Fi гостя и проводной ADB во время сессии.
- Выход из гостя: **Vol Up + Vol Down, удерживать 2 секунды**; после
  того как экран погаснет, кнопки можно отпустить.
- Health-watchdog: аварийный возврат при сбое загрузки, падении
  `system_server` или низком заряде.
- Импорт системного `.img` через выбор файла Android. Лаунчер проверяет
  формат ext4, разворачивает Android sparse при необходимости и устанавливает payload.
- Гостевая `/data` — разреженный ext4-образ `userdata.img` (логически
  16 ГиБ). Приложения и настройки гостя переживают выход и повторный запуск,
  а на диске образ занимает только фактически записанные блоки.
- Подготовленный образ, payload и логи хранятся в `/data/local/tmp/z9_stage`.
  Стоковые данные не изменяются.

Текущая версия APK: **1.8.10** (`versionCode 32`), пакет `com.iqoofurry.gsi`.

---

## Требования

| Что | Значение |
|---|---|
| Устройство | iQOO Z9 Turbo (PD2352 / V2352GA) |
| Прошивка | OriginOS 16 / Android 16 |
| Root | SukiSU / KernelSU (`u:r:ksu:s0`) |
| Архитектура | arm64 (GSI только 64-бит) |
| ADB | по проводу USB |
| Свободное место | от 10 ГиБ (образ ~2.7 ГиБ; гостевая `/data` растёт по мере установки) |
| Заряд | не ниже 10 %; для тяжёлых установок — выше 50 % |

Root в SukiSU временный и может теряться после перезагрузки — перед запуском
проверьте, что приложение получило `su`.

---

## Быстрый старт

### 1. Собрать APK

В форке включите GitHub Actions на вкладке **Actions**. Workflow **Build APK**
запускается при push, pull request и вручную через **Run workflow**.
Откройте выполненный запуск и скачайте артефакт **OriginGSI-APK** с APK и
его SHA-256. Каждый запуск Actions создаёт новый отладочный ключ.
Android потребует удалить предыдущий APK, если он подписан другим ключом.

Для локальной сборки нужны JDK 17 или новее и Android SDK с `build-tools/35.0.0`
и `platforms/android-34`.

```sh
SDK=/path/to/android-sdk ./gsi/gsi-launcher/build_apk.sh
```

Результат сборки появится в `gsi/gsi-launcher/dist/`.

### 2. Установить на телефон

```sh
adb push gsi/gsi-launcher/dist/z9-gsi-launcher.apk /data/local/tmp/origin-gsi.apk
adb shell pm install -r -g --user 0 /data/local/tmp/origin-gsi.apk
```

Если `adb install` падает на Incremental (`INSTALL_FAILED_MEDIA_UNAVAILABLE`),
используйте именно связку `adb push` + `pm install`, как выше.

### 3. Подготовить GSI

1. Откройте **OriginGSI** и выдайте приложению root в SukiSU.
2. Нажмите **«Импорт .img»** и выберите системный образ в хранилище.
   Для архива `.7z` или `.zip` сначала извлеките `.img`. Приложение
   подготовит образ в фоне и сохранит его как `/data/local/tmp/z9_stage/system.raw`.
3. Когда появится статус **«Образ готов к запуску»**, нажмите **«Запустить GSI»**.
   Приложение свернётся, экран перейдёт в гостевую систему.

### 4. Выйти обратно в OriginOS

**Vol Up + Vol Down, 2 секунды.** Как только экран погаснет — отпустите
кнопки: возврат уже запущен и занимает несколько секунд. Держать кнопки
дальше не нужно (долгое удержание может привести к аппаратному сбросу).
Авто-возврат по умолчанию выключен; health-watchdog срабатывает только при
сбое. Ход возврата пишется в `/data/local/tmp/z9_stage/data/return.log`.

---

## Как это работает

```
OriginOS (host)
│
├─ host kernel / binder / servicemanager / vendor HAL   (общие)
├─ host vold / gatekeeperd / netd                       (общие)
├─ host UI                                             (останавливается)
│
└─ unshare -m  →  chroot/pivot_root в $STAGE/rootfs
   ├─ guest keystore2  (свой SP, свой /data/misc/keystore)
   ├─ guest surfaceflinger
   ├─ guest bootanimation
   ├─ guest zygote64  →  system_server  →  приложения
   └─ guest /data  →  loop-ext4  $STAGE/userdata.img  (sparse, 16 ГиБ)
```

Ключевые правила:

- GSI-образ (`system.raw`) монтируется **read-only** через loop.
- Гостевая `/data` — отдельный ext4-образ в stage, смонтированный через
  loop **read-write**. Host `/data` и host-логи не трогаются; при выходе
  образ отмонтируется, при следующем запуске — `e2fsck` и повторное
  монтирование.
- Host UI останавливается на время сессии, затем поднимается обратно.
- Сеть: host и гость используют один `netd`, поэтому перед стартом гостя
  сети host очищаются, а после возврата — сети гостя.

Скрипты контейнера лежат в
`gsi/gsi-launcher/assets/scripts/`; они же попадают в APK и раскладываются
в `/data/local/tmp/z9_stage` при подготовке.

---

## Структура репозитория

```
.
├── README.md
├── .gitignore
├── .github/workflows/build-apk.yml
└── gsi/gsi-launcher/            # OriginGSI: APK-лаунчер
    ├── src/                     # Java-исходники
    ├── res/                     # layout, strings, drawables
    ├── assets/scripts/          # скрипты контейнера (payload)
    ├── assets/payload/          # бинарники payload
    ├── assets/payload.list      # sha256 файлов payload
    ├── payload.map              # карта «куда / откуда / права»
    ├── AndroidManifest.xml
    ├── build_apk.sh             # сборка без Gradle
    └── dist/
        ├── z9-gsi-launcher.apk
        └── z9-gsi-launcher.apk.sha256
```

---

## Совместимость образов

Импорт поддерживает системные ext4-образы в обычном и Android sparse формате.
После импорта OriginGSI вычисляет SHA-256 распакованного `system.raw` и выбирает
набор патчей из списка профилей текущего APK. После обновления можно
запустить уже импортированный образ: лаунчер обновит набор патчей перед
стартом. Для неизвестных образов в карточке отображается их SHA-256.

Профиль запуска есть у arm64-образа
`LineageOS-23.2-20260524-VANILLA-EXT4-GSI.img` от MisterZtr. Образы без
подходящего профиля можно импортировать, но кнопка запуска для них недоступна.
Для Samsung One UI XGSI на Android 17 (`S948BXXU6ZZKN.XGSI`) есть пробный
профиль. Его `framework.jar` использует заглушки по схеме LineageOS.
Изменены тела `IInstalld.Stub.asInterface`, `IVold.Stub.asInterface` и
`IInstalld.Default.createAppDataBatched`. Гостевой classpath строится
из APEX Samsung. Профиль хранит данные отдельно в `userdata-xgsi.img`.
Загрузка этого профиля на iQOO пока не проверена.

У Evolution X 12.4 VANILLA от 2026-12-01 есть отдельный пробный профиль
на Android 17. Он использует заглушки хранилища в собственном framework,
classpath из APEX EvoX и отдельный `userdata-evox.img`.
Лаунчер задаёт SDK 37.0 в отдельной копии системных свойств гостя и выключает
недоступную изолированную компиляцию и размытие диалогов EvoX. Патч
`services.jar` пропускает сервис виртуализации OriginOS и добавляет
гостевой TelephonyCore в список APEX для сканирования пакетов.
На iQOO с OriginOS 16 проверены первый запуск, завершение мастера
настройки и выход на рабочий стол EvoX.

`payload.map` задаёт файлы в `$STAGE/profiles/<каталог профиля>`.
Для повторной сборки JAR используются `tools/PortGsiFramework.java`
со smali-dexlib2 3.0.10 и затем `tools/restore_gsi_hiddenapi.py`.
`tools/PatchEvoxServices.java` собирает `services.jar` для указанного EvoX.

---

## Ограничения

- **Не для повседневного использования.** Это экспериментальный контейнер.
- **64-бит only.** 32-битные APK (`armeabi-v7a`) не устанавливаются и не
  запускаются: в контейнере только `zygote64`.
- **Общие vendor HAL, `gatekeeperd` и `vold`.** `keystore2` у гостя теперь
  свой (`data/misc/keystore` внутри `userdata.img`), но `gatekeeperd` и
  TEE-gatekeeper общие с host. Поэтому в гостевой системе не задавайте
  PIN/графический ключ и не записывайте отпечаток: это может затереть
  состояние host.
- **Камера намеренно отключена:** host `cameraserver` роняет гостевой
  `system_server`.
- **Wi-Fi и DNS** работают, но возможны конфликты netId между host и
  гостем; лечится перезапуском `netd` (уже автоматизировано).
- **ADB в госте — отдельный.** `/sdcard` в гостевой сессии может быть
  недоступен; установка приложений:
  `adb push app.apk /data/local/tmp/` → `pm install -r --user 0 ...`.
- **Низкий заряд.** На 10–20 % под нагрузкой возможен аппаратный сброс
  питания. Заряжайте телефон перед тестами.
- **Ребут при возврате (исправлено в 1.7.4).** В 1.7.3 `50_return.sh`
  искал гостевые процессы по подстроке `z9_stage` в `mountinfo`. Но
  `20_prepare.sh` монтирует rootfs и payload-loop'ы в host-namespace,
  поэтому эта строка была у **каждого** host-процесса: возврат находил
  ~965 «гостевых» PID и убивал host `vold`, после чего init выполнял
  `reboot_on_failure reboot,vold-failed`. В 1.7.4 гость определяется по
  корню процесса (`/proc/<pid>/root` внутри rootfs / device / loop-root),
  host-процессы под фильтр не попадают. На прошивке по-прежнему остаётся
  `reboot_on_failure` у `vold`, но теперь его никто не трогает.
- **Root теряется после перезагрузки** (особенность SukiSU).
- **Обновление до 1.7.x:** гостевая `/data` переезжает в `userdata.img`;
  данные гостя из 1.6.x автоматически не переносятся. Старый каталог
  `/data/local/tmp/z9_stage/data` остаётся на диске до ручной очистки.
- **Разблокировка без пароля (1.7.3+).** У гостя собственный `keystore2`:
  на время сессии host-экземпляр останавливается, а гость поднимает свой
  `/system/bin/keystore2` с базой в `userdata.img`. Поэтому `user 0` сам
  создаёт synthetic password и ключ-протектор на этом аппарате — пароль
  OriginOS не нужен, seed и ключи конкретного телефона больше не
  используются. Это возможно потому, что гостевой `/data` — обычный
  ext4-образ, а не настоящий FBE. Приложения, которым нужен Android
  Keystore, получают отдельный гостевой namespace; ключи host из GSI
  недоступны. По-прежнему не задавайте локскрин/PIN и отпечаток в GSI:
  `gatekeeperd` и TEE общие с host.
- Исправление bootanimation в 1.6.8 (`service.bootanim.exit` и принудительная
  яркость панели) ещё проверяется на устройстве.

---

## История версий

- **1.8.10** — запуск Evolution X 12.4 до рабочего стола на iQOO,
  подключение гостевого TelephonyCore и исправления возврата в OriginOS.
- **1.8.9** — согласование SDK Android 17, путей APEX и дескрипторов Zygote.
- **1.8.8** — пробный профиль Evolution X 12.4 с отдельными гостевыми данными.
- **1.8.7** — установка патчей, сверка хеша и запуск в одном root-вызове.
- **1.8.6** — пробный профиль Samsung XGSI с гостевыми заглушками хранилища
  и распознавание профилей из текущего APK после обновления.
- **1.8.0** — импорт локальных образов GSI и сборка APK в GitHub Actions.
- **1.7.4** — исправлен возврат: гостевые процессы определяются
  по корню, а не по строке `z9_stage` в `mountinfo`. В 1.7.3 фильтр
  совпадал с host-процессами и убивал host `vold` → перезагрузка
  (`vold-failed`). Плюс подробный лог каждого убитого гостевого PID.
- **1.7.3** — универсальная разблокировка: гость поднимает
  собственный `keystore2` и создаёт свой SP на любом Z9 Turbo, без пароля
  OriginOS и без привязки к ключам конкретного аппарата.
- **1.7.2** — надёжный выход по Vol Up + Vol Down: host
  surfaceflinger поднимается сразу после остановки гостя (экран не остаётся
  чёрным), панель удерживается включённой, gh-watchdog не включается обратно
  до перезагрузки, добавлен `return.log`.
- **1.7.1** — рабочий запуск с изолированной `/data` на разреженном
  ext4-образе `userdata.img`: passwordless seed synthetic password, GSI
  разблокируется без пароля OriginOS.
- **1.7.0** — первый выпуск со sparse `userdata.img`.

---

## Ручной запуск без APK

Если APK недоступен, но есть root, ADB и уже разложенный payload:

```sh
adb push LineageOS-23.2-20260524-VANILLA-EXT4-GSI.img /data/local/tmp/gsi-import.img
adb shell "su -c 'sh /data/local/tmp/z9_stage/apk_import_gsi.sh /data/local/tmp/gsi-import.img 2733260800'"
adb shell "su -c 'sh /data/local/tmp/z9_stage/start_bg.sh'"
```

Возврат:

```sh
su -c 'sh /data/local/tmp/z9_stage/50_return.sh'
```

---

## Безопасность

Проект не изменяет стоковые разделы, но работает с root и монтирует образы
в `/data`. Перед экспериментами сделайте резервную копию важных данных.
Автор не несёт ответственности за возможную потерю данных, блокировку
загрузчика или другие последствия.

Не публикуйте в issue и логах серийные номера устройства, ADB-ключи и
персональные данные.

---

## Credits

- Идея userspace-подхода и volume-chord — **hollowroot (NeFaniZzz)**.
- Базовая структура скриптов — адаптация **OneLineage**.
- Реализация под iQOO Z9 Turbo — **iqoofurry**.
- GSI — **MisterZtr** (SourceForge).
- LineageOS — команда **LineageOS**.
