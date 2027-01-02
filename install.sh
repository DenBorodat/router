#!/bin/sh
# install.sh — поэтапная установка проекта на чистую OpenWrt 25.12+ (apk)
# для Raspberry Pi 4 с модемом Fibocom L860-GL-16 (Intel XMM7560, USB 8087:095a).
#
# Этапы (каждый запуск проходит проверки заново):
#   1. Проверка размера корневого раздела. Если меньше 1 ГиБ — предлагает
#      увеличить (expand-rootfs.sh).
#   2. Проверка поддержки модема:
#        - если поддержка не установлена — предлагает установить XMM-стек,
#          LTE-интерфейс и панели мониторинга 4IceG; после установки (в
#          интерактивном режиме) останавливается, чтобы можно было отдельно
#          проверить работу модема;
#        - если модем уже работает — предлагает установить остальной функционал
#          (fanctl, LED, кнопка, modem-watchdog, zram, LuCI Router Control)
#          либо завершить работу.
#   3. Повторный запуск снова проходит те же проверки; установку остального
#      функционала можно выполнить позже.
#
# Использование (из папки репозитория, интерактивно):
#   sh install.sh [--apn=internet] [--iface=LTE] [--rootfs-mb=1024]
#
# Или одной строкой с GitHub (неинтерактивно — выполняются все этапы):
#   wget -O - https://raw.githubusercontent.com/DenBorodat/router/main/install.sh | sh
#
# Требования: OpenWrt 25.12.x (apk), образ ext4 factory (не squashfs),
# интернет на роутере во время установки, root.

# Если скрипт запущен не из клона репозитория, файлы докачиваются отсюда.
DEFAULT_REPO_BASE="https://raw.githubusercontent.com/DenBorodat/router/main"

APN="${APN:-}"
IFACE="${IFACE:-LTE}"
PDP_TYPE="${PDP_TYPE:-IPV4V6}"
ROOTFS_SIZE_MB="${ROOTFS_SIZE_MB:-1024}"
SKIP_EXPAND="${SKIP_EXPAND:-0}"
INSTALL_4ICEG="${INSTALL_4ICEG:-1}"
AUTO_REBOOT="${AUTO_REBOOT:-0}"
ASSUME_ALL="${ASSUME_ALL:-0}"

LAN132_BASE="https://openwrt.132lan.ru/packages"
REPO_ADB="https://raw.githubusercontent.com/4IceG/Modem-extras-apk/main/myapk/packages.adb"
REPO_KEY="https://raw.githubusercontent.com/4IceG/Modem-extras-apk/main/myapk/IceG-apkpub.pem"
# Backend-пакет modemdata (luci-app-modemdata зависит от него), фид eko.one.pl и его ключ.
EKO_ADB="https://dl.eko.one.pl/packages/apk/noarch/packages.adb"
EKO_KEY="https://dl.eko.one.pl/packages/apk/eko1-pub.pem"
FEEDS="/etc/apk/repositories.d/customfeeds.list"
KEYDIR="/etc/apk/keys"

REPO_FILES="
scripts/fanctl.sh
scripts/fanctl-led-breathe.lua
scripts/fanctl-button.lua
scripts/fanctl.init
scripts/modem-watchdog.sh
scripts/modem-watchdog.init
scripts/expand-rootfs.sh
scripts/rpcd-fanctl
config/fanctl
config/modem-watchdog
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
		curl -fsSL --connect-timeout 15 --max-time 120 -o "$out" "$url" && return 0
	fi
	if command -v wget >/dev/null 2>&1; then
		wget -q -T 15 -O "$out" "$url" && return 0
	fi
	if command -v uclient-fetch >/dev/null 2>&1; then
		uclient-fetch -q -T 15 -O "$out" "$url" && return 0
	fi
	rm -f "$out"
	return 1
}

append_line() {  # append_line <file> <line> — дописывает строку, гарантируя перевод строки перед ней
	_al_file="$1"; _al_line="$2"
	if [ -s "$_al_file" ] && [ -n "$(tail -c 1 "$_al_file" 2>/dev/null)" ]; then
		printf '\n' >> "$_al_file"
	fi
	printf '%s\n' "$_al_line" >> "$_al_file"
}

