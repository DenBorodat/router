#!/bin/sh
# install.sh — установка проекта на чистую OpenWrt 25.12+ (apk) для Raspberry Pi 4
# с модемом Fibocom L860-GL-16 (Intel XMM7560, USB 8087:095a).
#
# Что делает:
#   1. Расширяет корневой ext4-раздел до 1 ГиБ (по умолчанию).
#   2. Добавляет фиды XMM-модема (132lan) и панелей 4IceG (3ginfo-lite,
#      sms-tool-js, modemband), устанавливает пакеты.
#   3. Создаёт LTE-интерфейс proto xmm и настраивает панели мониторинга.
#   4. Устанавливает fanctl (PWM вентилятора, тахометр, LED, кнопка),
#      modem-watchdog (USB watchdog модема) и LuCI-страницу Router Control.
#   5. Добавляет dtoverlay=pwm,pin=18,func=2 в config.txt.
#
# Использование (из папки репозитория):
#   sh install.sh [--apn=internet] [--iface=LTE] [--rootfs-mb=1024] [--skip-expand] [--no-4iceg] [--reboot]
#
# Или одной строкой после публикации на GitHub:
#   wget -O - https://raw.githubusercontent.com/OWNER/REPO/main/install.sh | sh
#   (замените OWNER/REPO ниже в DEFAULT_REPO_BASE)
#
# Требования: OpenWrt 25.12.x (apk), образ ext4 factory (не squashfs),
# интернет на роутере во время установки, root.

# Если скрипт запущен не из клона репозитория, файлы докачиваются отсюда.
DEFAULT_REPO_BASE="https://raw.githubusercontent.com/OWNER/REPO/main"

APN="${APN:-}"
IFACE="${IFACE:-LTE}"
PDP_TYPE="${PDP_TYPE:-IPV4V6}"
ROOTFS_SIZE_MB="${ROOTFS_SIZE_MB:-1024}"
SKIP_EXPAND="${SKIP_EXPAND:-0}"
INSTALL_4ICEG="${INSTALL_4ICEG:-1}"
AUTO_REBOOT="${AUTO_REBOOT:-0}"

LAN132_BASE="https://openwrt.132lan.ru/packages"
REPO_ADB="https://raw.githubusercontent.com/4IceG/Modem-extras-apk/main/myapk/packages.adb"
REPO_KEY="https://raw.githubusercontent.com/4IceG/Modem-extras-apk/main/myapk/IceG-apkpub.pem"
FEEDS="/etc/apk/repositories.d/customfeeds.list"
KEYDIR="/etc/apk/keys"

REPO_FILES="
fanctl.sh
fanctl-led-breathe.lua
fanctl-button.lua
fanctl.init
modem-watchdog.sh
modem-watchdog.init
expand-rootfs.sh
config/fanctl
config/modem-watchdog
luci/rpcd-fanctl
luci/acl.d/luci-app-fanctl.json
luci/menu.d/luci-app-fanctl.json
luci/view/fanctl/overview.js
"

say() { echo ""; echo ">>> $*"; }
warn() { echo "!!! $*" >&2; }
die() { echo "ОШИБКА: $*" >&2; exit 1; }

dl() {  # dl <url> <outfile>
	url="$1"; out="$2"
	if command -v curl >/dev/null 2>&1; then
		curl -fsSL -o "$out" "$url"
	elif command -v wget >/dev/null 2>&1; then
		wget -q -O "$out" "$url" || uclient-fetch -q -O "$out" "$url"
	else
		uclient-fetch -q -O "$out" "$url"
	fi
}

usage() {
	cat <<EOF
Использование: sh install.sh [опции]
  --apn=APN            APN для LTE-интерфейса (по умолчанию спросит/возьмёт текущий)
  --iface=ИМЯ          имя UCI-интерфейса (по умолчанию LTE)
  --rootfs-mb=1024     целевой размер корневого раздела, МБ
  --skip-expand        не трогать таблицу разделов
  --no-4iceg           не ставить панели 4IceG (3ginfo-lite и т.д.)
  --reboot             перезагрузить роутер в конце установки
  -h, --help           эта справка
Переменные окружения: APN, IFACE, PDP_TYPE, ROOTFS_SIZE_MB, SKIP_EXPAND, INSTALL_4ICEG, AUTO_REBOOT, REPO_BASE
EOF
}

