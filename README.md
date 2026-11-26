# win-isolate

Windows 11 в Docker ([dockurr/windows](https://github.com/dockur/windows)), который выходит в интернет **только** через туннель AmneziaWG. Если туннель не поднят или упал, интернета у Windows нет вообще: трафик не уходит в обход VPN.

## Как это устроено

```
 хост (Docker Desktop)
   │  :8006 (веб-консоль), :3390 (RDP)
   ▼
 ┌─────────────── сетевой namespace awg-gw ───────────────┐
 │  awg-gw:  amneziawg-go ── awg0 ══ UDP ══► VPN-сервер   │
 │            kill-switch (iptables + policy routing)     │
 │                                                        │
 │  windows: QEMU ── мост/tap ── VM Windows 11            │
 └────────────────────────────────────────────────────────┘
```

- **`awg-gw`** собирает [amneziawg-go](https://github.com/amnezia-vpn/amneziawg-go) и [amneziawg-tools](https://github.com/amnezia-vpn/amneziawg-tools) из исходников. Модуля ядра AmneziaWG в WSL2 нет, поэтому туннель работает в userspace.
- **`windows`** подключён к сети шлюза через `network_mode: service:awg-gw` и стартует только после того, как шлюз стал healthy, то есть прошёл handshake с сервером.
- Порты публикуются на `awg-gw`: так устроен `network_mode: service:`.

### Kill-switch

Включается **до** подъёма туннеля, см. [awg-gw/entrypoint.sh](awg-gw/entrypoint.sh).

**Файрвол (iptables):**

| Направление | Разрешено | Остальное |
|---|---|---|
| OUTPUT через `eth0` | только UDP до Endpoint сервера и ответы на входящие | DROP |
| OUTPUT через `awg0`, `lo`, мост VM | да | — |
| OUTPUT на `127.0.0.11` (встроенный DNS Docker) | нет, иначе DNS утекает мимо туннеля | DROP |
| FORWARD (трафик VM) | в `awg0`, входящие с хоста к VM, ответы | DROP |
| INPUT из `awg0` (новые соединения) | нет, RDP через VPN не торчит | DROP |
| IPv6 | только `lo` и `awg0` | DROP |

**Маршрутизация (второй уровень):**

```
100: lookup main suppress_prefixlength 0   # локальные сети, мост VM, /32 до Endpoint
200: lookup 51820                          # default dev awg0
300: unreachable                           # awg0 нет -> интернета нет
```

Маршрут по умолчанию через `eth0` в основной таблице остаётся, потому что dockurr ищет по нему сетевой интерфейс. Но из-за правила `suppress_prefixlength 0` обычный трафик до него не доходит.

**DNS:** `/etc/resolv.conf` перезаписывается серверами из строки `DNS =` конфига или из `AWG_DNS`. Запросы к ним идут через туннель. Если не задано ни то, ни другое, используется `1.1.1.1`.

## Требования

### Docker

- **Windows 10/11:** включи WSL2 (`wsl --install` в PowerShell от администратора, затем перезагрузка) и поставь [Docker Desktop](https://docs.docker.com/desktop/setup/install/windows-install/) с бэкендом WSL2. Для `/dev/kvm` внутри WSL2 нужна вложенная виртуализация, Windows 11 её поддерживает.
- **Linux:** поставь [Docker Engine](https://docs.docker.com/engine/install/) с плагином compose. Пользователю нужен доступ к `/dev/kvm`.

Проверка:

```powershell
docker compose version
```

### Образ Windows

Официальные ISO от Microsoft:

- Windows 11: https://www.microsoft.com/software-download/windows11, раздел «Загрузка образа диска Windows 11 (ISO)».
- Сборки Insider Preview: https://www.microsoft.com/software-download/windowsinsiderpreviewiso (нужен вход в аккаунт участника программы Windows Insider).

Путь к скачанному файлу укажи в `ISO_FILE` в `.env`.

Можно обойтись без ISO: dockurr/windows сам скачает образ по `WIN_VERSION`. Для этого удали строку с `/custom.iso` из `volumes` в `docker-compose.yaml`.

## Подготовка

1. Скопируй шаблон настроек:

   ```powershell
   Copy-Item .env.example .env
   ```

2. Экспортируй конфиг AmneziaWG в нативном формате, то есть `.conf` с параметрами `Jc`, `Jmin`, `Jmax`, `S1`, `S2`, `H1`–`H4`. Положи его сюда:

   ```
   ./amnezia/awg0.conf
   ```

   - Endpoint может быть IP или доменом. Домен резолвится один раз при старте, до включения блокировки.
   - Поддерживается один `[Peer]` и Endpoint по IPv4.
   - Строки `DNS =` и `Table =` скрипт обрабатывает сам, менять их не нужно.

3. Заполни `.env`: пути к ISO, диску VM и общей папке, порты, ресурсы VM. Полный список в разделе «Настройки».

## Запуск

```powershell
docker compose up -d --build
```

Первая сборка `awg-gw` клонирует репозитории с GitHub. Для этого у хоста должен быть доступ к интернету.

- Веб-консоль: http://localhost:8006
- RDP: `localhost:3390`

Логи и статус шлюза:

```powershell
docker logs awg-gw
```

```powershell
docker exec awg-gw awg show
```

## Проверка, что нет утечек

1. Внутри Windows открой сайт, который показывает внешний IP, и убедись, что там IP VPN-сервера.
2. Проверь DNS-утечки на любом сервисе проверки DNS leak: там должны быть только DNS из конфига.
3. Убей туннель и убедись, что интернет в Windows пропал:

   ```powershell
   docker exec awg-gw sh -c "pkill amneziawg-go; ip link del awg0"
   ```

   Через ~15 секунд сторож в `entrypoint.sh` поднимет туннель заново.

Проверка из самого шлюза:

```powershell
docker exec awg-gw wget -qO- https://ifconfig.me
```

## Настройки

Всё настраиваемое лежит в `.env` (шаблон: [`.env.example`](.env.example)), compose читает его автоматически. Если переменная не задана, берётся значение по умолчанию. Исключение: `DATA_DIR` и `ISO_FILE` обязательны, без них compose не запустится.

| Переменная | По умолчанию | Описание |
|---|---|---|
| **Шлюз** | | |
| `AWG_CONF_FILE` | `./amnezia/awg0.conf` | путь к конфигу AmneziaWG на хосте |
| `AWG_DNS` | из `DNS =` конфига, иначе `1.1.1.1` | DNS через туннель, через запятую, только IPv4 |
| `AWG_GO_REF` | `master` | ветка или тег amneziawg-go для сборки |
| `AWG_TOOLS_REF` | `master` | ветка или тег amneziawg-tools для сборки |
| `GO_VERSION` | `1.25` | версия Go для сборки |
| `ALPINE_VERSION` | `3.22` | базовый образ шлюза |
| **Порты на хосте** | | |
| `WEB_PORT` | `8006` | веб-консоль |
| `RDP_PORT` | `3390` | RDP (TCP и UDP) |
| **Windows VM** | | |
| `WIN_VERSION` | `11` | `VERSION` для dockurr/windows |
| `RAM_SIZE` | `8G` | память VM |
| `CPU_CORES` | `4` | ядра VM |
| `DISK_SIZE` | `128G` | размер диска VM |
| `REGION` | `ru-KZ` | региональные настройки |
| `KEYBOARD` | `ru-RU` | раскладка |
| **Пути на хосте** | | |
| `STORAGE_DIR` | `./windows` | диск VM |
| `DATA_DIR` | обязательно | общая папка, в Windows это `/data` |
| `ISO_FILE` | обязательно | установочный образ |

`COMMAND` (команды, которые выполняются после установки Windows) остался в compose: из-за кавычек и обратных слэшей его неудобно держать в `.env`.

Когда всё заработает, лучше закрепить `AWG_GO_REF` и `AWG_TOOLS_REF` на конкретные теги, чтобы сборка была воспроизводимой. После смены build-аргументов пересобери шлюз:

```powershell
docker compose build awg-gw
```

## Ограничения и подводные камни

- **Перезапускай оба контейнера вместе.** Если `awg-gw` перезапустится отдельно, у него будет новый сетевой namespace. Windows останется в старом и потеряет сеть: утечки не будет, но и интернета тоже. Опция `restart: true` в `depends_on` срабатывает только при командах compose.

  ```powershell
  docker compose restart awg-gw windows
  ```

- Если падает только процесс amneziawg-go, контейнер не перезапускается: сторож переподнимает туннель в том же namespace.
- Доступа из Windows в локальную сеть и к хосту (`host.docker.internal`) нет: новые соединения через `eth0` запрещены. Если он нужен, добавь в `entrypoint.sh` правило `iptables -A OUTPUT -o "$ETH" -d <сеть> -j ACCEPT` и аналогичное для FORWARD.
- IPv6 внутри туннеля для VM не натится, поэтому у Windows только IPv4.

## Файлы

```
.env.example              шаблон настроек (скопировать в .env)
.env                      твои настройки (в git не попадает)
docker-compose.yaml       сервисы awg-gw и windows
awg-gw/Dockerfile         сборка amneziawg-go + awg-tools
awg-gw/entrypoint.sh      kill-switch, маршрутизация, подъём туннеля, сторож
awg-gw/healthcheck.sh     healthy = handshake за последние ~3 минуты
amnezia/awg0.conf         конфиг AmneziaWG (добавить самому, не коммитить)
```
