# Роутер Raspberry Pi 4 + Fibocom L860-GL-16 на OpenWrt

Готовый набор скриптов для установки на **чистую OpenWrt 25.12+** (пакетный менеджер `apk`)
на Raspberry Pi 4 Model B с LTE-модемом **Fibocom L860-GL-16** (Intel XMM7560, USB `8087:095a`).

Проект вырос из `fanctl` (вентилятор, тахометр, светодиоды, кнопка) и добавляет:
- расширение корневого раздела до **1 ГиБ**;
- установку и настройку XMM-стека (`xmm-modem`, `luci-proto-xmm`) с готовым LTE-интерфейсом;
- мониторинг и управление модемом из LuCI (modemdata, SMS/USSD/AT, выбор диапазонов);
- собственную страницу LuCI **System → Router Control** (состояние, кнопки действий,
  настройки `fanctl` и `modem-watchdog`, просмотр логов);
- USB-watchdog модема с восстановлением (цикл питания AUX, сброс xHCI, reboot);
- `zram-swap` как защиту от OOM (в инциденте 2026-08-02 `xray` съел ~1.7 ГБ при swap=0).

Электрическая схема и распиновка: [ELECTRICAL-SCHEMATIC.md](./ELECTRICAL-SCHEMATIC.md)
(графическая версия — [electrical-schematic.svg](./electrical-schematic.svg)).

---

## 1. Требования

- Raspberry Pi 4 Model B (bcm2711, aarch64).
- **OpenWrt 25.12.x, образ `ext4-factory`** (не squashfs). Для Raspberry Pi 4:
  `openwrt-25.12.*-bcm27xx-bcm2711-rpi-4-ext4-factory.img.gz`
  с https://downloads.openwrt.org/releases/25.12.*/targets/bcm27xx/bcm2711/
- microSD-карта (или SSD X825) — желательно не меньше 4 ГБ; корневой раздел будет 1 ГиБ.
- Модем Fibocom L860-GL-16 на переходнике BJD ZYX-SMP12 VER2.0 (M.2 + SIM).
- Интернет на роутере во время установки (Ethernet/Wi-Fi/телефон) — нужен для `apk` и фидов.
- Доступ по SSH под root.

> Важно: если ставите OpenWrt на USB-SSD (X825), которая висит на том же xHCI VL805,
> что и модем, watchdog **не будет** делать сброс xHCI (это отключит корень) — он использует
> цикл питания AUX GPIO (если настроен) или перезагрузку. Скрипт это определяет сам.

---

## 2. Быстрая установка

1. Запишите `ext4-factory` образ OpenWrt 25.12.x на карту/SSD (Etcher, Rufus, dd).
2. Загрузите Raspberry Pi, подключитесь по SSH (`ssh root@192.168.1.1`, задайте пароль).
3. Убедитесь, что роутер видит интернет (`ping 1.1.1.1`, `apk update` работает).
4. Скопируйте/скачайте скрипт и запустите его **интерактивно** (SSH-сессия с терминалом):

```sh
# вариант A: из клона/скопированной папки
cd /tmp/router
sh install.sh --apn=internet

# вариант B: скачать скрипт и запустить
wget -O /tmp/install.sh https://raw.githubusercontent.com/DenBorodat/router/main/install.sh
sh /tmp/install.sh --apn=internet
```

Скрипт работает поэтапно и на каждом запуске заново проходит проверки:

1. Проверяет размер корневого раздела. Если он меньше 1 ГиБ — предлагает увеличить.
2. Если поддержка модема ещё не установлена — предлагает установить XMM-стек,
   LTE-интерфейс и панели мониторинга. После установки (в интерактивном режиме)
   **останавливается**, чтобы можно было отдельно проверить работу модема в LuCI.
3. При повторном запуске снова проверяет rootfs, видит установленную поддержку модема
   и предлагает установить остальной функционал (fanctl, LED, кнопка, modem-watchdog,
   zram, LuCI Router Control) либо завершить работу.

Для неинтерактивной установки всего подряд (pipe, редирект или `--all`):

```sh
wget -O - https://raw.githubusercontent.com/DenBorodat/router/main/install.sh | sh
```

Параметры:

