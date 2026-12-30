#!/bin/sh
# modem-watchdog.sh — контроль USB-модема Fibocom L860-GL-16 (8087:095a).
#
# Назначение:
#   * заметить пропажу модема из sysfs (без открытия AT-порта);
#   * попытаться восстановить: цикл питания AUX 5V (если задан GPIO),
#     сброс xHCI (только если корень не на этом же контроллере) или reboot;
#   * писать состояние в /var/run/modem-watchdog.state для LuCI.
#
# Настройки: /etc/config/modem-watchdog, секция watchdog.main.
# Запуск демона: /usr/bin/modem-watchdog.sh daemon
# Ручные действия: power-cycle | reset-xhci | status

STATE_FILE="/var/run/modem-watchdog.state"
LOCK_DIR="/var/lock/modem-watchdog.lock.d"
REBOOT_COUNT_FILE="/etc/router/modem-watchdog.reboots"

log() { logger -t modem-watchdog "$*"; }
log_err() { logger -t modem-watchdog -p daemon.err "$*"; }

uci_get() { uci -q get "modem-watchdog.main.$1" 2>/dev/null; }

cfg_str() {
	v=$(uci_get "$1")
	[ -n "$v" ] && printf '%s' "$v" || printf '%s' "$2"
}

cfg_int() {
	v=$(uci_get "$1")
	case "$v" in
		''|*[!0-9]*) printf '%s' "$2" ;;
		*)
			# Убираем ведущие нули: "08" в арифметике ash — недопустимая восьмеричная запись.
			while :; do
				case "$v" in
					0?*) v=${v#0} ;;
					*) break ;;
				esac
			done
			printf '%s' "$v"
			;;
	esac
}

load_config() {
	ENABLED=$(cfg_int enabled 1)
	MODEM_VID=$(cfg_str vid 8087)
	MODEM_PID=$(cfg_str pid 095a)
	MODEM_IFACE=$(cfg_str interface LTE)
	CHECK_INTERVAL=$(cfg_int check_interval 10)
	BOOT_GRACE=$(cfg_int boot_grace 180)
	ABSENT_TIMEOUT=$(cfg_int absent_timeout 60)
	RECOVERY_MODE=$(cfg_str recovery_mode auto)
	AUX_GPIO=$(cfg_str aux_power_gpio "")
	AUX_ACTIVE=$(cfg_int aux_power_active 1)
	AUX_OFF_SECONDS=$(cfg_int aux_off_seconds 3)
	XHCI_DEVICE=$(cfg_str xhci_device 0000:01:00.0)
	REBOOT_ON_FAILURE=$(cfg_int reboot_on_failure 1)
	REBOOT_AFTER_ATTEMPTS=$(cfg_int reboot_after_attempts 2)
	MAX_REBOOTS=$(cfg_int max_reboots 2)
	STABLE_SECONDS=$(cfg_int stable_seconds 600)

	[ "$CHECK_INTERVAL" -lt 2 ] && CHECK_INTERVAL=2
	[ "$ABSENT_TIMEOUT" -lt "$CHECK_INTERVAL" ] && ABSENT_TIMEOUT=$CHECK_INTERVAL
	[ "$REBOOT_AFTER_ATTEMPTS" -lt 1 ] && REBOOT_AFTER_ATTEMPTS=1
	return 0
}

uptime_s() {
	cut -d. -f1 /proc/uptime 2>/dev/null || echo 0
}