for arg in "$@"; do
	case "$arg" in
		--apn=*) APN="${arg#*=}" ;;
		--iface=*) IFACE="${arg#*=}" ;;
		--rootfs-mb=*) ROOTFS_SIZE_MB="${arg#*=}" ;;
		--skip-expand) SKIP_EXPAND=1 ;;
		--no-4iceg) INSTALL_4ICEG=0 ;;
		--reboot) AUTO_REBOOT=1 ;;
		-h|--help) usage; exit 0 ;;
		*) die "неизвестный аргумент: $arg (см. --help)" ;;
	esac
done

[ "$(id -u)" = "0" ] || die "запускайте от root"
command -v uci >/dev/null 2>&1 || die "uci не найден — это не OpenWrt?"
if ! command -v apk >/dev/null 2>&1; then
	die "нужен OpenWrt 25.12+ с пакетным менеджером apk (opkg не поддерживается)"
fi

# --- Исходники: локальный клон или загрузка по списку -----------------------
SCRIPT_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
if [ ! -f "$SCRIPT_DIR/fanctl.sh" ]; then
	REPO_BASE="${REPO_BASE:-$DEFAULT_REPO_BASE}"
	case "$REPO_BASE" in
		*"/OWNER/REPO/"*) die "укажите REPO_BASE (или замените OWNER/REPO в install.sh) либо запускайте из клона репозитория" ;;
	esac
	SCRIPT_DIR="/tmp/router-openwrt-src"
	mkdir -p "$SCRIPT_DIR"
	for f in $REPO_FILES; do
		mkdir -p "$SCRIPT_DIR/$(dirname "$f")"
		dl "$REPO_BASE/$f" "$SCRIPT_DIR/$f" || die "не удалось скачать $REPO_BASE/$f"
	done
fi
[ -f "$SCRIPT_DIR/fanctl.sh" ] || die "не найден $SCRIPT_DIR/fanctl.sh"

[ -f /etc/openwrt_release ] && . /etc/openwrt_release
say "OpenWrt ${DISTRIB_RELEASE:-?} / ${DISTRIB_ARCH:-?}, интерфейс $IFACE, rootfs ${ROOTFS_SIZE_MB} МБ"

# --- 1. Расширение корневого раздела ----------------------------------------
if [ "$SKIP_EXPAND" != "1" ]; then
	say "Шаг 1: расширение корневого раздела до ${ROOTFS_SIZE_MB} МБ"
	apk update || die "apk update не удался — проверьте интернет/DNS/время"
	apk add sfdisk resize2fs partx-utils || die "не удалось установить sfdisk/resize2fs/partx-utils"

	rc=0
	sh "$SCRIPT_DIR/expand-rootfs.sh" "$ROOTFS_SIZE_MB" || rc=$?
	if [ "$rc" -eq 2 ]; then
		warn "Таблица разделов изменена. Нужна перезагрузка, после неё resize2fs выполнится автоматически."
		warn "После перезагрузки запустите install.sh ещё раз (он продолжит установку)."
		if [ "$AUTO_REBOOT" = "1" ]; then
			echo "Перезагрузка через 5 секунд..."; sleep 5; reboot; exit 2
		fi
		exit 2
	elif [ "$rc" -ne 0 ]; then
		die "расширение rootfs завершилось ошибкой (код $rc). Можно продолжить с --skip-expand"
	fi
	df -h / 2>/dev/null || true
else
	say "Шаг 1: расширение rootfs пропущено (--skip-expand)"
fi

# --- 2. Пакеты ---------------------------------------------------------------
say "Шаг 2: базовые пакеты"
apk update || die "apk update не удался"
for pkg in luci lua gpiod-tools sms-tool zram-swap; do
	apk add "$pkg" >/dev/null 2>&1 || warn "не удалось установить пакет $pkg"
