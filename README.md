# Xray VLESS REALITY TCP Vision → Cloudflare WARP Free MASQUE → Germany VLESS REALITY

Однокомандный установщик и меню управления для **чистого Ubuntu 24.04**:

```
клиент → RU VPS :443 (VLESS REALITY TCP Vision)
       → Cloudflare WARP Free (MASQUE/HTTP2, TLS-проверка включена)
       → немецкий VLESS REALITY TCP Vision upstream
       → интернет
```

Маршрутизация **fail-closed**: российские домены/IP идут напрямую, реклама блокируется, весь остальной TCP/UDP — только через немецкий upstream, а соединение до немецкого upstream всегда идёт через `warp-out`. Прямого fallback RU → Германия и прямого маршрута клиентов в WARP нет. Если WARP или немецкий upstream недоступны, трафик клиентов блокируется, а не уходит напрямую.

## Установка одной командой

```bash
curl -fsSL https://raw.githubusercontent.com/GM-WEB-140200/XRAY-VLESS-REALITY-TCP-VISION/v1.1.1/install.sh | sudo bash
```

`install.sh` — загрузчик: он скачивает закреплённый payload релиза `v1.1.1` по HTTPS, сверяет SHA-256 с зашитым в загрузчик значением и запускает интерактивный установщик. Ветка `main` не используется.

> Почему `v1.1.1`: тег `v1.0.0` уже занят старым состоянием `main` (до появления WARP MASQUE и нового установщика) и не перезаписывается. В `v1.1.0` проверка на чистой Ubuntu 24.04 выявила конфликт `readonly ROOT_DIR` при загрузке модулей и ложную проверку TLS-сертификата MASQUE endpoint в preflight; они исправлены в `v1.1.1`. Релиз `v1.1.0` сохранён как исторический.

### Что нужно

- Чистый **Ubuntu 24.04 LTS** (`x86_64`/`amd64` или `aarch64`/`arm64`), запуск от `root`/через `sudo`.
- Не менее 512 MiB RAM (и 128 MiB свободной), не менее 1 GiB свободного места на `/`.
- Свободный входящий **TCP/443**, отсутствие установленных Xray, VPN-панелей (`x-ui`, `3x-ui`, `marzban`, `hiddify`, `sing-box`, `v2ray`), WireGuard-интерфейсов/конфигураций и официального WARP-демона.
- Исходящий HTTPS/DNS. Во внешнем firewall VPS-провайдера должен быть открыт входящий TCP/443; **SSH-доступ не закрывается**.
- Рабочая немецкая VLESS-ссылка (`security=reality`, `type=tcp`, `flow=xtls-rprx-vision`).
- Согласие с условиями Cloudflare WARP Free: <https://www.cloudflare.com/application/terms/>.

Установщик **сначала выполняет preflight** и при несовместимости завершается до изменений: проверяет ОС/архитектуру, RAM/диск, занятость TCP/443, существующие Xray/VPN-панели/конфиги/процессы/WireGuard-интерфейсы, SSH-порты, DNS, HTTPS-доступность Cloudflare API/сайта и `api.ipify.org`, а также TCP-доступность MASQUE endpoint. Он ничего не удаляет и не останавливает чужие сервисы.

### Интерактивные вопросы

Все вопросы читаются из `/dev/tty`, поэтому запуск через `curl ... | sudo bash` работает без ручного клонирования или скачивания файлов. Ввод немецкой ссылки скрыт; UUID, publicKey и shortId не выводятся в лог.

1. **Адрес российского VPS** для клиентских ссылок — определяется автоматически через `api.ipify.org`, можно заменить на домен/IP.
2. **REALITY target** — домен по умолчанию `landvps.ru`; установщик проверяет TLS 1.3, ALPN `h2` и валидность сертификата для выбранного SNI.
3. **SNI** — по умолчанию равен target.
4. **Fingerprint** — по умолчанию `firefox`, проверяется по списку поддерживаемых Xray.
5. **Имя первого клиента** — по умолчанию `main`.
6. **Немецкая VLESS-ссылка** — вводится скрыто, разбирается без вывода секретов.
7. **Условия Cloudflare WARP** — требуется явное подтверждение.