modem_present() {
	for dev in /sys/bus/usb/devices/*; do
		[ "$(cat "$dev/idVendor" 2>/dev/null)" = "$MODEM_VID" ] || continue
		[ "$(cat "$dev/idProduct" 2>/dev/null)" = "$MODEM_PID" ] || continue
		return 0
	done
	return 1
}

# 0 — корень не на этом xHCI, сброс допустим; 1 — корень на xHCI (нельзя).
root_on_xhci() {
	mm=$(awk '$5 == "/" {print $3; exit}' /proc/self/mountinfo 2>/dev/null)
	[ -n "$mm" ] || return 1
	for blk in /sys/class/block/*; do
		[ -f "$blk/dev" ] || continue
		[ "$(cat "$blk/dev" 2>/dev/null)" = "$mm" ] || continue
		path=$(readlink -f "$blk" 2>/dev/null)
		case "$path" in
			*/"$XHCI_DEVICE"/*) return 0 ;;
		esac
	done
	return 1
}

gpio_base() {
	for chip in /sys/class/gpio/gpiochip*; do
		[ -r "$chip/label" ] || continue
		case "$(cat "$chip/label")" in
			pinctrl-bcm2711|pinctrl-bcm2712|pinctrl-bcm2835)
				cat "$chip/base"
				return 0
				;;
		esac
	done
	return 1
}

gpio_write() {  # $1 = BCM gpio, $2 = value
	base=$(gpio_base) || return 1
	num=$(( base + $1 ))
	path="/sys/class/gpio/gpio$num"
	if [ ! -d "$path" ]; then
		echo "$num" > /sys/class/gpio/export 2>/dev/null || [ -d "$path" ] || return 1
		sleep 1
	fi
	echo out > "$path/direction" 2>/dev/null || return 1
	echo "$2" > "$path/value" 2>/dev/null || return 1
	return 0
}

# 0 — цикл питания выполнен; 2 — AUX GPIO не настроен; 1 — ошибка.
aux_power_cycle() {
	[ -n "$AUX_GPIO" ] || return 2
	case "$AUX_GPIO" in
		*[!0-9]*) log_err "aux_power_gpio=$AUX_GPIO не является номером GPIO"; return 1 ;;
	esac

	if [ "$AUX_ACTIVE" -eq 1 ]; then
		active=1; inactive=0
	else
		active=0; inactive=1
	fi

	log "цикл питания модема через GPIO$AUX_GPIO (выключение на ${AUX_OFF_SECONDS}с)"
	gpio_write "$AUX_GPIO" "$inactive" || { log_err "не удалось управлять GPIO$AUX_GPIO"; return 1; }
	sleep "$AUX_OFF_SECONDS"
	gpio_write "$AUX_GPIO" "$active" || { log_err "не удалось включить GPIO$AUX_GPIO"; return 1; }
	sleep 1
	return 0
}

# 0 — сброс xHCI выполнен; 2 — нельзя (корень на xHCI); 1 — ошибка.
reset_xhci() {
	if root_on_xhci; then
		log_err "корневая ФС находится на том же xHCI ($XHCI_DEVICE) — сброс контроллера небезопасен"
		return 2
	fi
	drv="/sys/bus/pci/drivers/xhci_hcd"
	if [ ! -e "$drv/$XHCI_DEVICE" ]; then
		log_err "xHCI-устройство $XHCI_DEVICE не найдено в $drv"
		return 1
	fi

	log "сброс xHCI $XHCI_DEVICE (unbind/bind)"
	echo "$XHCI_DEVICE" > "$drv/unbind" 2>/dev/null || { log_err "unbind $XHCI_DEVICE не удался"; return 1; }
	sleep 2
	echo "$XHCI_DEVICE" > "$drv/bind" 2>/dev/null || { log_err "bind $XHCI_DEVICE не удался"; return 1; }
	sleep 3
	return 0
}

reboot_count() {
	cat "$REBOOT_COUNT_FILE" 2>/dev/null || echo 0
}

# 0 — перезагрузка запланирована; 1 — лимит исчерпан/не удалось.
reboot_guard() {
	count=$(reboot_count)
	case "$count" in ''|*[!0-9]*) count=0 ;; esac
	if [ "$count" -ge "$MAX_REBOOTS" ]; then
		log_err "лимит перезагрузок ($MAX_REBOOTS) исчерпан — требуется ручное вмешательство"
		return 1
	fi
	mkdir -p /etc/router
	echo $((count + 1)) > "$REBOOT_COUNT_FILE"
	log_err "перезагрузка роутера для восстановления модема (попытка $((count + 1))/$MAX_REBOOTS)"
	sync
	sleep 2
	/sbin/reboot
	return 0
}

write_state() {
	tmp="${STATE_FILE}.tmp.$$"
	{
		echo "UPDATED=$(date +%s 2>/dev/null || echo 0)"
		echo "PRESENT=${PRESENT:-0}"
		echo "ABSENT_FOR=${ABSENT_FOR:-0}"
		echo "ATTEMPTS=${ATTEMPTS:-0}"
		echo "LAST_ACTION=${LAST_ACTION:-none}"
		echo "LAST_ACTION_TIME=${LAST_ACTION_TIME:-0}"
		echo "ENABLED=${ENABLED:-1}"
		echo "AUX_GPIO=${AUX_GPIO}"
		echo "RECOVERY_MODE=${RECOVERY_MODE}"
		echo "REBOOT_ON_FAILURE=${REBOOT_ON_FAILURE}"
		echo "REBOOTS=$(reboot_count)"
	} > "$tmp" 2>/dev/null && mv "$tmp" "$STATE_FILE"
}

acquire_lock() {
	mkdir -p /var/lock
	if ! mkdir "$LOCK_DIR" 2>/dev/null; then
		oldpid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
		if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null; then
			log "уже запущен (pid $oldpid), выходим"
			exit 0
		fi
		rm -rf "$LOCK_DIR"
		mkdir "$LOCK_DIR" 2>/dev/null || exit 1
	fi
	echo $$ > "$LOCK_DIR/pid"
}

run_daemon() {
	mkdir -p /var/run
	acquire_lock
	trap 'release_lock' EXIT
	trap 'release_lock; exit 0' TERM INT

	start_time=$(uptime_s)
	boot_ready=$(( start_time + BOOT_GRACE ))
	present_streak=0
	absent_since=0
	attempts=0
	last_attempt=-99999
	last_action="none"
	last_action_time=0
	was_absent=0
	PRESENT=0
	ABSENT_FOR=0
	ATTEMPTS=0
	LAST_ACTION="none"
	LAST_ACTION_TIME=0

	log "запущен: ${MODEM_VID}:${MODEM_PID}, интервал ${CHECK_INTERVAL}с, режим ${RECOVERY_MODE}"

	while true; do
		now=$(uptime_s)

		if modem_present; then
			if [ "$was_absent" -eq 1 ]; then
				log "модем снова обнаружен на USB"
			fi
			was_absent=0
			PRESENT=1
			ABSENT_FOR=0
			absent_since=0
			attempts=0
			ATTEMPTS=0
			present_streak=$(( present_streak + CHECK_INTERVAL ))

			if [ "$present_streak" -ge "$STABLE_SECONDS" ] && [ -f "$REBOOT_COUNT_FILE" ]; then
				rm -f "$REBOOT_COUNT_FILE"
				log "модем стабилен ${STABLE_SECONDS}с — счётчик перезагрузок сброшен"
			fi
		else
			was_absent=1
			PRESENT=0
			present_streak=0
			[ "$absent_since" -eq 0 ] && absent_since=$now
			ABSENT_FOR=$(( now - absent_since ))

			if [ "$now" -ge "$boot_ready" ] && \
			   [ "$ABSENT_FOR" -ge "$ABSENT_TIMEOUT" ] && \
			   [ $(( now - last_attempt )) -ge "$ABSENT_TIMEOUT" ]; then
				attempts=$(( attempts + 1 ))
				ATTEMPTS=$attempts
				last_attempt=$now
				log_err "модем отсутствует ${ABSENT_FOR}с — попытка восстановления #$attempts (режим $RECOVERY_MODE)"

				done_ok=0
				action="none"

				# Если мягкие попытки (цикл питания / сброс xHCI) уже исчерпаны —
				# переходим к перезагрузке вместо бесконечных повторов.
				if [ "$REBOOT_ON_FAILURE" -eq 1 ] && [ "$attempts" -gt "$REBOOT_AFTER_ATTEMPTS" ]; then
					if reboot_guard; then done_ok=1; action="reboot"; fi
				else
					case "$RECOVERY_MODE" in
						power_cycle)
							if aux_power_cycle; then done_ok=1; action="power_cycle"; fi
							;;
						reset_xhci)
							rc=0; reset_xhci || rc=$?
							[ "$rc" -eq 0 ] && { done_ok=1; action="reset_xhci"; }
							;;
						reboot)
							if reboot_guard; then done_ok=1; action="reboot"; fi
							;;
						auto|*)
							if [ -n "$AUX_GPIO" ]; then
								if aux_power_cycle; then done_ok=1; action="power_cycle"; fi
							elif root_on_xhci; then
								if reboot_guard; then done_ok=1; action="reboot"; fi
							else
								rc=0; reset_xhci || rc=$?
								if [ "$rc" -eq 0 ]; then
									done_ok=1; action="reset_xhci"
								fi
							fi
							;;
					esac
				fi

				if [ "$done_ok" -eq 0 ] && [ "$REBOOT_ON_FAILURE" -eq 1 ] && \
				   [ "$attempts" -ge "$REBOOT_AFTER_ATTEMPTS" ]; then
					if reboot_guard; then action="reboot"; done_ok=1; fi
				fi

				if [ "$done_ok" -eq 0 ]; then
					action="failed"
					log_err "восстановление не выполнено (режим $RECOVERY_MODE)"
				fi

				last_action=$action
				last_action_time=$now
				LAST_ACTION=$action
				LAST_ACTION_TIME=$now
				log "действие watchdog: $action"
			fi
		fi

		write_state
		sleep "$CHECK_INTERVAL"
	done
}

release_lock() {
	oldpid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
	[ "$oldpid" = "$$" ] && rm -rf "$LOCK_DIR"
}

load_config

case "$1" in
	daemon)
		[ "$ENABLED" = "0" ] && exit 0
		run_daemon
		;;
	power-cycle)
		aux_power_cycle
		;;
	reset-xhci)
		reset_xhci
		;;
	status)
		[ -f "$STATE_FILE" ] && cat "$STATE_FILE" || {
			echo "PRESENT=0"; echo "UPDATED=0"; echo "ENABLED=$ENABLED"
		}
		;;
	*)
		echo "usage: $0 {daemon|power-cycle|reset-xhci|status}" >&2
		exit 1
		;;
esac