done
apk add libnixio >/dev/null 2>&1 || apk add luci-lua-runtime >/dev/null 2>&1 || warn "не удалось установить libnixio/luci-lua-runtime — Lua-хелперы могут не работать"
if ! lua -e 'require("nixio")' >/dev/null 2>&1; then
	warn "Lua-модуль nixio недоступен: LED-хелпер и кнопка могут не запуститься"
fi

# --- 3. XMM-модем: фид 132lan + luci-proto-xmm ------------------------------
say "Шаг 3: фид XMM-модема (132lan) и luci-proto-xmm"
REL="${DISTRIB_RELEASE%.*}"
ADD_SH_URL="${LAN132_BASE}/${REL}/packages/add.sh"
if ! dl "$ADD_SH_URL" /tmp/132lan-add.sh; then
	die "не удалось скачать $ADD_SH_URL. Проверьте интернет или прокси."
fi
sh /tmp/132lan-add.sh || warn "add.sh 132lan вернул ошибку (проверьте customfeeds.list)"
apk update >/dev/null 2>&1 || true
if ! grep -q '132lan\|modemfeed' "$FEEDS" 2>/dev/null; then
	die "фид 132lan не добавился в $FEEDS — luci-proto-xmm установить нельзя"
fi
apk add luci-proto-xmm || die "не удалось установить luci-proto-xmm"
# Явно добираем модули ядра, если фид их не подтянул.
apk add kmod-usb-acm kmod-usb-net-cdc-ncm >/dev/null 2>&1 || true

# --- 4. Панели 4IceG ---------------------------------------------------------
if [ "$INSTALL_4ICEG" = "1" ]; then
	say "Шаг 4: панели 4IceG (3ginfo-lite, sms-tool-js, modemband)"
	touch "$FEEDS"
	if ! grep -qF "$REPO_ADB" "$FEEDS" 2>/dev/null; then
		echo "$REPO_ADB" >> "$FEEDS"
	fi
	mkdir -p "$KEYDIR"
	if [ ! -s "$KEYDIR/IceG-apkpub.pem" ]; then
		dl "$REPO_KEY" "$KEYDIR/IceG-apkpub.pem" || warn "не удалось скачать ключ 4IceG"
	fi
	apk update >/dev/null 2>&1 || true
	for pkg in luci-app-3ginfo-lite luci-app-sms-tool-js luci-app-modemband; do
		apk add "$pkg" >/dev/null 2>&1 || warn "не удалось установить $pkg"
	done
	for pkg in luci-i18n-3ginfo-lite-ru luci-i18n-sms-tool-js-ru luci-i18n-modemband-ru; do
		apk add "$pkg" >/dev/null 2>&1 || true
	done
else
	say "Шаг 4: панели 4IceG пропущены (--no-4iceg)"
fi

# --- 5. AT-порт и LTE-интерфейс ---------------------------------------------
say "Шаг 5: определение AT-порта и настройка интерфейса $IFACE"

AT_PORT=""
if command -v sms_tool >/dev/null 2>&1; then
	for p in /dev/ttyACM0 /dev/ttyACM1 /dev/ttyACM2 /dev/ttyACM3; do
		[ -c "$p" ] || continue
		if command -v timeout >/dev/null 2>&1; then
			resp=$(timeout 3 sms_tool -d "$p" at "ATI" 2>/dev/null || true)
		else
			resp=$(sms_tool -d "$p" at "ATI" 2>/dev/null || true)
		fi
		if echo "$resp" | grep -qiE 'Fibocom|L860'; then
			AT_PORT="$p"; break
		fi
		if [ -z "$AT_PORT" ] && echo "$resp" | grep -qi 'OK'; then
			AT_PORT="$p"
		fi
	done
fi
[ -n "$AT_PORT" ] || AT_PORT="/dev/ttyACM0"
echo "   AT-порт: $AT_PORT"