### Необязательные параметры для автоматизации

```text
--endpoint ADDR             IP или домен российского VPS
--target DOMAIN             REALITY target (по умолчанию landvps.ru)
--sni DOMAIN                REALITY SNI (по умолчанию равен target)
--fingerprint FP            fingerprint клиента (по умолчанию firefox)
--germany-link-file PATH    файл с немецкой VLESS-ссылкой (рекомендуется chmod 600)
--client-name NAME          имя первого клиента (по умолчанию main)
--no-fallback-limit         отключить limitFallbackUpload/limitFallbackDownload
--non-interactive           без вопросов; нужны --endpoint, --target, --germany-link-file, --accept-tos
--accept-tos                принять условия Cloudflare WARP
--help                      справка
```

Пример (параметры передаются загрузчику после `-s --`):

```bash
curl -fsSL https://raw.githubusercontent.com/GM-WEB-140200/XRAY-VLESS-REALITY-TCP-VISION/v1.1.1/install.sh \
  | sudo bash -s -- --non-interactive --accept-tos \
      --endpoint vpn.example.com --target landvps.ru \
      --germany-link-file /root/germany.vless --client-name main
```

## Что устанавливается

- **Xray v26.12.22** — закреплённая версия с официального релиза XTLS/Xray-core; архив `Xray-linux-64.zip` или `Xray-linux-arm64-v8a.zip` скачивается по HTTPS и сверяется по SHA-256.
- **geoip.dat / geosite.dat** из `runetfreedom/russia-v2ray-rules-dat` для правил РФ и рекламы. Установщик скачивает их с закреплённого коммита `20ca880fb8adfb883ba4d1e7f77078b8d5c3bf74` и сверяет SHA-256 (`geoip.dat`: `f945a388…dfccf`, `geosite.dat`: `2a191db8…1f500`); при несовпадении установка останавливается. `xray` получает путь к ним через `XRAY_LOCATION_ASSET=/usr/local/share/xray`.
- **systemd-сервис `xray`** (`/etc/systemd/system/xray.service`): запуск от пользователя `xray`, `NoNewPrivileges=yes`, `UMask=0077`, `Restart=on-failure`, автозапуск.
- **Модули управления** в `/usr/local/lib/xray-reality/`, команда `xray-reality` в `/usr/local/bin/xray-reality`.

### WARP Free через MASQUE (основной транспорт)

Используется бесплатная регистрация нового устройства Cloudflare WARP через `https://api.devices.cloudflare.com/v0a4471`:

- P-256 (`secp256r1`) ключ, `tunnel_type=masque`, `warp_enabled=true`;
- `warp-out` — исходящий Xray с `protocol: "masque"`, endpoint `162.159.198.2:443`, SNI `www.cloudflare.com`, ALPN `["h2"]`;
- TLS-проверка включена, `allowInsecure`/`insecure`/`skipCertVerify` запрещены; `curl -k` не используется;
- регистрация и ключи хранятся только на сервере: `/etc/xray-reality-menu/` — `0700 root:root`, `reg.json` — `0600 root:root`;
- официальный WARP-демон, `warp-cli`, системный TUN и WireGuard по умолчанию **не используются**. WireGuard оставлен только как экспериментальный ручной fallback в меню WARP для сетей без фильтрации UDP; установщик его никогда не выбирает.

### WireGuard как ручной fallback (необязательно)

В меню `xray-reality` → «Управление WARP MASQUE» есть экспериментальный импорт WireGuard-профиля WARP (`.conf`). Он:

- не используется установщиком и не является транспортом по умолчанию;
- требует `noKernelTun: true` (пользовательский режим Xray, без системного TUN);
- требует корректные `Reserved`/`client_id` из профиля — случайные байты не подставляются;
- подходит только если на сервере не фильтруется UDP; в противном случае нужен MASQUE.

