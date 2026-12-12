# singA

TProxy клиент для arm64 роутеров на OpenWrt. Ядро - sing-box-lx с поддержкой xhttp, aWG2/aWG3.x, masque. С раздельным туннелированием и гигиеной DNS, c GUI на порту `1104`.

```sh
sh -c "$(curl -sL https://raw.githubusercontent.com/infinjest/singA/main/install.sh)"
```

---

## Возможности

**Протоколы и импорт**
- amneziaWG 2.0 и 3.x: импорт `amnezia_config.vpn` из AmneziaVPN или конфига WARP `.conf` (см. [warpscout](https://github.com/vernette/warpscout))
- WARP через masque-h2: импорт конфига WARP `.conf`, генерированного warpscout. SNI в добавленном узле можно отредактировать из панели
- vless + xhttp/tcp + reality: импорт по ссылке `vless://`
- hysteria2: ссылки `hysteria2://` и `hy2://`, обфускация salamander и gecko, port hopping
- NaiveProxy: ссылка `naive+https://` (HTTP/2, TCP) в стандарте DuckSoft; нужно полное ядро (см. «Остальное/Ядро»)

**Маршрутизация - режимы, исключения**
- 3 режима: 1) всё в прокси; 2) всё в прокси, кроме РУ (рекомендуется, по умолчанию); 3) обход РКН: в прокси только заблокированное и замедленное в РФ
- Правила (исключения) работают во всех режимах. Поле Источник поддерживает порты, поле Домены - синтаксис `geosite:<категория>` с автодополнением. Действия: `Proxy`, `Direct`, `Dedicated`, `Reject`

**DNS**
- Заблокированные домены резолвятся через DoH, остальные через локальный DNS; в полях «свой» можно указать до 3 адресов через запятую (группа с отказоустойчивостью)
- Свои DNS-записи (hosts)

**Хардкод**
- Блокировка QUIC (UDP/443): клиенты откатываются на TCP
- Блокировка IPv6 для LAN и роутера: клиенты откатываются на IPv4
- Блокировка прямых запросов к публичным DNS-резолверам в обход ядра

<details>

<summary>Остальное</summary>

**Выделенные узлы (Dedicated)**
- Флажок «Dedicated» у узла (ручного или из подписки) выводит его из общего пула: он получает только трафик правил с действием `Dedicated`, остальное идёт через общий пул, оба туннеля работают одновременно
- Пример: YouTube через vless/TCP, остальное через hy2/UDP. Отметьте vless-узел и добавьте правило `geosite:youtube` с действием `Dedicated`
- Последний узел общего пула отметить нельзя; у выделенных узлов нет Watchdog

**Узлы, надёжность, обслуживание**
- При двух и более узлах автовыбор: самый быстрый (по умолчанию), `failover` или `round_robin`
- Если все узлы выключены, ядро останавливается; при включении узла запускается снова
- Watchdog (по умолчанию): раз в минуту качает ≥ 20 КБ по HTTPS через активный узел; при двух неудачах подряд закрепляет лучший рабочий узел. ~45 МБ трафика в сутки
- «Seen as» (кнопка «Обновить локацию»): страна выхода каждого узла так, как её увидит клиент за роутером
- GOMEMLIMIT (по умолчанию 75 МиБ) защищает роутеры с 256 МБ RAM от OOM-kill; в шапке показан RSS sing-box
- Обновление ядра из панели: проверка SHA256SUMS и места на flash, проверка нового бинарника и конфигурации до замены, откат, если новое ядро не запустилось
- Автообновление подписок и баз правил по расписанию, кнопка у даты баз обновляет их сразу
- Просмотр лога sing-box в панели; уровень логирования выбирается там же и применяется сразу

**Ядро**
- Ядро ставится и обновляется из релизов этого репозитория (`.github/workflows/mirror-singbox.yml`). Вариант выбирается при установке (опция UCI `core_variant`, `lean` по умолчанию):
  - `lean` - облегчённая сборка на основе sing-box-lx, только нужные singA теги (список в комментариях workflow и в описании релиза), около 43 МБ; без NaiveProxy. Релиз `<тег>-singa-lean`, он же latest
  - `full` - полное ядро апстрима для роутеров (статический musl), зеркало без изменений, релиз `<тег>-full`; с NaiveProxy, около 75 МБ. На устройствах с flash ≤128 МБ места может не хватить

</details>

---

## Поддерживаемое оборудование

Проект тестируется на Netis NX31 (MT7981, arm64; 256MB RAM, 128MB Flash) на OpenWrt 25.12.4. Ожидается работа на других сетевых устройствах архитектуры arm64.

---

## Установка

```sh
sh -c "$(curl -sL https://raw.githubusercontent.com/infinjest/singA/main/install.sh)"
```

Установщик спрашивает вариант ядра, разворачивает все компоненты, создаёт UCI-конфиг с дефолтами и регистрирует сервис в procd. Существующая конфигурация не перезаписывается.

После установки:

```sh
sh /usr/sbin/singbox-integrity-test   # интеграционные тесты (после чистой установки)
sh /usr/sbin/singbox-compiler-test    # проверка JSON для всех режимов
sh /etc/sing-box/update-rules.sh      # обновление баз вручную, перезапуск ядра
sh /usr/sbin/singbox-uninstall        # удаление; --purge удаляет UCI-конфиг и добавленные пакеты
```

---

<details>

<summary>Стек</summary>