if [ -z "$APN" ]; then
	cur_apn=$(uci -q get "network.$IFACE.apn")
	if [ -n "$cur_apn" ]; then
		APN="$cur_apn"
	elif [ -t 0 ]; then
		printf 'APN для интерфейса %s [internet]: ' "$IFACE"
		read -r apn_input || apn_input=""
		[ -n "$apn_input" ] && APN="$apn_input" || APN="internet"
	else
		APN="internet"
	fi
fi
echo "   APN: $APN"

uci set "network.$IFACE=interface"
uci set "network.$IFACE.proto=xmm"
uci set "network.$IFACE.device=$AT_PORT"
uci set "network.$IFACE.apn=$APN"
uci set "network.$IFACE.pdptype=$PDP_TYPE"
uci set "network.$IFACE.auth=none"
uci commit network

ZONE_SECT=$(uci show firewall 2>/dev/null | grep "\.name='wan'" | head -n1 | sed "s/\.name='wan'.*//")
if [ -n "$ZONE_SECT" ]; then
	uci -q del_list "${ZONE_SECT}.network=${IFACE}" 2>/dev/null
	uci add_list "${ZONE_SECT}.network=${IFACE}"
	uci commit firewall
	echo "   $IFACE добавлен в firewall-зону wan"
else
	warn "firewall-зона wan не найдена — добавьте $IFACE в WAN вручную"
fi

# Настройка панелей 4IceG на найденный порт/интерфейс.
if [ -f /etc/config/3ginfo ]; then
	uci set 3ginfo.@3ginfo[0].device="$AT_PORT" 2>/dev/null || true
	uci set 3ginfo.@3ginfo[0].network="$IFACE" 2>/dev/null || true
	uci commit 3ginfo 2>/dev/null || true
fi
if [ -f /etc/config/modemband ]; then
	uci set modemband.@modemband[0].set_port="$AT_PORT" 2>/dev/null || true
	uci set modemband.@modemband[0].iface="$IFACE" 2>/dev/null || true
	uci commit modemband 2>/dev/null || true
fi
if [ -f /etc/config/sms_tool_js ]; then
	S="sms_tool_js.@sms_tool_js[0]"
	uci set "$S".pnumber="7" 2>/dev/null || true
	for k in readport callport sendport ussdport atport; do
		uci set "$S.$k=$AT_PORT" 2>/dev/null || true
	done
	uci commit sms_tool_js 2>/dev/null || true
fi

# --- 6. Копирование файлов проекта ------------------------------------------
say "Шаг 6: установка fanctl, modem-watchdog и LuCI-страницы"

copy_file() {  # src dst mode
	mkdir -p "$(dirname "$2")" || return 1
	cp "$1" "$2" || return 1
	chmod "$3" "$2"
}

copy_file "$SCRIPT_DIR/fanctl.sh" /usr/bin/fanctl.sh 755 || die "не удалось установить fanctl.sh"
copy_file "$SCRIPT_DIR/fanctl-led-breathe.lua" /usr/bin/fanctl-led-breathe.lua 755 || die "не удалось установить fanctl-led-breathe.lua"
copy_file "$SCRIPT_DIR/fanctl-button.lua" /usr/bin/fanctl-button.lua 755 || die "не удалось установить fanctl-button.lua"
copy_file "$SCRIPT_DIR/modem-watchdog.sh" /usr/bin/modem-watchdog.sh 755 || die "не удалось установить modem-watchdog.sh"
copy_file "$SCRIPT_DIR/fanctl.init" /etc/init.d/fanctl 755 || die "не удалось установить /etc/init.d/fanctl"
copy_file "$SCRIPT_DIR/modem-watchdog.init" /etc/init.d/modem-watchdog 755 || die "не удалось установить /etc/init.d/modem-watchdog"

