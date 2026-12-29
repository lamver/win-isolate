# win-isolate

Windows 11 в Docker ([dockurr/windows](https://github.com/dockur/windows)), который выходит в интернет **только** через VPN-туннель: **AmneziaWG**, **VLESS** или **каскад** из них. Если туннель не поднят или упал, интернета у Windows нет вообще: трафик не уходит в обход VPN.

## Как это устроено

```
 хост (Docker Desktop)
   │  :8006 (веб-консоль), :3390 (RDP)
   ▼
 ┌──────────────── сетевой namespace vpn-gw ────────────────┐
 │  vpn-gw:  awg:   amneziawg-go ── awg0 ══ UDP ══► сервер  │
 │           vless: sing-box ───── tun0 ══ TCP ══► сервер   │
 │           cascade: VLESS внутри AmneziaWG (hop1)         │
 │           kill-switch (iptables + policy routing)        │
 │                                                          │
 │  windows: QEMU ── мост/tap ── VM Windows 11              │
 └──────────────────────────────────────────────────────────┘
```

- **`vpn-gw`** — один образ на все протоколы, нужный выбирается переменной `GW_PROTOCOL`:
  - `awg`: [amneziawg-go](https://github.com/amnezia-vpn/amneziawg-go) и [amneziawg-tools](https://github.com/amnezia-vpn/amneziawg-tools) собираются из исходников. Модуля ядра AmneziaWG в WSL2 нет, поэтому туннель работает в userspace.
  - `vless`: [sing-box](https://github.com/SagerNet/sing-box) в режиме TUN, бинарник берётся из официального образа.
  - `cascade`: AmneziaWG до первого сервера, внутри него VLESS до второго.
- **`windows`** подключён к сети шлюза через `network_mode: service:vpn-gw` и стартует только после того, как шлюз стал healthy, то есть туннель реально работает.
- Порты публикуются на `vpn-gw`: так устроен `network_mode: service:`.

### Kill-switch

Включается **до** подъёма туннеля, см. [gateway/entrypoint.sh](gateway/entrypoint.sh). Ниже `tun` — это `awg0` или `tun0` в зависимости от протокола.

**Файрвол (iptables):**

| Направление | Разрешено | Остальное |
|---|---|---|
| OUTPUT через `eth0` | только до IP:порта VPN-сервера (UDP для awg, TCP для vless; в каскаде — только до первого хопа) и ответы на входящие | DROP |
| OUTPUT через `tun`, `lo`, мост VM | да | — |
| OUTPUT на `127.0.0.11` (встроенный DNS Docker) | нет, иначе DNS утекает мимо туннеля | DROP |
| FORWARD (трафик VM) | в `tun`, входящие с хоста к VM, ответы | DROP |
| INPUT/FORWARD из `awg0` (новые соединения) | нет, RDP через VPN не торчит. Исключение — `VPN_INBOUND_RDP=on`, см. ниже | DROP |
| IPv6 | только `lo` и `tun` | DROP |

**Маршрутизация (второй уровень):**

```
100: lookup main suppress_prefixlength 0   # локальные сети, мост VM, /32 до сервера
200: lookup 51820                          # default dev awg0 / tun0
300: unreachable                           # туннеля нет -> интернета нет
```

Маршрут по умолчанию через `eth0` в основной таблице остаётся, потому что dockurr ищет по нему сетевой интерфейс. Но из-за правила `suppress_prefixlength 0` обычный трафик до него не доходит.

**DNS:** `/etc/resolv.conf` перезаписывается серверами из `GW_DNS`, для awg — из строки `DNS =` конфига. Если не задано ни то, ни другое, используется `1.1.1.1`. Запросы к ним идут через туннель.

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

1. Скопируй шаблон настроек и создай папку для конфигов:

   ```powershell
   Copy-Item .env.example .env
   ```

   ```powershell
   New-Item -ItemType Directory -Force config
   ```

2. Выбери протокол в `.env` (`GW_PROTOCOL`) и добавь его настройки, как описано ниже.

3. Заполни остальное в `.env`: пути к ISO, диску VM и общей папке, порты, ресурсы VM. Полный список в разделе «Настройки».

### AmneziaWG (`GW_PROTOCOL=awg`)

Экспортируй конфиг AmneziaWG в нативном формате, то есть `.conf` с параметрами `Jc`, `Jmin`, `Jmax`, `S1`, `S2`, `H1`–`H4`. Положи его в `config/awg0.conf`.

- Endpoint может быть IP или доменом. Домен резолвится один раз при старте, до включения блокировки.
- Поддерживается один `[Peer]` и Endpoint по IPv4.
- Строки `DNS =` и `Table =` скрипт обрабатывает сам, менять их не нужно.

### VLESS (`GW_PROTOCOL=vless`)

Вставь ссылку в `.env`. Её обязательно нужно взять в **одинарные кавычки**, иначе `#` и `&` в ней сломают разбор:

```
GW_PROTOCOL=vless
VLESS_URI='vless://uuid@server.example.com:443?type=tcp&security=reality&pbk=...&sid=...&sni=...&fp=chrome&flow=xtls-rprx-vision#name'
```

Что поддерживается в ссылке:

| Параметр | Значения |
|---|---|
| `type` | `tcp` (`raw`), `ws`, `grpc`, `httpupgrade` |
| `security` | `none`, `tls`, `reality` (с `pbk`, `sid`) |
| прочее | `flow`, `sni`, `fp`, `alpn`, `host`, `path`, `serviceName` |

- **Не поддерживаются:** транспорт `xhttp`/`splithttp` (он есть только в Xray), `tcp` с `headerType=http` и IPv6-адрес сервера.
- По UDP (DNS, QUIC) трафик идёт через VLESS UDP. Сервер должен его поддерживать, в Xray это работает по умолчанию.

Если ссылки не хватает, можно положить свой конфиг sing-box в `config/sing-box.json`, а `VLESS_URI` оставить пустым. Требования к нему:

- ровно один inbound типа `tun`;
- хотя бы один outbound `vless`, сервер берётся из первого.

Скрипт сам подменит адрес сервера на IP и выключит у TUN `auto_route`, `auto_redirect` и `strict_route`: маршрутизацией занимается kill-switch.

### Каскад AmneziaWG → VLESS (`GW_PROTOCOL=cascade`)

```
 Windows ─► tun0 (VLESS) ─► hop1 (AmneziaWG) ─► сервер 1 ─► VLESS-сервер ─► интернет
```

Провайдер видит только первый сервер, VLESS-сервер видит адрес первого сервера, а не твой. Сайты видят IP VLESS-сервера.

1. Положи конфиг первого хопа в `config/hop1.conf`: обычный `.conf` AmneziaWG, как для `awg`. Подойдёт и Cloudflare WARP, если его конфиг в этом формате.
2. В `.env` укажи режим и ссылку второго хопа:
   ```
   GW_PROTOCOL=cascade
   VLESS_URI='vless://...'
   ```
   Вместо ссылки можно использовать `config/sing-box.json`, как в режиме `vless`.

- **Серверы должны быть разными.** Если у хопов один IP, шлюз остановится с ошибкой.
- `DNS =` из `hop1.conf` не используется. DNS задаётся в `GW_DNS`, по умолчанию `1.1.1.1`, запросы идут через оба хопа.
- `VPN_INBOUND_RDP` и `VPN_INBOUND_SSH` в каскаде не работают.
- Если первый хоп упал, VLESS напрямую не пойдёт: интернета не будет.

Если шлюз `unhealthy`, посмотри, какой хоп не отвечает:

```powershell
docker inspect --format "{{json .State.Health}}" vpn-gw
```

## Запуск

```powershell
docker compose up -d --build
```

Первая сборка `vpn-gw` клонирует репозитории с GitHub и скачивает образ sing-box. Для этого у хоста должен быть доступ к интернету.

- Веб-консоль: http://localhost:8006
- RDP: `localhost:3390`
- SSH: `ssh -p 2222 Docker@localhost`, см. раздел «Удалённый терминал (SSH)»

Логи шлюза:

```powershell
docker logs vpn-gw
```

Статус туннеля AmneziaWG:

```powershell
docker exec vpn-gw awg show
```

## Проверка, что нет утечек

1. Внутри Windows открой сайт, который показывает внешний IP, и убедись, что там IP VPN-сервера.
2. Проверь DNS-утечки на любом сервисе проверки DNS leak: там должны быть только DNS через туннель.
3. Убей туннель и убедись, что интернет в Windows пропал. Через ~15 секунд сторож в `entrypoint.sh` поднимет его заново.

   AmneziaWG:

   ```powershell
   docker exec vpn-gw sh -c "pkill amneziawg-go; ip link del awg0"
   ```

   VLESS:

   ```powershell
   docker exec vpn-gw pkill sing-box
   ```

Проверка из самого шлюза:

```powershell
docker exec vpn-gw curl -s https://ifconfig.me
```

## Подключение по RDP через VPN (с Мака и откуда угодно)

У шлюза есть адрес внутри сети AmneziaWG: это `Address` из `awg0.conf`, например `10.8.1.8`. Если подключить второе устройство к тому же серверу AmneziaWG, оно сможет зайти на Windows по RDP по этому адресу. Порты в интернет открывать не нужно, сторонние серверы не участвуют.

```
 Мак (AmneziaVPN, свой ключ, 10.8.1.9)
   ══ туннель ══► сервер AmneziaWG ══ туннель ══► vpn-gw 10.8.1.8:3389 ──► VM Windows
```

По умолчанию это выключено: kill-switch отбрасывает все новые соединения из туннеля.

**Как включить:**

1. В `.env`:
   ```
   VPN_INBOUND_RDP=on
   ```
   Пересоздай контейнеры:
   ```powershell
   docker compose up -d --force-recreate vpn-gw windows
   ```
   В `docker logs vpn-gw` должна появиться строка `входящий RDP из VPN: 10.8.1.0/24 -> 10.8.1.8:3389 -> VM 20.20.20.21:3389`.

2. **Смени пароль Windows.** Стандартный `admin` нельзя оставлять: RDP будет доступен всем клиентам этого VPN-сервера.

3. На Маке создай в AmneziaVPN **отдельное подключение** к тому же серверу (свой ключ, «Поделиться» с новым именем пользователя) и подключись.

4. Проверь связь и подключайся:
   ```
   ping 10.8.1.8
   ```
   RDP-клиент на Маке: Windows App из App Store (бесплатный, от Microsoft) или открытый FreeRDP (`brew install freerdp`). Адрес `10.8.1.8`, порт по умолчанию, логин `Docker`.

**Что открывается и что нет:**

| | |
|---|---|
| Кому разрешено | только адресам из `VPN_INBOUND_SRC`, по умолчанию `/24` от адреса шлюза (`10.8.1.0/24`) |
| Что разрешено | только RDP (3389 TCP/UDP), SSH (22, если `VPN_INBOUND_SSH=on`) и ping шлюза |
| Остальное из туннеля | по-прежнему DROP |
| Исходящий трафик | не меняется: только через туннель |

**Если не подключается:**

- `ping` не проходит: скорее всего, сервер не пропускает трафик между клиентами. Проверь на сервере, что форвардинг `wg0 → wg0` (у Amnezia интерфейс внутри Docker-контейнера сервера) разрешён.
- `ping` проходит, а RDP нет: проверь IP виртуальной машины. dockurr по умолчанию даёт ей `20.20.20.21`, но в другой версии адрес может отличаться. Посмотри в логах `docker logs windows` и, если нужно, поправь `VM_IP` в `.env`.
- Работает только с `GW_PROTOCOL=awg`. У VLESS нет адреса внутри VPN, на который можно подключиться.

## Удалённый терминал (SSH)

В Windows включается встроенный OpenSSH Server, оболочка по умолчанию — PowerShell. Подключаться можно с любого компьютера с `ssh`, в том числе с Мака.

### Включить SSH в Windows

**При новой установке** ничего делать не нужно. Папка [`oem/`](oem) монтируется в контейнер, и dockurr в конце установки запускает [`oem/install.bat`](oem/install.bat). Тот вызывает [`oem/ssh.ps1`](oem/ssh.ps1), который:

- ставит OpenSSH Server: сначала как компонент Windows, а если не вышло (например, выключен Windows Update) — официальной сборкой [Win32-OpenSSH](https://github.com/PowerShell/Win32-OpenSSH) с GitHub;
- включает автозапуск службы `sshd` и запускает её;
- добавляет правило файрвола для порта 22;
- делает PowerShell оболочкой по умолчанию.

Лог работы скрипта: `C:\OEM\ssh.log` внутри Windows.

**На уже установленной Windows** `install.bat` не запустится, скрипт нужно выполнить вручную. Положи `oem\ssh.ps1` в папку `DATA_DIR` на хосте. Внутри Windows она видна как сетевая папка `\\host.lan\Data`. Затем открой PowerShell **от администратора** и выполни:

```powershell
powershell -ExecutionPolicy Bypass -File \\host.lan\Data\ssh.ps1
```

### Подключиться

**С хоста или из локальной сети** — через порт `SSH_PORT` (по умолчанию 2222):

```
ssh -p 2222 Docker@localhost
```

С другой машины в локальной сети вместо `localhost` укажи IP хоста.

**Через VPN, с Мака откуда угодно** — включи в `.env`:

```
VPN_INBOUND_SSH=on
```

Пересоздай контейнеры и подключайся к адресу Windows в VPN, как в разделе про RDP через VPN:

```
ssh Docker@10.8.1.8
```

### Вход по ключу (рекомендуется)

Пароль `admin` для SSH особенно опасен: его подбирают автоматически. Лучше настроить вход по ключу, а вход по паролю выключить.

1. На Маке создай ключ, если его ещё нет:
   ```
   ssh-keygen -t ed25519
   ```
2. Добавь содержимое `~/.ssh/id_ed25519.pub` в Windows. Пользователь `Docker` — администратор, поэтому ключи для него берутся из общего файла, а не из профиля пользователя. В PowerShell от администратора:
   ```powershell
   Add-Content -Path C:\ProgramData\ssh\administrators_authorized_keys -Value 'ssh-ed25519 AAAA... you@mac'
   ```
   ```powershell
   icacls C:\ProgramData\ssh\administrators_authorized_keys /inheritance:r /grant "*S-1-5-32-544:F" /grant "SYSTEM:F"
   ```
   Без второй команды `sshd` проигнорирует файл: он требует, чтобы файл был доступен только администраторам и SYSTEM.
3. Проверь, что вход по ключу работает. Затем выключи вход по паролю: в `C:\ProgramData\ssh\sshd_config` поставь `PasswordAuthentication no` и перезапусти службу:
   ```powershell
   Restart-Service sshd
   ```

## Настройки

Всё настраиваемое лежит в `.env` (шаблон: [`.env.example`](.env.example)), compose читает его автоматически. Если переменная не задана, берётся значение по умолчанию. Исключение: `DATA_DIR` и `ISO_FILE` обязательны, без них compose не запустится.

| Переменная | По умолчанию | Описание |
|---|---|---|
| **Шлюз** | | |
| `GW_PROTOCOL` | `awg` | `awg`, `vless` или `cascade` |
| `CONFIG_DIR` | `./config` | папка с конфигами на хосте (`awg0.conf`, `hop1.conf`, `sing-box.json`) |
| `VLESS_URI` | пусто | ссылка `vless://...` в одинарных кавычках, для `vless` и `cascade` |
| `GW_DNS` | для awg из `DNS =` конфига, иначе `1.1.1.1` | DNS через туннель, через запятую, только IPv4 |
| `SINGBOX_LOG_LEVEL` | `warn` | уровень логов sing-box |
| `VPN_INBOUND_RDP` | `off` | `on` разрешает RDP к Windows по её адресу в VPN, только для awg |
| `VPN_INBOUND_SRC` | `/24` от `Address` | подсеть, из которой разрешены RDP и SSH через VPN |
| `VPN_INBOUND_SSH` | `off` | `on` разрешает SSH к Windows по её адресу в VPN, только для awg |
| `VM_IP` | `20.20.20.21` | IP виртуальной машины внутри контейнера `windows` |
| **Сборка шлюза** | | |
| `AWG_GO_REF` | `master` | ветка или тег amneziawg-go |
| `AWG_TOOLS_REF` | `master` | ветка или тег amneziawg-tools |
| `SINGBOX_VERSION` | `latest` | тег образа `ghcr.io/sagernet/sing-box` |
| `GO_VERSION` | `1.25` | версия Go |
| `ALPINE_VERSION` | `3.22` | базовый образ шлюза |
| **Порты на хосте** | | |
| `WEB_PORT` | `8006` | веб-консоль |
| `RDP_PORT` | `3390` | RDP (TCP и UDP) |
| `SSH_PORT` | `2222` | SSH к Windows |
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

Когда всё заработает, лучше закрепить `AWG_GO_REF`, `AWG_TOOLS_REF` и `SINGBOX_VERSION` на конкретные теги, чтобы сборка была воспроизводимой. После смены build-аргументов пересобери шлюз:

```powershell
docker compose build vpn-gw
```

После смены протокола или конфига перезапусти оба контейнера, см. ниже.

## Ограничения и подводные камни

- **Перезапускай оба контейнера вместе.** Если `vpn-gw` перезапустится отдельно, у него будет новый сетевой namespace. Windows останется в старом и потеряет сеть: утечки не будет, но и интернета тоже. Опция `restart: true` в `depends_on` срабатывает только при командах compose.

  ```powershell
  docker compose up -d --force-recreate vpn-gw windows
  ```

- Если падает только процесс amneziawg-go или sing-box, контейнер не перезапускается: сторож переподнимает туннель в том же namespace.
- Доступа из Windows в локальную сеть и к хосту (`host.docker.internal`) нет: новые соединения через `eth0` запрещены. Если он нужен, добавь в `entrypoint.sh` правило `iptables -A OUTPUT -o "$ETH" -d <сеть> -j ACCEPT` и аналогичное для FORWARD.
- IPv6 через туннель для VM не натится, поэтому у Windows только IPv4.

## Файлы

```
.env.example               шаблон настроек (скопировать в .env)
.env                       твои настройки (в git не попадает)
docker-compose.yaml        сервисы vpn-gw и windows
gateway/Dockerfile         сборка amneziawg-go + awg-tools, sing-box
gateway/entrypoint.sh      kill-switch, маршрутизация, подъём туннеля, сторож
gateway/vless-config.sh    разбор vless:// и генерация конфига sing-box
gateway/healthcheck.sh     awg: свежий handshake; vless и cascade: HTTP-запрос через tun0
oem/install.bat            dockurr запускает его в конце установки Windows
oem/ssh.ps1                включает OpenSSH Server в Windows
config/                    awg0.conf / hop1.conf / sing-box.json (добавить самому, в git не попадает)
```