confirm() {  # confirm "<вопрос>" <y|n> ; 0 = да, 1 = нет
	question="$1"
	default="$2"
	if [ "$ASSUME_ALL" = "1" ]; then
		return 0
	fi
	if [ ! -t 0 ]; then
		[ "$default" = "y" ] && return 0 || return 1
	fi
	printf '%s ' "$question"
	read -r answer || answer=""
	case "$answer" in
		[Yy]|[Yy][Ee][Ss]*) return 0 ;;
		[Nn]|[Nn][Oo]*) return 1 ;;
		*) [ "$default" = "y" ] && return 0 || return 1 ;;
	esac
}

usage() {
	cat <<EOF
Использование: sh install.sh [опции]
  --apn=APN            APN для LTE-интерфейса (по умолчанию спросит/возьмёт текущий)
  --iface=ИМЯ          имя UCI-интерфейса (по умолчанию LTE)
  --rootfs-mb=1024     целевой размер корневого раздела, МБ
  --skip-expand        не трогать таблицу разделов
  --no-4iceg           не ставить панели 4IceG (modemdata и т.д.)
  --all                не задавать вопросов, выполнить все этапы подряд
  --reboot             перезагрузить роутер в конце установки
  -h, --help           эта справка
Переменные окружения: APN, IFACE, PDP_TYPE, ROOTFS_SIZE_MB, SKIP_EXPAND,
INSTALL_4ICEG, AUTO_REBOOT, ASSUME_ALL, REPO_BASE
EOF
}

for arg in "$@"; do
	case "$arg" in
		--apn=*) APN="${arg#*=}" ;;
		--iface=*) IFACE="${arg#*=}" ;;
		--rootfs-mb=*) ROOTFS_SIZE_MB="${arg#*=}" ;;
		--skip-expand) SKIP_EXPAND=1 ;;
		--no-4iceg) INSTALL_4ICEG=0 ;;
		--all) ASSUME_ALL=1 ;;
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

if [ "$ASSUME_ALL" != "1" ] && [ ! -t 0 ]; then
	warn "stdin не терминал (запуск через pipe/редирект): выполняю все этапы без вопросов"
	ASSUME_ALL=1
fi

# --- Исходники: локальный клон или загрузка по списку -----------------------
SCRIPT_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
if [ ! -f "$SCRIPT_DIR/scripts/fanctl.sh" ]; then
	REPO_BASE="${REPO_BASE:-$DEFAULT_REPO_BASE}"
	SCRIPT_DIR="/tmp/router-openwrt-src"
	mkdir -p "$SCRIPT_DIR"
	for f in $REPO_FILES; do
		mkdir -p "$SCRIPT_DIR/$(dirname "$f")"
		dl "$REPO_BASE/$f" "$SCRIPT_DIR/$f" || die "не удалось скачать $REPO_BASE/$f"
	done
fi
[ -f "$SCRIPT_DIR/scripts/fanctl.sh" ] || die "не найден $SCRIPT_DIR/scripts/fanctl.sh"

[ -f /etc/openwrt_release ] && . /etc/openwrt_release
say "OpenWrt ${DISTRIB_RELEASE:-?} / ${DISTRIB_ARCH:-?}, интерфейс $IFACE, цель rootfs ${ROOTFS_SIZE_MB} МБ"

# ---------- Вспомогательные проверки -----------------------------------------