| Опция | По умолчанию | Значение |
|---|---|---|
| `--apn=APN` | спросит/`internet` | APN сотового оператора |
| `--iface=ИМЯ` | `LTE` | имя UCI-интерфейса |
| `--rootfs-mb=N` | `1024` | целевой размер корневого раздела, МБ |
| `--skip-expand` | — | не менять таблицу разделов |
| `--no-4iceg` | — | не ставить панели 4IceG |
| `--all` | — | без вопросов выполнить все этапы подряд |
| `--reboot` | — | перезагрузить в конце |

Установщик идемпотентен: повторный запуск безопасен.

Если при расширении rootfs оказалось, что ядро не приняло новый размер раздела на лету
(установщик вернёт код 2 и попросит перезагрузку), перезагрузите роутер и **запустите
`install.sh` ещё раз** — `resize2fs` выполнится автоматически при загрузке, а установка
продолжится.

---

## 3. Этапы установки

1. **Проверка и расширение rootfs.** Если корневой раздел меньше 1 ГиБ — предлагает
   увеличить (`sfdisk --no-reread`, `partx -u`, `resize2fs` online; при необходимости —
   одноразовый boot-скрипт `/etc/init.d/router-expand`). Резервная копия таблицы разделов:
   `/etc/router/partition-table.backup`. Размер проверяется по файловой системе (`df`), а не
   по разделу: если раздел уже увеличен, а ФС осталась прежней, расширяется только ФС.
   Перед этим проверяется и при необходимости чинится resize inode (слоты DIND-блока
   с номерами зарезервированных GDT-блоков) — без них ядро отвечает `EINVAL` на
   онлайн-расширение, и `resize2fs` падает «While trying to add group #1».
2. **Поддержка модема.** Ставит `luci`, `sms-tool`, `luci-lib-nixio` (Lua-модуль nixio), добавляет фид
   [132lan](https://openwrt.132lan.ru/) и `luci-proto-xmm` (тянет `xmm-modem`,
   `kmod-usb-acm`, `kmod-usb-net-cdc-ncm`), панели
   [4IceG](https://github.com/4IceG/Modem-extras-apk) (`modemdata` (backend — фид eko.one.pl и его ключ подписи), `sms-tool-js`,
   `modemband`), определяет основной AT-порт (`/dev/ttyACM0..3`) для `proto xmm` и второй
   свободный AT-порт для панелей, и создаёт UCI-интерфейс `LTE`
   (`proto xmm`, APN, PDP `IPV4V6`) в firewall-зоне `wan`. После этого скрипт предлагает
   проверить модем и завершает работу.
3. **Остальной функционал** (при повторном запуске): ставит `gpiod-tools`, `zram-swap`,
   копирует `fanctl.sh`, Lua-хелперы, `modem-watchdog.sh`, init-скрипты, UCI-конфиги и
   LuCI-страницу `Router Control`, добавляет `dtoverlay=pwm,pin=18,func=2` в `config.txt`,
   включает сервисы и перезапускает `rpcd`/`uhttpd`.

После установки остального функционала (особенно после первого добавления `dtoverlay`)
перезагрузите роутер:

```sh
reboot
```

---

## 4. Веб-интерфейс LuCI

После установки доступны:

- **System → Router Control** — наша страница:
  - состояние: аптайм, load, память/swap, температура CPU, обороты PWM, тахометр,
    наличие модема, LTE-интерфейс и IP, интернет, LED сети, watchdog;
  - действия: переподключить LTE, цикл питания модема (если задан AUX GPIO),
    перезапустить `fanctl` / `modem-watchdog`, показать логи, перезагрузить роутер;
  - настройки порогов вентилятора и параметров watchdog (сохраняются в UCI и применяются
    перезапуском сервисов).
- **Modem(s)** — панели 4IceG:
  - `modemdata` — сигнал, оператор, диапазон, температура, трафик;
  - `sms-tool-js` — SMS/USSD/AT-команды;
  - `modemband` — выбор и фиксация LTE-диапазонов.

---

## 5. Состав репозитория