copy_file "$SCRIPT_DIR/luci/rpcd-fanctl" /usr/libexec/rpcd/fanctl 755 || die "не удалось установить rpcd-fanctl"
copy_file "$SCRIPT_DIR/luci/acl.d/luci-app-fanctl.json" /usr/share/rpcd/acl.d/luci-app-fanctl.json 644 || die "не удалось установить ACL"
copy_file "$SCRIPT_DIR/luci/menu.d/luci-app-fanctl.json" /usr/share/luci/menu.d/luci-app-fanctl.json 644 || die "не удалось установить меню LuCI"
copy_file "$SCRIPT_DIR/luci/view/fanctl/overview.js" /www/luci-static/resources/view/fanctl/overview.js 644 || die "не удалось установить JS-страницу"

if [ ! -f /etc/config/fanctl ]; then
	mkdir -p /etc/config
	cp "$SCRIPT_DIR/config/fanctl" /etc/config/fanctl
fi
if [ ! -f /etc/config/modem-watchdog ]; then
	mkdir -p /etc/config
	cp "$SCRIPT_DIR/config/modem-watchdog" /etc/config/modem-watchdog
fi

# Привязываем UCI-конфиги к выбранному интерфейсу, не затирая остальное.
uci set fanctl.main.modem_iface="$IFACE"
uci set modem-watchdog.main.interface="$IFACE"
uci commit fanctl
uci commit modem-watchdog

# --- 7. dtoverlay PWM --------------------------------------------------------
say "Шаг 7: dtoverlay PWM в config.txt"
OVERLAY_ADDED=0
FOUND_CONFIG=0
for cfg in /boot/config.txt /boot/firmware/config.txt; do
	[ -f "$cfg" ] || continue
	FOUND_CONFIG=1
	if ! grep -qE '^[[:space:]]*dtoverlay=pwm,pin=18,func=2' "$cfg"; then
		echo 'dtoverlay=pwm,pin=18,func=2' >> "$cfg"
		OVERLAY_ADDED=1
		echo "   добавлено в $cfg"
	fi
done
if [ "$FOUND_CONFIG" -eq 0 ]; then
	warn "config.txt не найден (раздел /boot не смонтирован?). Добавьте вручную: dtoverlay=pwm,pin=18,func=2"
fi

# --- 8. Сервисы --------------------------------------------------------------
say "Шаг 8: включение сервисов"
for z in /etc/init.d/zram /etc/init.d/zram-swap; do
	if [ -x "$z" ]; then
		"$z" enable 2>/dev/null || true
		"$z" start 2>/dev/null || true
		break
	fi
done

/etc/init.d/fanctl enable 2>/dev/null || true
/etc/init.d/modem-watchdog enable 2>/dev/null || true

if [ -d /sys/class/pwm/pwmchip0 ]; then
	/etc/init.d/fanctl restart 2>/dev/null || true
else
	echo "   PWM-контроллер появится после перезагрузки — fanctl стартует автоматически"
fi
/etc/init.d/modem-watchdog restart 2>/dev/null || true

rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache 2>/dev/null || true
/etc/init.d/rpcd restart 2>/dev/null || true
/etc/init.d/uhttpd enable 2>/dev/null || true
/etc/init.d/uhttpd restart 2>/dev/null || true

say "Готово"
cat <<EOF
  Веб-интерфейс:
    * LuCI → System → Router Control — состояние, действия, настройки fanctl/watchdog
    * LuCI → Modem(s) — 3ginfo-lite, SMS/USSD/AT, выбор диапазонов (если ставились панели 4IceG)
  Интерфейс: $IFACE (proto xmm, AT $AT_PORT, APN $APN)
EOF

if [ "$OVERLAY_ADDED" = "1" ]; then
	echo "  Для применения dtoverlay=pwm нужна перезагрузка."
fi
if [ "$AUTO_REBOOT" = "1" ]; then
	echo ""
	echo ">>> Перезагрузка через 10 секунд (Ctrl+C — отмена)"
	i=10
	while [ "$i" -gt 0 ]; do
		printf '\r   перезагрузка через %2d с ... ' "$i"
		sleep 1
		i=$((i - 1))
	done
	echo ""
	sync
	reboot
fi