После импорта каскад остаётся fail-closed: `cascade-admin` всё так же использует `dialerProxy: warp-out`, а маршрута клиентов напрямую в `warp-out` нет.

### Fail-closed конфигурация Xray

Inbound: `vless-reality-in`, `0.0.0.0:443`, VLESS + REALITY, TCP, flow `xtls-rprx-vision`, `show: false`, fallback-лимиты (если не передан `--no-fallback-limit`).

Outbounds: ровно `direct` (`freedom`), `block` (`blackhole`), `cascade-admin` (немецкий VLESS + REALITY TCP Vision), `warp-out` (MASQUE).

Правила маршрутизации (именно в этом порядке):

1. RU-домены (`ext:geosite.dat:ru-available-only-inside`, `.ru`, `.su`, `.xn--p1ai`) → `direct`.
2. RU IP (`ext:geoip.dat:ru`) → `direct`.
3. Реклама (`geosite:category-ads-all`) → `block`.
4. весь остальной TCP/UDP без ограничений по домену/IP/порту/пользователю → `cascade-admin`.

У `cascade-admin` обязательно `streamSettings.sockopt.dialerProxy: "warp-out"` и `domainStrategy: "ForceIPv4"`. Любой маршрут на `warp-out`, балансировщик или иной outbound отклоняется валидатором `lib/deployment.py` до применения конфигурации.

### Права на секреты

| Путь | Права |
|---|---|
| `/usr/local/etc/xray/config.json` | `0640 root:xray` |
| `/usr/local/etc/xray/backups/` | `0700 root:xray` |
| `/etc/xray-reality-menu/` | `0700 root:root` |
| `/etc/xray-reality-menu/state.json` | `0600 root:root` |
| `/etc/xray-reality-menu/warp-masque/` | `0700 root:root` |
| `/etc/xray-reality-menu/warp-masque/reg.json` | `0600 root:root` |

Резервные копии конфигурации/состояния создаются в `backups/` с ограниченными правами. Безопасный диагностический отчёт не выводит токены, UUID, ключи, ссылки и пароли.

## После установки

Установка считается успешной только после реальной проверки сети:

- **A)** WARP MASQUE only — внешний IP Cloudflare WARP, `warp=on` в `cloudflare.com/cdn-cgi/trace`;
- **B)** немецкий upstream через WARP — внешний IP совпадает с немецким upstream;
- **C)** основной VLESS REALITY через loopback-клиент — внешний IP также немецкий upstream.

Если проверка не пройдена, установщик завершается с ошибкой (fail-closed), даже если `xray run -test` прошёл.

### Меню управления

```bash
sudo xray-reality
```

Пункты:

1. Показать статус сервера
2. Показать состояние MASQUE
3. Проверить каскад (WARP / Германия / основной VLESS)
4. Добавить клиента
5. Удалить клиента
6. Показать VLESS-ссылку и QR **одного** клиента
7. Перезапустить Xray
8. Безопасный диагностический отчёт
9. Заменить немецкий upstream (через текущий WARP)
10. Управление WARP MASQUE (статус / перерегистрация / экспериментальный WireGuard-профиль)
11. Обновить RU geo-файлы

Ссылки и QR показываются только для выбранного клиента; список всех секретов одновременно не выводится.

После добавления клиента Xray перезапускается с резервной копией и автоматическим откатом, если новая конфигурация не проходит валидатор или `xray run -test`.

### UFW и firewall провайдера

- Если UFW активен, установщик сначала добавляет правила для обнаруженных SSH-портов, затем `443/tcp`, и перезагружает UFW. Существующие правила не удаляются.
- Если UFW не активен, установщик его не включает: только добавляет правило `443/tcp` и предупреждает проверить SSH при будущем включении.
- Внешний firewall VPS-провайдера настраивается отдельно: открой входящий TCP/443, SSH не закрывай.

### Удаление

```bash
sudo bash /usr/local/lib/xray-reality/uninstall.sh
```

