# CN Exit Proxy — универсальный обратный прокси-выход через друзей (Android + Windows + VPS)

Единая архитектура для получения выхода в сеть (включая внутренние ресурсы кампуса `10.x.x.x`) через друзей на **Android** или **Windows**, даже если у них на устройстве включён свой VPN.

```text
[Клиент (ПК)] ──(SSH-туннель)──▶ [VPS: frps + xray + registry] ◀──(WSS:8444 через GFW)── [Нода (Android APK / Windows PC)]
```

## Возможности
- **Одно универсальное приложение для всех** — не нужно собирать отдельные билды под каждого человека.
- **Автоматическая выдача портов** (`/cn-api/lease`) — нода при старте получает свободный порт из пула (`11084..11099`), привязывает его к своему `device_id` и сама переподключается.
- **Минималистичный Android APK** (`android/`) — одна кнопка по центру экрана **«Стать нодой»**, фоновый `ForegroundService` с `WakeLock` поверх встроенного `libfrpc.so`.
- **ПК-версия с обходом VPN** (`node-pc/`) — автоматически определяет физический Wi-Fi/Ethernet адаптер (`IP_UNICAST_IF`) и интерфейс EasyConnect/Sangfor, направляя трафик ноды мимо активного TUN VPN (например, `sing-tun`) и используя DoH по IP (`223.5.5.5` / `1.12.12.12`).
- **Один клик на стороне клиента** (`client-ru/start.bat`) — сам находит живую ноду через `/cn-api/nodes`, пробрасывает локальный SOCKS5 без пароля (`127.0.0.1:11080`) и открывает изолированное окно Chrome, не затрагивая основной VPN на ПК.

---

## Структура проекта
- `deploy/cn-node-registry/server.py` — лёгкий HTTP API реестра портов, версий и телеметрии логов (`127.0.0.1:8446` за nginx)
- `deploy/publish-update.ps1` — сборка `CN-Exit.apk` / `cn-node-win.zip` и выкладка обновлений на VPS (поддерживает `-ForceWin`, `-ForceAndroid`)
- `deploy/read-logs.ps1` — просмотр подробных логов подключённых устройств с VPS (`/cn-api/logs`)
- `android/` — исходники Android-приложения (`MainActivity.java`, `NodeService.java`, `ApkProvider.java`, `build-apk.ps1`)
- `node-pc/` — универсальная нода для Windows с автообновлением (`node.ps1`, `version.txt`, `build-node-win.ps1`)
- `client-ru/` — клиентский запуск (`start.bat`, `run.ps1`)
- `.env.example` — шаблон переменных окружения (реальные ключи и адреса хранятся в `.env`, который в `.gitignore`)

## Удалённое обновление и телеметрия
- **Windows-нода:** при старте и каждые 60 секунд проверяет `GET /cn-api/version`; если вышла новая `win_version` (или выставлен флаг `force_win` / `min_win_version`), скачивает `cn-node-win-patch.zip`, сверяет SHA-256 и перезапускается сама.
- **Android-приложение:** при открытии и каждые 60 секунд в сервисе проверяет `GET /cn-api/version`; при `force_android` / `min_android_version_code` блокирует старую версию, скачивает `CN-Exit.apk`, проверяет SHA-256 и запускает обновление поверх текущей версии.
- **Подробные логи с устройств:** обе платформы каждые 5 секунд отправляют в `POST /cn-api/logs` сетевые интерфейсы, маршруты, логи `xray`/`frpc` и ошибки (на сервере стоит ротация по 2 МБ на устройство). Смотреть логи: `powershell -ExecutionPolicy Bypass -File deploy/read-logs.ps1`.
- Чтобы выкатить обновление всем сразу: поднимите версию в `node-pc/version.txt` и `android/AndroidManifest.xml`, затем запустите `powershell -ExecutionPolicy Bypass -File deploy/publish-update.ps1 -ForceWin -ForceAndroid`.

---

## Быстрый старт

### 1. Конфигурация (локально, не коммитится)
Скопируйте `.env.example` в `.env` и укажите адрес вашего VPS, API-ключ реестра и путь к SSH-ключу.

### 2. Сервер (VPS)
1. Запустите `deploy/cn-node-registry/server.py` как `systemd`-сервис с переменными окружения (`SERVER_ADDR`, `FRP_TOKEN`, `POOL_SOCKS_USER`, `POOL_SOCKS_PASS`, `POOL_API_KEY`).
2. Проксируйте `/cn-api/` и `/~!frp` в `nginx` (HTTPS/WSS), откройте диапазон `allowPorts` (`11084..11099`, `proxyBindAddr = "127.0.0.1"`) в `frps.toml` и добавьте SOCKS5-мосты в `xray` выше правила `geoip:private -> block`.

### 3. Сборка для друзей
* **Android:** установите [JDK](https://adoptium.net/) 11 или новее (`javac` должен быть в `PATH`) и Android SDK с `build-tools` и `platforms` (проверено на версии 35), заполните `CN_API_URL` и `CN_API_KEY` в `.env` и запустите `powershell -ExecutionPolicy Bypass -File android/build-apk.ps1` → `out/CN-Exit.apk`.
  * SDK ищется в `ANDROID_HOME`, `ANDROID_SDK_ROOT` или `%LOCALAPPDATA%\Android\Sdk`.
  * Нативные `libfrpc.so` (сборки [frp](https://github.com/fatedier/frp) под Android) скрипт сам скачает из релиза и сверит с `android/libs.sha256`.
  * Ключ подписи создаётся при первой сборке в `%LOCALAPPDATA%\cn-exit-proxy\release.keystore`. Сохраните его копию: APK с другой подписью не установится поверх уже стоящего приложения. В git его не добавляйте.
  * API-ключ встраивается в APK, поэтому готовый файл не выкладывайте в открытый доступ.
* **Windows:** положите `frpc.exe` и `xray.exe` в `node-pc/` и запустите `powershell -ExecutionPolicy Bypass -File node-pc/build-node-win.ps1` → `out/cn-node-win.zip`.

### 4. Подключение со своего ПК
Запустите `client-ru/start.bat`. Для SSH в кампус через поднятый локальный прокси:
```sshconfig
Host smbu
    HostName 10.24.1.200
    User root
    ProxyCommand "C:\Program Files\Git\mingw64\bin\connect.exe" -S 127.0.0.1:11080 %h %p
```