# Размер корневой ФС в МБ (по df; размер раздела может быть больше, если
# resize2fs ещё не выполнялся). Если df недоступен — по размеру раздела.
get_rootfs_mb() {
	mb=$(df -Pk / 2>/dev/null | awk 'NR == 2 { printf "%d\n", $2 / 1024 }')
	case "$mb" in
		''|*[!0-9]*) ;;
		*) echo "$mb"; return 0 ;;
	esac
	mm=$(awk '$5 == "/" {print $3; exit}' /proc/self/mountinfo 2>/dev/null)
	if [ -n "$mm" ]; then
		for blk in /sys/class/block/*; do
			[ -f "$blk/partition" ] || continue
			if [ "$(cat "$blk/dev" 2>/dev/null)" = "$mm" ]; then
				sz=$(cat "$blk/size" 2>/dev/null)
				case "$sz" in
					''|*[!0-9]*) ;;
					*) echo $(( sz / 2048 )); return 0 ;;
				esac
			fi
		done
	fi
	if [ -L /dev/root ]; then
		name=$(basename "$(readlink -f /dev/root 2>/dev/null)")
		sz=$(cat "/sys/class/block/$name/size" 2>/dev/null)
		case "$sz" in
			''|*[!0-9]*) ;;
			*) echo $(( sz / 2048 )); return 0 ;;
		esac
	fi
	df -k / 2>/dev/null | awk 'NR == 2 { printf "%d\n", $2 / 1024 }'
}

modem_support_installed() {
	[ "$(uci -q get "network.$IFACE.proto" 2>/dev/null)" = "xmm" ] || return 1
	[ -f /lib/netifd/proto/xmm.sh ] || [ -f /usr/share/modemdata/params.sh ] || return 1
	return 0
}

modem_is_up() {
	command -v ifstatus >/dev/null 2>&1 || return 1
	ifstatus "$IFACE" 2>/dev/null | jsonfilter -e '@.up' 2>/dev/null | grep -q '^true$'
}

rest_installed() {
	[ -x /usr/bin/fanctl.sh ] && \
	[ -x /etc/init.d/fanctl ] && \
	[ -f /usr/share/luci/menu.d/luci-app-fanctl.json ] && \
	[ -f /www/luci-static/resources/view/fanctl/overview.js ]
}

maybe_reboot() {
	[ "$AUTO_REBOOT" = "1" ] || return 0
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
	exit 0
}

# ---------- Этап 1: rootfs ---------------------------------------------------
rootfs_step() {
	if [ -f /etc/router/expand-rootfs.pending ]; then
		warn "Расширение rootfs уже запланировано (ждёт перезагрузки/повторной попытки) — попробую выполнить снова."
	fi

	cur_mb=$(get_rootfs_mb)
	cur_mb=${cur_mb:-0}
	# df у ext4 не учитывает метаданные — допускаем ~5% запаса от цели.
	need_mb=$(( ROOTFS_SIZE_MB * 95 / 100 ))
	say "Проверка rootfs: корневая ФС ${cur_mb} МБ (цель ${ROOTFS_SIZE_MB} МБ)"

	if [ "$cur_mb" -ge "$need_mb" ]; then
		say "Корневой раздел уже не меньше ${ROOTFS_SIZE_MB} МБ — расширение не требуется."
		return 0
	fi

	if [ "$SKIP_EXPAND" = "1" ]; then
		warn "rootfs меньше цели, но расширение пропущено (--skip-expand)"
		return 0
	fi

	if ! confirm "Корневой раздел ${cur_mb} МБ меньше ${ROOTFS_SIZE_MB} МБ. Увеличить его? [Y/n]" y; then
		say "Расширение rootfs отклонено. Выход."
		exit 0
	fi

	apk update || die "apk update не удался — проверьте интернет/DNS/время"
	apk add sfdisk resize2fs partx-utils || die "не удалось установить sfdisk/resize2fs/partx-utils"

	rc=0
	sh "$SCRIPT_DIR/scripts/expand-rootfs.sh" "$ROOTFS_SIZE_MB" || rc=$?
	if [ "$rc" -eq 2 ]; then
		warn "Таблица разделов изменена. Нужна перезагрузка, после неё resize2fs выполнится автоматически."
		warn "После перезагрузки запустите install.sh ещё раз (он продолжит установку)."
		[ "$AUTO_REBOOT" = "1" ] && maybe_reboot
		exit 2
	elif [ "$rc" -ne 0 ]; then
		die "расширение rootfs завершилось ошибкой (код $rc). Можно продолжить с --skip-expand"
	fi

	new_mb=$(get_rootfs_mb)
	say "Готово: корневой раздел ${new_mb:-?} МБ"
	df -h / 2>/dev/null || true
}

# ---------- Установка поддержки модема --------------------------------------
# Проба AT-порта с таймаутом без внешней команды timeout (на роутере её нет):
# sms_tool в фоне, ожидание до N секунд, затем принудительное завершение.
at_probe() {  # $1 = порт, $2 = AT-команда, $3 = таймаут в секундах (по умолчанию 3)
	_port=$1; _cmd=$2; _limit=${3:-3}
	_out="/tmp/at_probe_out.$$"
	sms_tool -d "$_port" at "$_cmd" > "$_out" 2>/dev/null &
	_pid=$!
	_waited=0
	while kill -0 "$_pid" 2>/dev/null && [ "$_waited" -lt "$_limit" ]; do
		sleep 1
		_waited=$((_waited + 1))
	done
	if kill -0 "$_pid" 2>/dev/null; then
		kill "$_pid" 2>/dev/null
		sleep 1
		kill -9 "$_pid" 2>/dev/null
		wait "$_pid" 2>/dev/null
		rm -f "$_out"
		return 1
	fi
	wait "$_pid" 2>/dev/null
	tr '\r' '\n' < "$_out" 2>/dev/null
	rm -f "$_out"
	return 0
}

# Основной AT-порт для proto xmm: первый отвечающий как Fibocom/L860.
# На L860 интерфейсы ttyACM* идут парами (ACM + bulk): ATI отвечает только
# основной порт, поэтому при неудаче пробуем AT+CGMM.
detect_at_port() {
	AT_PORT=""
	if ! command -v sms_tool >/dev/null 2>&1; then
		AT_PORT="/dev/ttyACM0"
		return
	fi
	for p in /dev/ttyACM0 /dev/ttyACM1 /dev/ttyACM2 /dev/ttyACM3; do
		[ -c "$p" ] || continue
		resp=$(at_probe "$p" "ATI" 3 || true)
		if ! echo "$resp" | grep -qiE 'Fibocom|L860|Built@'; then
			resp="$resp $(at_probe "$p" "AT+CGMM" 3 || true)"
		fi
		if echo "$resp" | grep -qiE 'Fibocom|L860'; then
			AT_PORT="$p"; break
		fi
		if [ -z "$AT_PORT" ] && echo "$resp" | grep -qiE 'Built@'; then
			AT_PORT="$p"
		fi
	done
	[ -n "$AT_PORT" ] || AT_PORT="/dev/ttyACM0"
}

# Второй свободный AT-порт для панелей и fanctl: основной порт занят proto xmm,
# и опрос через него может рвать LTE. Ищем порт, отличный от основного,
# который отвечает AT+CGMM/ATI как Fibocom/L860. Свои результаты кладёт в
# SECOND_AT_PORT; на L860 это /dev/ttyACM2 (ttyACM1 на AT не отвечает).
detect_secondary_at_port() {
	SECOND_AT_PORT=""
	command -v sms_tool >/dev/null 2>&1 || return 1
	_main="${AT_PORT:-$(uci -q get "network.$IFACE.device" 2>/dev/null)}"
	for p in /dev/ttyACM0 /dev/ttyACM1 /dev/ttyACM2 /dev/ttyACM3; do
		[ -c "$p" ] || continue
		[ "$p" = "$_main" ] && continue
		resp=$(at_probe "$p" "AT+CGMM" 3 || true)
		if echo "$resp" | grep -qiE 'Fibocom|L860'; then
			SECOND_AT_PORT="$p"
			return 0
		fi
		resp=$(at_probe "$p" "ATI" 3 || true)
		if echo "$resp" | grep -qiE 'Fibocom|L860'; then
			SECOND_AT_PORT="$p"
			return 0
		fi
	done
	return 1
}

install_modem_support() {
	say "Этап модема: базовые пакеты для LuCI и SMS/AT"
	apk update || die "apk update не удался — проверьте интернет/DNS/время"
	for pkg in luci lua sms-tool; do
		apk add "$pkg" >/dev/null 2>&1 || warn "не удалось установить пакет $pkg"
	done
	apk add luci-lib-nixio >/dev/null 2>&1 || apk add luci-lua-runtime >/dev/null 2>&1 || warn "не удалось установить luci-lib-nixio/luci-lua-runtime"

	say "Этап модема: фид XMM-модема (132lan) и luci-proto-xmm"
	# 25.12.7 -> 25.12, 25.12-SNAPSHOT -> 25.12, SNAPSHOT -> SNAPSHOT
	REL="${DISTRIB_RELEASE%%-*}"
	case "$REL" in
		*.*.*) REL="${REL%.*}" ;;
	esac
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
	apk add kmod-usb-acm kmod-usb-net-cdc-ncm >/dev/null 2>&1 || true

	if [ "$INSTALL_4ICEG" = "1" ]; then
		say "Этап модема: панели 4IceG (modemdata, sms-tool-js, modemband)"
		touch "$FEEDS"
		if ! grep -qF "$REPO_ADB" "$FEEDS" 2>/dev/null; then
			append_line "$FEEDS" "$REPO_ADB"
		fi
		if ! grep -qF "$EKO_ADB" "$FEEDS" 2>/dev/null; then
			append_line "$FEEDS" "$EKO_ADB"
		fi
		mkdir -p "$KEYDIR"
		if [ ! -s "$KEYDIR/IceG-apkpub.pem" ]; then
			dl "$REPO_KEY" "$KEYDIR/IceG-apkpub.pem" || warn "не удалось скачать ключ 4IceG"
		fi
		if [ ! -s "$KEYDIR/eko1-pub.pem" ]; then
			dl "$EKO_KEY" "$KEYDIR/eko1-pub.pem" || warn "не удалось скачать ключ eko.one.pl (modemdata может не установиться)"
		fi
		apk update >/dev/null 2>&1 || true
		for pkg in luci-app-modemdata luci-app-sms-tool-js luci-app-modemband; do
			apk add "$pkg" >/dev/null 2>&1 || warn "не удалось установить $pkg"
		done
		for pkg in luci-i18n-modemdata-ru luci-i18n-sms-tool-js-ru luci-i18n-modemband-ru; do
			apk add "$pkg" >/dev/null 2>&1 || true
		done
		# Замена старой панели: убираем 3ginfo-lite, только если modemdata встал.
		if apk info 2>/dev/null | grep -qx 'luci-app-modemdata'; then
			apk del luci-app-3ginfo-lite luci-i18n-3ginfo-lite-ru >/dev/null 2>&1 || true
		fi
	else
		say "Панели 4IceG пропущены (--no-4iceg)"
	fi

	say "Этап модема: определение AT-порта и настройка интерфейса $IFACE"
	detect_at_port
	echo "   AT-порт: $AT_PORT"
	detect_secondary_at_port || true
	if [ -n "$SECOND_AT_PORT" ]; then
		echo "   Второй AT-порт (панели/fanctl): $SECOND_AT_PORT"
	else
		warn "второй свободный AT-порт не найден — панели будут использовать основной порт $AT_PORT"
	fi
	MODEM_PANEL_PORT="${SECOND_AT_PORT:-$AT_PORT}"

	if [ -z "$APN" ]; then
		cur_apn=$(uci -q get "network.$IFACE.apn")
		if [ -n "$cur_apn" ]; then
			APN="$cur_apn"
		elif [ -t 0 ] && [ "$ASSUME_ALL" != "1" ]; then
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

	# Настройка панелей 4IceG на свободный второй AT-порт (если найден):
	# основной порт занят proto xmm, и опрос через него может рвать LTE.
	if [ -f /etc/config/defmodems ]; then
		DM_SECT=$(uci show defmodems 2>/dev/null | grep -E "=defmodems$|=defmodems'$" | head -n 1 | cut -d. -f2)
		[ -n "$DM_SECT" ] || DM_SECT=$(uci add defmodems defmodems)
		uci set "defmodems.$DM_SECT.modem=Fibocom L860-GL-16"
		uci set "defmodems.$DM_SECT.modemdata=serial"
		uci set "defmodems.$DM_SECT.comm_port=$MODEM_PANEL_PORT"
		uci set "defmodems.$DM_SECT.network=$IFACE"
		uci commit defmodems 2>/dev/null || true
	fi
	if [ -f /etc/config/modemband ]; then
		uci set modemband.@modemband[0].set_port="$MODEM_PANEL_PORT" 2>/dev/null || true
		uci set modemband.@modemband[0].iface="$IFACE" 2>/dev/null || true
		uci commit modemband 2>/dev/null || true
	fi
	if [ -f /etc/config/sms_tool_js ]; then
		S="sms_tool_js.@sms_tool_js[0]"
		uci set "$S".pnumber="7" 2>/dev/null || true
		for k in readport callport sendport ussdport atport; do
			uci set "$S.$k=$MODEM_PANEL_PORT" 2>/dev/null || true
		done
		uci commit sms_tool_js 2>/dev/null || true
	fi

	# Поднимаем интерфейс и перезапускаем веб-интерфейс.
	# netifd ищет обработчики протоколов (/lib/netifd/proto/*.sh) только при
	# своём запуске: если пакет luci-proto-xmm установлен только что, то у
	# интерфейса остаётся proto "none" и ifup ничего не делает. В этом случае
	# перезапускаем сеть, чтобы netifd загрузил xmm.sh, и поднимаем интерфейс ещё раз.
	if command -v ifup >/dev/null 2>&1; then
		ifup "$IFACE" >/dev/null 2>&1 || true
	fi
	if ! ifstatus "$IFACE" 2>/dev/null | jsonfilter -e '@.proto' 2>/dev/null | grep -q '^xmm$'; then
		say "netifd ещё не знает протокол xmm — перезапускаю сеть"
		/etc/init.d/network restart >/dev/null 2>&1 || true
		sleep 2
		if command -v ifup >/dev/null 2>&1; then
			ifup "$IFACE" >/dev/null 2>&1 || true
		fi
	fi
	rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache 2>/dev/null || true
	/etc/init.d/rpcd restart 2>/dev/null || true
	/etc/init.d/uhttpd enable 2>/dev/null || true
	/etc/init.d/uhttpd restart 2>/dev/null || true
}

# ---------- Установка остального функционала --------------------------------
copy_file() {  # src dst mode
	mkdir -p "$(dirname "$2")" || return 1
	cp "$1" "$2" || return 1
	chmod "$3" "$2"
}

install_rest_functionality() {
	say "Остальной функционал: базовые пакеты"
	apk update >/dev/null 2>&1 || true
	for pkg in lua gpiod-tools zram-swap; do
		apk add "$pkg" >/dev/null 2>&1 || warn "не удалось установить пакет $pkg"
	done
	if ! lua -e 'require("nixio")' >/dev/null 2>&1; then
		apk add luci-lib-nixio >/dev/null 2>&1 || apk add luci-lua-runtime >/dev/null 2>&1 || true
	fi
	if ! lua -e 'require("nixio")' >/dev/null 2>&1; then
		warn "Lua-модуль nixio недоступен: LED-хелпер и кнопка могут не запуститься"
	fi

	say "Остальной функционал: установка fanctl, modem-watchdog и LuCI-страницы"
	copy_file "$SCRIPT_DIR/scripts/fanctl.sh" /usr/bin/fanctl.sh 755 || die "не удалось установить fanctl.sh"
	copy_file "$SCRIPT_DIR/scripts/fanctl-led-breathe.lua" /usr/bin/fanctl-led-breathe.lua 755 || die "не удалось установить fanctl-led-breathe.lua"
	copy_file "$SCRIPT_DIR/scripts/fanctl-button.lua" /usr/bin/fanctl-button.lua 755 || die "не удалось установить fanctl-button.lua"
	copy_file "$SCRIPT_DIR/scripts/modem-watchdog.sh" /usr/bin/modem-watchdog.sh 755 || die "не удалось установить modem-watchdog.sh"
	copy_file "$SCRIPT_DIR/scripts/fanctl.init" /etc/init.d/fanctl 755 || die "не удалось установить /etc/init.d/fanctl"
	copy_file "$SCRIPT_DIR/scripts/modem-watchdog.init" /etc/init.d/modem-watchdog 755 || die "не удалось установить /etc/init.d/modem-watchdog"

	copy_file "$SCRIPT_DIR/scripts/rpcd-fanctl" /usr/libexec/rpcd/fanctl 755 || die "не удалось установить rpcd-fanctl"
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
	detect_secondary_at_port || true
	if [ -n "$SECOND_AT_PORT" ]; then
		uci set fanctl.main.modem_at_port="$SECOND_AT_PORT"
	fi
	uci set modem-watchdog.main.interface="$IFACE"
	uci commit fanctl
	uci commit modem-watchdog

	say "Остальной функционал: dtoverlay PWM в config.txt"
	OVERLAY_ADDED=0
	FOUND_CONFIG=0
	for cfg in /boot/config.txt /boot/firmware/config.txt; do
		[ -f "$cfg" ] || continue
		FOUND_CONFIG=1
		if ! grep -qE '^[[:space:]]*dtoverlay=pwm,pin=18,func=2' "$cfg"; then
			append_line "$cfg" 'dtoverlay=pwm,pin=18,func=2'
			OVERLAY_ADDED=1
			echo "   добавлено в $cfg"
		fi
	done
	if [ "$FOUND_CONFIG" -eq 0 ]; then
		warn "config.txt не найден (раздел /boot не смонтирован?). Добавьте вручную: dtoverlay=pwm,pin=18,func=2"
	fi

	say "Остальной функционал: включение сервисов"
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

	say "Остальной функционал установлен"
	cat <<EOF
  Веб-интерфейс:
    * LuCI → System → Router Control — состояние, действия, настройки fanctl/watchdog
    * LuCI → Modem(s) — modemdata, SMS/USSD/AT, выбор диапазонов (если ставились панели 4IceG)
  Интерфейс: $IFACE (proto xmm, AT ${AT_PORT:-?}, APN ${APN:-?})
EOF
	if [ "$OVERLAY_ADDED" = "1" ]; then
		echo "  Для применения dtoverlay=pwm нужна перезагрузка."
	fi
	maybe_reboot
}

# ---------- Основной сценарий ------------------------------------------------
rootfs_step

if modem_support_installed; then
	say "Проверка модема: поддержка Fibocom L860 уже установлена."
	if modem_is_up; then
		echo "   LTE-интерфейс $IFACE активен."
	else
		echo "   LTE-интерфейс $IFACE сейчас не активен (нет регистрации/подключения или модем не готов)."
		if confirm "Перенастроить поддержку модема (AT-порт, APN, интерфейс, панели)? [y/N]" n; then
			install_modem_support
			if [ "$ASSUME_ALL" != "1" ]; then
				say "Поддержка модема перенастроена. Проверьте модем, затем запустите install.sh снова для установки остального функционала."
				exit 0
			fi
		fi
	fi
else
	say "Проверка модема: поддержка Fibocom L860 ещё не установлена."
	if ! confirm "Установить поддержку модема (XMM-драйверы, LTE-интерфейс $IFACE, modemdata/SMS/диапазоны)? [Y/n]" y; then
		say "Установка поддержки модема отклонена. Выход."
		exit 0
	fi
	install_modem_support
	say "Поддержка модема установлена."
	if [ "$ASSUME_ALL" != "1" ]; then
		cat <<EOF
  Проверьте работу модема:
    * LuCI → Network → Interfaces: у $IFACE должен появиться Carrier/RX/TX;
    * LuCI → Modem(s): сигнал, оператор, диапазон, SMS.
  После проверки запустите install.sh ещё раз — скрипт предложит установить
  остальной функционал (вентилятор, LED, кнопка, watchdog, LuCI Router Control).
EOF
		exit 0
	fi
fi

if rest_installed; then
	say "Проверка остального функционала: уже установлен."
	if confirm "Переустановить/обновить остальной функционал? [y/N]" n; then
		install_rest_functionality
	else
		say "Остальной функционал уже установлен. Выход."
		exit 0
	fi
else
	if confirm "Установить остальной функционал (fanctl, LED, кнопка, modem-watchdog, zram, LuCI Router Control)? [Y/n]" y; then
		install_rest_functionality
	else
		say "Установка остального функционала отклонена. Выход."
		exit 0
	fi
fi