| Компонент | Роль |
|---|---|
| [sing-box-lx](https://github.com/Leadaxe/sing-box-lx) | ядро (форк sing-box от Leadaxe с поддержкой xhttp, aWG2/aWG3.x). Latest release - источник для обеих сборок (lean собирается, full зеркалируется) |
| nftables TProxy | перехват трафика |
| RPCD + UCI | API и хранение конфигурации |
| Vanilla JS SPA | веб-интерфейс |
| [runetfreedom](https://github.com/runetfreedom/russia-v2ray-rules-dat) | базы РКН (geosite/geoip .srs) для route_mode=3; базы зоны РУ (geosite-ru/geoip-ru .srs) для route_mode=2; `geosite:<категория>` для исключений |

</details>

<details>

<summary>Назначение файлов обвязки</summary>

| Файл | Путь | Назначение |
|------|------|------------|
| `initd--sing-box.sh` | `/etc/init.d/sing-box` | procd-сервис: синхронизирует подписки при первом старте, запускает компилятор, sing-box, logtail и watchdog, асинхронно поднимает nftables TProxy |
| `sbin--singbox-compiler.lua` | `/usr/sbin/singbox-compiler` | транслятор UCI → JSON-конфиг sing-box: читает узлы, правила, DNS из UCI/sub_cache, атомарно записывает результат |
| `rpcd--singbox.lua` | `/usr/libexec/rpcd/singbox` | RPCD-плагин, API веб-интерфейса через ubus |
| `lib--singbox-validate.lua` | `/usr/lib/singbox/validate.lua` | валидация полей: используется `rpcd` (до записи) и `compiler` (повторно) |
| `lib--singbox-common.lua` | `/usr/lib/singbox/common.lua` | общие функции: shell, Clash API, pid-файлы, очистка ANSI - используется `rpcd`, `compiler`, watchdog, probe, logtail |
| `sbin--singbox-sub-updater.sh` | `/usr/sbin/singbox-sub-updater` | загрузчик подписок: скачивает vless/hysteria2/naive/aWG по URL из UCI, парсит в узлы, кэширует JSON в tmpfs |
| `sbin--singbox-watchdog.lua` | `/usr/sbin/singbox-watchdog` | watchdog: глубокая проверка активного узла и автопереключение (procd-инстанс, при `watchdog=1`, по умолчанию включён) |
| `sbin--singbox-core-update.sh` | `/usr/sbin/singbox-core-update` | обновление ядра из релизов репозитория с проверками и откатом (запускается из панели) |
| `sbin--singbox-node-probe.lua` | `/usr/sbin/singbox-node-probe` | проверка узлов по очереди на предмет страны выхода (колонка «Seen as», запускается из панели) |
| `etc-singbox--update-rules.sh` | `/etc/sing-box/update-rules.sh` | обновление баз: скачивает .srs, перезапускает sing-box; расписание задаётся через cron_schedule |
| `www--singbox.html` | `/www/singbox/singbox.html` | одностраничный UI (порт 1104): авторизация через ubus session.login, управление параметрами/узлами/подписками |
| `www--singbox-logo.gif` | `/www/singbox/logo.gif` | анимированный логотип справа от «singA x.y.z» в шапке |
| `singbox-logtail` (встроен в `install.sh`) | `/usr/sbin/singbox-logtail` | отдельный procd-инстанс поверх `logread -f -e sing-box`; кольцевой буфер последних 100 строк в `/var/run/sing-box_log.txt` |

</details>

<details>

<summary>Структура файлов на роутере после установки</summary>

```
📁 /etc
├── 📁 config
│   └── singbox
├── 📁 init.d
│   └── sing-box
└── 📁 sing-box
    ├── geoip-ru-blocked.srs   # route_mode=3 (runetfreedom)
    ├── ru-blocked.srs         # route_mode=3 (runetfreedom)
    ├── geosite-ru.srs         # route_mode=2 (runetfreedom), взаимоисключающе с файлами для route_mode=3
    ├── geoip-ru.srs           # route_mode=2 (runetfreedom), взаимоисключающе с файлами для route_mode=3
    ├── rule-sets/             # geosite:<категория> для исключений (runetfreedom)
    │   └── geosite-<категория>.srs
    ├── update-rules.sh
    └── sub_cache → /var/run/sing-box/sub_cache

📁 /usr
├── 📁 bin
│   └── sing-box
├── 📁 sbin
│   ├── singbox-compiler
│   ├── singbox-sub-updater
│   ├── singbox-watchdog
│   ├── singbox-node-probe
│   ├── singbox-core-update
│   ├── singbox-logtail
│   ├── singbox-uninstall
│   ├── singbox-integrity-test
│   └── singbox-compiler-test
├── 📁 libexec/rpcd
│   └── singbox
├── 📁 lib/singbox
│   ├── validate.lua
│   ├── common.lua
│   └── installed-packages     # пакеты, добавленные установщиком (для --purge)
└── 📁 share/rpcd/acl.d
    └── singbox.json

📁 /www/singbox
├── singbox.html
└── logo.gif

📁 /var/run                    # tmpfs, очищается при перезагрузке
├── 📁 sing-box
│   └── sub_cache
├── sing-box_running.json
├── sing-box_log.txt
├── singbox_probe.json         # результат «Seen as»
├── singbox_core_ver           # кэш версии ядра для шапки
└── singbox_watchdog.state
```
</details>

<details>

<summary>Ссылки на скриншоты веб-интерфейса версии 0.11.0</summary>

[вкладка Параметры](https://drive.google.com/file/d/1-dIHhw52_zxpdgqdkePJCRBu_t5Jc44l/view?usp=sharing), [вкладка Узлы и Подписки](https://drive.google.com/file/d/1wlmg2rp1UbHSJCvlhNAGnLFBDxq3Akzf/view?usp=sharing)

</details>