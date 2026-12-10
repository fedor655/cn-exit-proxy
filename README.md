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
- `deploy/cn-node-registry/server.py` — лёгкий HTTP API реестра портов и версий (`127.0.0.1:8446` за nginx)
- `deploy/publish-update.ps1` — сборка `CN-Exit.apk` / `cn-node-win.zip` и выкладка обновлений на VPS
- `android/` — исходники Android-приложения (`MainActivity.java`, `NodeService.java`, `ApkProvider.java`, `build-apk.ps1`)
- `node-pc/` — универсальная нода для Windows с автообновлением (`node.ps1`, `version.txt`, `build-node-win.ps1`)
- `client-ru/` — клиентский запуск (`start.bat`, `run.ps1`)
- `.env.example` — шаблон переменных окружения (реальные ключи и адреса хранятся в `.env`, который в `.gitignore`)

## Удалённое обновление
- **Windows-нода:** при старте и каждые 15 минут проверяет `GET /cn-api/version`; если вышла новая `win_version`, скачивает `cn-node-win-patch.zip` (~10 КБ), сверяет SHA-256 и перезапускается сама.
- **Android-приложение:** при открытии проверяет `GET /cn-api/version`; если `android_version_code` новее, показывает кнопку **«Обновить»**, скачивает `CN-Exit.apk`, проверяет SHA-256 и запускает штатное обновление поверх текущей версии.
- Чтобы выкатить обновление всем сразу: поднимите версию в `node-pc/version.txt` и `android/AndroidManifest.xml`, затем запустите `powershell -ExecutionPolicy Bypass -File deploy/publish-update.ps1`.

---

## Быстрый старт

### 1. Конфигурация (локально, не коммитится)
Скопируйте `.env.example` в `.env` и укажите адрес вашего VPS, API-ключ реестра и путь к SSH-ключу.

### 2. Сервер (VPS)
1. Запустите `deploy/cn-node-registry/server.py` как `systemd`-сервис с переменными окружения (`SERVER_ADDR`, `FRP_TOKEN`, `POOL_SOCKS_USER`, `POOL_SOCKS_PASS`, `POOL_API_KEY`).
2. Проксируйте `/cn-api/` и `/~!frp` в `nginx` (HTTPS/WSS), откройте диапазон `allowPorts` (`11084..11099`, `proxyBindAddr = "127.0.0.1"`) в `frps.toml` и добавьте SOCKS5-мосты в `xray` выше правила `geoip:private -> block`.

### 3. Сборка для друзей
* **Android:** положите `libfrpc.so` для нужных ABI в `android/libs/<abi>/` и запустите `powershell -ExecutionPolicy Bypass -File android/build-apk.ps1` → `out/CN-Exit.apk`.
* **Windows:** положите `frpc.exe` и `xray.exe` в `node-pc/` и запустите `powershell -ExecutionPolicy Bypass -File node-pc/build-node-win.ps1` → `out/cn-node-win.zip`.

### 4. Подключение со своего ПК
Запустите `client-ru/start.bat`. Для SSH в кампус через поднятый локальный прокси:
```sshconfig
Host smbu
    HostName 10.24.1.200
    User root
    ProxyCommand "C:\Program Files\Git\mingw64\bin\connect.exe" -S 127.0.0.1:11080 %h %p
```