```text
.
├── install.sh                         # главный установщик на чистую OpenWrt 25.12+ (apk)
├── scripts/
│   ├── expand-rootfs.sh              # расширение корневого раздела до 1 ГиБ
│   ├── fanctl.sh                     # вентилятор, тахометр, LED, кнопка, статус для LuCI
│   ├── fanctl-led-breathe.lua        # плавное дыхание / heartbeat / triple LED
│   ├── fanctl-button.lua             # кнопка: 3 нажатия = reboot, 5 с = poweroff
│   ├── fanctl.init                   # /etc/init.d/fanctl (procd)
│   ├── modem-watchdog.sh             # USB-watchdog модема + восстановление
│   ├── modem-watchdog.init           # /etc/init.d/modem-watchdog (procd)
│   └── rpcd-fanctl                   # /usr/libexec/rpcd/fanctl (ubus: status/logs/set_config/action)
├── config/
│   ├── fanctl                        # /etc/config/fanctl
│   └── modem-watchdog                # /etc/config/modem-watchdog
├── luci/
│   ├── acl.d/luci-app-fanctl.json    # права rpcd для LuCI
│   ├── menu.d/luci-app-fanctl.json   # пункт меню System → Router Control
│   └── view/fanctl/overview.js       # LuCI JS-страница
├── ELECTRICAL-SCHEMATIC.md           # схема подключения и перечень элементов
└── electrical-schematic.svg          # графическая схема
```

---

## 6. Аппаратная часть и GPIO

Подробности — в [ELECTRICAL-SCHEMATIC.md](./ELECTRICAL-SCHEMATIC.md).

| Назначение | GPIO (BCM) | Физ. пин | Примечание |
|---|---:|---:|---|
| PWM вентилятора (PWM0) | 18 | 12 | через MOSFET Q1, `dtoverlay=pwm,pin=18,func=2` |
| Тахометр вентилятора | 24 | 18 | вход, подтяжка 10 кОм к 3.3 В |
| LED сети модема | 27 | 13 | 330 Ом + LED на GND |
| LED отказа вентилятора | 25 | 22 | 330 Ом + LED на GND |
| LED heartbeat | 23 | 16 | 330 Ом + LED на GND |
| Системная кнопка | 17 | 11 | на GND, внешняя подтяжка 10 кОм к 3.3 В |
| AUX-питание модема (опция) | любой свободный | — | MOSFET/реле; задаётся в `modem-watchdog.main.aux_power_gpio` |

Не подавайте 5 В на GPIO. Если управляете питанием AUX модема через GPIO — нужен
ключ (MOSFET/реле), а не прямое подключение к 5 В.

---

## 7. `fanctl` — вентилятор, индикация, кнопка

Настройки: `/etc/config/fanctl`, секция `fanctl.main`. Скрипт читает их через `uci`
(без перезапуска скрипта после изменения настроек можно перезапустить сервис через LuCI).

Логика:
- обороты линейно зависят от **сглаженной** температуры CPU (`temp_filter`, EMA по умолчанию 4)
  в диапазоне `cpu_tmin..cpu_tmax` и от `min_duty` до 100%, но не ниже расчёта по
  температуре модема (см. ниже);
- изменение duty применяется только при отличии от текущего не меньше `hysteresis` — без
  дёрганья 33↔38% на каждом градусе;
- при старте/переходе с 0% даётся короткий разгонный импульс 100%;
- **watchdog тахометра**: раз в `tach_check_every` циклов `gpiomon` ждёт импульс
  `tach_timeout` с; после `tach_fail_limit` неудач загорается LED отказа и пишется
  `daemon.err`; при восстановлении вращения индикатор гаснет сам;
- **LED сети и проверка доступности**: скрипт проверяет HTTP(S)-доступность российских
  сайтов из белого списка (`rus_check_hosts`, по умолчанию `ya.ru mail.ru vk.com gosuslugi.ru`)
  и зарубежных контрольных сайтов (`global_check_hosts`, по умолчанию
  `example.com github.com wikipedia.org`). DNS Google/Cloudflare больше не используются.
  Режимы:
  - `online` — доступны российские и/или зарубежные сайты: LED горит постоянно;
  - `whitelist` — российские сайты доступны, зарубежные нет (режим белого списка):
    LED мигает паттерном **три коротких вспышки — пауза — три коротких вспышки**;
  - `offline` — недоступны ни те, ни другие: LED «дышит» (плавное мигание).

  Смена режима применяется после `internet_fail_limit`/`internet_ok_limit` подряд
  (одна неудачная проверка не дёргает LED). Таймаут проверки — `net_probe_timeout`.
  Проба выполняется в фоне раз в `net_check_every` циклов (по умолчанию 6), поэтому
  медленные HTTPS-запросы не задерживают регулировку вентилятора;