Если установка прервалась до установки модулей (например, на этапе загрузки), тот же скрипт можно запустить из релиза:

```bash
curl -fsSL https://raw.githubusercontent.com/GM-WEB-140200/XRAY-VLESS-REALITY-TCP-VISION/v1.1.1/uninstall.sh | sudo bash
```

Скрипт спрашивает подтверждение (или `--yes` для неинтерактивного запуска), останавливает/отключает `xray`, удаляет только известные файлы проекта (`/usr/local/etc/xray`, `/usr/local/share/xray`, `/etc/xray-reality-menu`, `/usr/local/lib/xray-reality`, бинарник/launcher и unit). SSH, UFW, системные пакеты и системный пользователь `xray` не удаляются. При необходимости правило UFW для 443/tcp удали вручную.

## Проверки и тесты

В репозитории:

- `tests/test_deployment.py` — Python unit-тесты: разбор VLESS-ссылки, сборка MASQUE outbound, fail-closed конфигурация, отклонение прямого fallback/маршрута в `warp-out`, проверка `dialerProxy`, прав/секретов на уровне CLI, строгий optional WireGuard fallback, `xray run -test` при заданном `XRAY_BIN`.
- `tests/test-warp-transport.sh` — валидатор `cascade/warp-outbound.jq`, MASQUE/legacy WireGuard фикстуры, `xray run -test`; синтетические P-256 ключи генерируются во время теста и не хранятся в Git.
- `tests/test-installer-safety.sh` — статические проверки: закреплённый релиз и SHA-256 payload, preflight до изменений, `/dev/tty`, запрет `curl -k`/HTTP/официального WARP-демона, права секретов, systemd unit, пункты меню, отсутствие секретов/ссылок в репозитории.
- `health/check-cascade.sh` — реальные проверки A/B/C на установленном сервере.
- `health/safe-report.sh` — безопасный диагностический отчёт.
- CI (`.github/workflows/validate-shell.yml`): `bash -n`, ShellCheck, Python unit-тесты, закреплённый Xray v26.12.22 с проверкой SHA-256, закреплённые geo-файлы с проверкой SHA-256, фикстуры, `xray run -test`. CI использует только синтетические ключи/фикстуры и не содержит боевых секретов.
- `scripts/build-release.sh 1.1.1` собирает детерминированный архив payload (`xray-reality-installer-v1.1.1.tar.gz`) без `install.sh`; SHA-256 архива закрепляется в `install.sh` (поэтому хеш и загрузчик не образуют циклическую зависимость).

Локальный запуск:

```bash
bash -n install.sh installer/main.sh xray-reality-menu.sh uninstall.sh lib/common.sh \
  warp/warp-lib.sh warp/warp-menu.sh cascade/cascade-lib.sh cascade/cascade-setup.sh \
  cascade/renew-geo.sh health/check-cascade.sh health/safe-report.sh \
  tests/test-warp-transport.sh tests/test-installer-safety.sh
python3 -m unittest discover -s tests -p 'test_*.py' -v
bash tests/test-installer-safety.sh
```

## Ограничения

- Только чистая Ubuntu 24.04; установка поверх существующего Xray/VPN-сервера не поддерживается и прерывается preflight.
- Cloudflare WARP Free — сторонний сервис с собственными условиями и доступностью; регистрация требует согласия с ToS и исходящего HTTPS к `api.devices.cloudflare.com`. Установщик не использует WARP+ и платные функции.
- Немецкий upstream должен быть доступен **через WARP** с российского VPS; при блокировке WARP или недоступности upstream клиентский трафик блокируется (fail-closed), прямого RU → Германия fallback нет.
- Проверка внешнего IP выполняется по IPv4; при другой сетевой конфигурации upstream (например, IPv6-only) потребуется отдельная адаптация.
- Обновление geo-файлов выполняется вручную через меню (пункт 11); при ошибке прежние файлы восстанавливаются.
- Это не официальный клиент Cloudflare; используются публичный API регистрации WARP и MASQUE-транспорт Xray.