- **LED heartbeat**: двойная вспышка, пока жив демон;
- **кнопка**: 3 коротких нажатия (окно `button_triple_window_ms`) — `/sbin/reboot`,
  удержание `button_hold_seconds` — `/sbin/poweroff`;
- singleton-lock: второй экземпляр `fanctl.sh` не запустится (не дублирует управление GPIO/PWM);
- **температура модема**: читается по второму свободному AT-порту
  (`modem_at_port`, по умолчанию `/dev/ttyACM2`) командой `AT+MTSM=1` через
  `sms_tool` раз в `modem_temp_every` циклов; основной порт `/dev/ttyACM0` занят
  `proto xmm`, и опрос через него может рвать LTE. Обороты берутся как большие
  из расчёта по CPU и по модему (`modem_tmin..modem_tmax`); если прочитать
  температуру не удалось — расчёт только по CPU (fail-open, одна запись в лог).
  Отключение: `modem_temp_enabled=0`.

Логи: `logread | grep fanctl`.

---

## 8. `modem-watchdog` — контроль USB-модема

Настройки: `/etc/config/modem-watchdog`, секция `watchdog.main`.

- каждые `check_interval` с ищет USB `vid:pid` (`8087:095a`) в `/sys/bus/usb/devices`;
- первые `boot_grace` с после загрузки не вмешивается;
- если модема нет дольше `absent_timeout` с — пытается восстановить:
  - `recovery_mode=auto` (по умолчанию): если задан `aux_power_gpio` — цикл питания AUX;
    иначе, если корневая ФС **не** на этом xHCI (`0000:01:00.0`) — сброс xHCI (unbind/bind);
    иначе — перезагрузка (если разрешена);
  - `power_cycle` / `reset_xhci` / `reboot` — принудительный режим;
- мягкие попытки повторяются, затем при `reboot_on_failure=1` и
  `attempts > reboot_after_attempts` выполняется перезагрузка;
- защита от бесконечного ребута: счётчик в `/etc/router/modem-watchdog.reboots`,
  не более `max_reboots` подряд; сбрасывается после `stable_seconds` стабильной работы модема;
- состояние пишется в `/var/run/modem-watchdog.state` и отображается в LuCI.

Логи: `logread | grep modem-watchdog`.

---

## 9. Решение проблем

- **Модем не появляется после установки / `Carrier: Absent`** — обычно неверный APN:
  `uci set network.LTE.apn=internet; uci commit network; ifup LTE`, проверьте
  `logread | grep -i xmm`.
- **Не видно AT-порта** — `ls -l /dev/ttyACM*`; проверьте `sms_tool -d /dev/ttyACM0 at ATI`.
  Для modemdata порт задаётся в `defmodems` (LuCI → Modem(s) → define):
  `uci set defmodems.@defmodems[0].comm_port=/dev/ttyACMx; uci commit defmodems`
  (номер секции уточните по `uci show defmodems`).
- **`fanctl` не стартует** — проверьте `logread | grep fanctl`: чаще всего нет
  `/sys/class/pwm/pwmchip0` (не применён `dtoverlay`/не было перезагрузки) или нет
  `/sys/class/gpio` в ядре.
- **Ложный «отказ вентилятора»** — нет `gpiomon` (`apk add gpiod-tools`) или тахо-провод
  не на GPIO24 / нет подтяжки. Пока `gpiomon` нет, watchdog тахометра отключён.
- **`resize2fs`/expand-rootfs** — работает только с ext4-образом; для squashfs нужен
  extroot, скрипт откажется. Резервная копия таблицы: `/etc/router/partition-table.backup`.
- **Прокси/Clash на роутере** — `apk`, `wget` и `add.sh` могут не пройти; установщик
  использует стандартные `http_proxy/https_proxy`, при необходимости экспортируйте их
  перед запуском (как и для `apk`).

---

## 10. Репозиторий на GitHub

Проект опубликован: https://github.com/DenBorodat/router

```sh
git clone https://github.com/DenBorodat/router.git
cd router
sh install.sh --apn=internet
```

Установка одной строкой на роутере:

```sh
wget -O - https://raw.githubusercontent.com/DenBorodat/router/main/install.sh | sh
```

---

## 11. Лицензия

MIT (см. [LICENSE](./LICENSE)).
