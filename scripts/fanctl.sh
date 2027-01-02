#!/bin/sh
# fanctl.sh - управление 3-pin вентилятором через аппаратный PWM Raspberry Pi 4,
# watchdog по тахометру, три светодиода, системная кнопка и статус для LuCI.
#
# Настройки читаются из /etc/config/fanctl (секция fanctl.main), значения ниже —
# запасные на случай отсутствия uci/конфига.
#
#   PWM-вентилятор: GPIO18 (PWM0, pin 12), период ~25 кГц
#   Тахометр:       GPIO24 (pin 18), подтяжка к 3.3 В
#   LED сети:       GPIO27 (pin 13)
#   LED отказа:     GPIO25 (pin 22)
#   LED heartbeat:  GPIO23 (pin 16)
#   Кнопка:         GPIO17 (pin 11), активный LOW (кнопка на GND)

# ---------- Настройки по умолчанию (перекрываются UCI) ----------
PWM_CHIP="/sys/class/pwm/pwmchip0"
PWM_CH="0"
PERIOD_NS=40000

CPU_TMIN=40
CPU_TMAX=65
MODEM_TMIN=40
MODEM_TMAX=65

MIN_DUTY=40
MAX_DUTY=100
HYST=5
INTERVAL=5
TEMP_FILTER=4           # коэффициент EMA для температуры CPU (1 = без сглаживания)

TACH_CHIP="gpiochip0"
TACH_LINE=24
TACH_TIMEOUT=3
TACH_CHECK_EVERY=6
TACH_FAIL_LIMIT=3
FAN_RESTART_ON_FAULT=0

LED_NET_GPIO=27
LED_FAULT_GPIO=25
LED_HEARTBEAT_GPIO=23
LED_FAULT_ENABLED=1

LED_NET_BLINK_MS=500
LED_NET_STATE_FILE="/tmp/fanctl.led_net_state"
LED_NET_BLINK_PID_FILE="/tmp/fanctl.led_net_blink.pid"
LED_HEARTBEAT_PID_FILE="/tmp/fanctl.led_heartbeat.pid"
LED_BREATHE_HELPER="/usr/bin/fanctl-led-breathe.lua"

BUTTON_GPIO=17
BUTTON_HOLD_SECONDS=5
BUTTON_TRIPLE_WINDOW_MS=1500
BUTTON_HELPER="/usr/bin/fanctl-button.lua"
BUTTON_PID_FILE="/tmp/fanctl.button.pid"

# Температура модема читается по второму свободному AT-порту (AT+MTSM=1
# через sms_tool): основной /dev/ttyACM0 занят netifd proto xmm, и трогать
# его нельзя. При ошибке чтения обороты считаются только по CPU.
MODEM_TEMP_ENABLED=1
MODEM_AT_PORT="/dev/ttyACM2"
MODEM_TEMP_EVERY=3
MODEM_TIMEOUT=3
MODEM_VID="8087"
MODEM_PID="095a"

# Проверка сети: российские сайты из "белого списка" и зарубежные (контроль).
# Если российские доступны, а зарубежные нет — режим "белого списка".
# Проба выполняется в фоне раз в NET_CHECK_EVERY циклов и не задерживает
# регулировку вентилятора.
RUS_CHECK_HOSTS="ya.ru mail.ru vk.com gosuslugi.ru"
GLOBAL_CHECK_HOSTS="example.com github.com wikipedia.org"
NET_PROBE_TIMEOUT=2
NET_CHECK_EVERY=6
INTERNET_FAIL_LIMIT=2
INTERNET_OK_LIMIT=2
NET_PROBE_PID_FILE="/tmp/fanctl.net_probe.pid"
NET_PROBE_RESULT_FILE="/tmp/fanctl.net_probe.result"

STATE_FILE="/tmp/fanctl.last"
STATUS_FILE="/tmp/fanctl.status"
LOCK_DIR="/var/lock/fanctl.lock.d"

# ---------- UCI ----------
uci_get() {
    uci -q get "fanctl.main.$1" 2>/dev/null
}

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
    PWM_CHIP=$(cfg_str pwm_chip "$PWM_CHIP")
    PWM_CH="$(cfg_int pwm_channel "$PWM_CH")"
    PERIOD_NS=$(cfg_int period_ns "$PERIOD_NS")

    CPU_TMIN=$(cfg_int cpu_tmin "$CPU_TMIN")
    CPU_TMAX=$(cfg_int cpu_tmax "$CPU_TMAX")
    MODEM_TMIN=$(cfg_int modem_tmin "$MODEM_TMIN")
    MODEM_TMAX=$(cfg_int modem_tmax "$MODEM_TMAX")
    MIN_DUTY=$(cfg_int min_duty "$MIN_DUTY")
    MAX_DUTY=$(cfg_int max_duty "$MAX_DUTY")
    HYST=$(cfg_int hysteresis "$HYST")
    INTERVAL=$(cfg_int interval "$INTERVAL")
    TEMP_FILTER=$(cfg_int temp_filter "$TEMP_FILTER")

    TACH_CHIP=$(cfg_str tach_chip "$TACH_CHIP")
    TACH_LINE=$(cfg_int tach_line "$TACH_LINE")
    TACH_TIMEOUT=$(cfg_int tach_timeout "$TACH_TIMEOUT")
    TACH_CHECK_EVERY=$(cfg_int tach_check_every "$TACH_CHECK_EVERY")
    TACH_FAIL_LIMIT=$(cfg_int tach_fail_limit "$TACH_FAIL_LIMIT")
    FAN_RESTART_ON_FAULT=$(cfg_int fan_restart_on_fault "$FAN_RESTART_ON_FAULT")

    LED_NET_GPIO=$(cfg_int led_net_gpio "$LED_NET_GPIO")
    LED_FAULT_GPIO=$(cfg_int led_fault_gpio "$LED_FAULT_GPIO")
    LED_HEARTBEAT_GPIO=$(cfg_int led_heartbeat_gpio "$LED_HEARTBEAT_GPIO")
    LED_FAULT_ENABLED=$(cfg_int led_fault_enabled "$LED_FAULT_ENABLED")
    LED_NET_BLINK_MS=$(cfg_int led_net_blink_ms "$LED_NET_BLINK_MS")

    BUTTON_GPIO=$(cfg_int button_gpio "$BUTTON_GPIO")
    BUTTON_HOLD_SECONDS=$(cfg_int button_hold_seconds "$BUTTON_HOLD_SECONDS")
    BUTTON_TRIPLE_WINDOW_MS=$(cfg_int button_triple_window_ms "$BUTTON_TRIPLE_WINDOW_MS")

    MODEM_TEMP_ENABLED=$(cfg_int modem_temp_enabled "$MODEM_TEMP_ENABLED")
    MODEM_AT_PORT=$(cfg_str modem_at_port "$MODEM_AT_PORT")
    MODEM_TEMP_EVERY=$(cfg_int modem_temp_every "$MODEM_TEMP_EVERY")
    MODEM_TIMEOUT=$(cfg_int modem_timeout "$MODEM_TIMEOUT")
    MODEM_VID=$(cfg_str modem_vid "$MODEM_VID")
    MODEM_PID=$(cfg_str modem_pid "$MODEM_PID")

    RUS_CHECK_HOSTS=$(cfg_str rus_check_hosts "$RUS_CHECK_HOSTS")
    GLOBAL_CHECK_HOSTS=$(cfg_str global_check_hosts "$GLOBAL_CHECK_HOSTS")
    NET_PROBE_TIMEOUT=$(cfg_int net_probe_timeout "$NET_PROBE_TIMEOUT")
    NET_CHECK_EVERY=$(cfg_int net_check_every "$NET_CHECK_EVERY")
    INTERNET_FAIL_LIMIT=$(cfg_int internet_fail_limit "$INTERNET_FAIL_LIMIT")
    INTERNET_OK_LIMIT=$(cfg_int internet_ok_limit "$INTERNET_OK_LIMIT")

    # Защита от значений, которые ломают цикл (0 = busy-loop, отрицательное = ошибка арифметики).
    [ "$NET_PROBE_TIMEOUT" -lt 1 ] && NET_PROBE_TIMEOUT=1
    [ "$NET_PROBE_TIMEOUT" -gt 10 ] && NET_PROBE_TIMEOUT=10
    [ "$NET_CHECK_EVERY" -lt 1 ] && NET_CHECK_EVERY=1
    [ "$TEMP_FILTER" -lt 1 ] && TEMP_FILTER=1
    [ "$TACH_CHECK_EVERY" -lt 1 ] && TACH_CHECK_EVERY=1
    [ "$TACH_FAIL_LIMIT" -lt 1 ] && TACH_FAIL_LIMIT=1
    [ "$INTERNET_FAIL_LIMIT" -lt 1 ] && INTERNET_FAIL_LIMIT=1
    [ "$INTERNET_OK_LIMIT" -lt 1 ] && INTERNET_OK_LIMIT=1
    [ "$INTERVAL" -lt 1 ] && INTERVAL=1
    [ "$TACH_TIMEOUT" -lt 1 ] && TACH_TIMEOUT=1
    [ "$TACH_TIMEOUT" -gt 60 ] && TACH_TIMEOUT=60
    [ "$MODEM_TIMEOUT" -lt 1 ] && MODEM_TIMEOUT=1
    [ "$MODEM_TEMP_EVERY" -lt 1 ] && MODEM_TEMP_EVERY=1
    [ "$BUTTON_HOLD_SECONDS" -lt 1 ] && BUTTON_HOLD_SECONDS=1
    [ "$LED_NET_BLINK_MS" -lt 50 ] && LED_NET_BLINK_MS=50
    [ "$PERIOD_NS" -lt 1 ] && PERIOD_NS=40000
    [ "$MIN_DUTY" -gt 100 ] && MIN_DUTY=100
    [ "$MAX_DUTY" -gt 100 ] && MAX_DUTY=100
    if [ "$MIN_DUTY" -gt "$MAX_DUTY" ]; then
        _d=$MIN_DUTY; MIN_DUTY=$MAX_DUTY; MAX_DUTY=$_d
    fi
    return 0
}

# ---------- Служебные функции ----------
log() { logger -t fanctl "$*"; }
log_err() { logger -t fanctl -p daemon.err "$*"; }

# BusyBox sleep в некоторых сборках OpenWrt не принимает дробные секунды.
sleep_ms() {
    if command -v usleep >/dev/null 2>&1; then
        usleep "$(( $1 * 1000 ))"
    else
        sleep "$(( ($1 + 999) / 1000 ))"
    fi
}

# ---------- Singleton lock ----------
acquire_lock() {
    mkdir -p /var/lock
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        oldpid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
        if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null; then
            log "уже запущен (pid $oldpid), выходим"
            exit 0
        fi
        rm -rf "$LOCK_DIR"
        mkdir "$LOCK_DIR" 2>/dev/null || { log_err "не удалось создать lock $LOCK_DIR"; exit 1; }
    fi
    echo $$ > "$LOCK_DIR/pid"
}

release_lock() {
    oldpid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
    [ "$oldpid" = "$$" ] && rm -rf "$LOCK_DIR"
}

# ---------- PWM вентилятора ----------
pwm_init() {
    if [ ! -d "$PWM_CHIP" ]; then
        log_err "PWM-контроллер $PWM_CHIP не найден (нужен dtoverlay=pwm,pin=18,func=2 в config.txt)"
        return 1
    fi

    if [ ! -d "$PWM_PATH" ]; then
        if ! echo "$PWM_CH" > "$PWM_CHIP/export" 2>/dev/null; then
            [ -d "$PWM_PATH" ] || { log_err "не удалось экспортировать PWM-канал $PWM_CH"; return 1; }
        fi
        sleep_ms 200
    fi

    [ -d "$PWM_PATH" ] || { log_err "PWM-канал $PWM_PATH не появился"; return 1; }

    echo 0 > "$PWM_PATH/enable" 2>/dev/null || true
    if ! echo "$PERIOD_NS" > "$PWM_PATH/period" 2>/dev/null; then
        log_err "не удалось записать period=$PERIOD_NS в $PWM_PATH"
        return 1
    fi
    echo 0 > "$PWM_PATH/duty_cycle" 2>/dev/null || true
    if ! echo 1 > "$PWM_PATH/enable" 2>/dev/null; then
        log_err "не удалось включить PWM в $PWM_PATH"
        return 1
    fi
    echo 0 > "$STATE_FILE"
    return 0
}

set_pwm_duty() {
    pct=$1
    [ "$pct" -lt 0 ] && pct=0
    [ "$pct" -gt 100 ] && pct=100

    last=$(cat "$STATE_FILE" 2>/dev/null)
    [ -z "$last" ] && last=0

    # Разгонный импульс: если вентилятор стоял, коротко даём 100%,
    # иначе 3-pin вентилятор может не тронуться с места на малых оборотах.
    if [ "$last" -eq 0 ] && [ "$pct" -gt 0 ]; then
        echo "$PERIOD_NS" > "$PWM_PATH/duty_cycle" 2>/dev/null
        sleep_ms 300
    fi

    duty_ns=$(( PERIOD_NS * pct / 100 ))
    if ! echo "$duty_ns" > "$PWM_PATH/duty_cycle" 2>/dev/null; then
        log_err "не удалось установить duty_cycle=$duty_ns ($pct%)"
        return 1
    fi
    echo "$pct" > "$STATE_FILE"
    return 0
}

get_cpu_temp() {
    raw=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null)
    case "$raw" in ''|*[!0-9-]*) raw=0 ;; esac
    echo $(( raw / 1000 ))
}

duty_from_temp() {
    t=$1; tmin=$2; tmax=$3
    if [ "$t" -le "$tmin" ]; then echo "$MIN_DUTY"; return; fi
    if [ "$t" -ge "$tmax" ]; then echo "$MAX_DUTY"; return; fi
    [ "$tmax" -le "$tmin" ] && { echo "$MAX_DUTY"; return; }
    echo $(( MIN_DUTY + (t - tmin) * (MAX_DUTY - MIN_DUTY) / (tmax - tmin) ))
}

# ---------- Тахометр ----------
TACH_ENABLED=0

tach_init() {
    if command -v gpiomon >/dev/null 2>&1; then
        TACH_ENABLED=1
    else
        TACH_ENABLED=0
        log_err "gpiomon не найден (нужен gpiod-tools) — watchdog тахометра отключён"
    fi
}

# 0 — импульс пришёл, 1 — тишина за TACH_TIMEOUT секунд.
tach_check_spinning() {
    [ "$TACH_ENABLED" -eq 1 ] || return 0
    out=$(gpiomon -c "$TACH_CHIP" -e falling -n 1 -b pull-up \
          --idle-timeout "${TACH_TIMEOUT}s" -F "%e" "$TACH_LINE" 2>/dev/null)
    [ -n "$out" ]
}

# ---------- Модем ----------
# Температура чипа модема: AT+MTSM=1 по второму AT-порту, ответ "+MTSM: <°C>".
# Команды timeout на роутере нет, поэтому sms_tool запускается в фоне с
# собственным ожиданием и принудительным завершением. Печатает только число.
get_modem_temp() {
    [ -c "$MODEM_AT_PORT" ] || return 1
    command -v sms_tool >/dev/null 2>&1 || return 1

    _out="/tmp/fanctl.modem_temp.$$"
    sms_tool -d "$MODEM_AT_PORT" at "AT+MTSM=1" > "$_out" 2>/dev/null &
    _pid=$!
    _waited=0
    while kill -0 "$_pid" 2>/dev/null && [ "$_waited" -lt "$MODEM_TIMEOUT" ]; do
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

    _val=$(tr '\r' '\n' < "$_out" 2>/dev/null | grep -oE '\+MTSM:[[:space:]]*-?[0-9]+' | head -n 1 | grep -oE '\-?[0-9]+$')
    rm -f "$_out"
    case "$_val" in
        ''|*[!0-9-]*) return 1 ;;
    esac
    if [ "$_val" -lt -20 ] || [ "$_val" -gt 120 ]; then
        return 1
    fi
    echo "$_val"
}

modem_is_present() {
    for dev in /sys/bus/usb/devices/*; do
        [ "$(cat "$dev/idVendor" 2>/dev/null)" = "$MODEM_VID" ] || continue
        [ "$(cat "$dev/idProduct" 2>/dev/null)" = "$MODEM_PID" ] || continue
        return 0
    done
    return 1
}

# Проверка доступности одного сайта. Предпочитаем HTTP(S): ICMP часто
# фильтруется, а HTTPS-запрос показывает реальную доступность ресурса.
probe_host() {
    host="$1"
    url="https://$host/"
    if command -v curl >/dev/null 2>&1; then
        curl -ksSL --max-time "$NET_PROBE_TIMEOUT" -o /dev/null "$url" >/dev/null 2>&1 && return 0
    elif command -v uclient-fetch >/dev/null 2>&1; then
        uclient-fetch -q -T "$NET_PROBE_TIMEOUT" -O /dev/null --no-check-certificate "$url" >/dev/null 2>&1 && return 0
    elif command -v wget >/dev/null 2>&1; then
        wget -q -T "$NET_PROBE_TIMEOUT" -O /dev/null "$url" >/dev/null 2>&1 && return 0
    else
        ping -c 1 -W "$NET_PROBE_TIMEOUT" "$host" >/dev/null 2>&1 && return 0
    fi
    return 1
}

hosts_reachable() {
    for host in $1; do
        if probe_host "$host"; then
            return 0
        fi
    done
    return 1
}

# online   — есть обычный интернет (доступны российские и/или зарубежные сайты);
# whitelist — доступны российские сайты, но зарубежные недоступны;
# offline  — недоступны ни российские, ни зарубежные сайты.
detect_net_mode() {
    rus=0
    glob=0
    hosts_reachable "$RUS_CHECK_HOSTS" && rus=1
    hosts_reachable "$GLOBAL_CHECK_HOSTS" && glob=1

    if [ "$rus" -eq 1 ] && [ "$glob" -eq 0 ]; then
        echo whitelist
    elif [ "$rus" -eq 1 ] || [ "$glob" -eq 1 ]; then
        echo online
    else
        echo offline
    fi
}

# Проба сети выполняется в фоне: основной цикл (регулировка вентилятора и
# тахометр) не должен ждать медленные HTTPS-запросы.
net_probe_running() {
    _pid=$(cat "$NET_PROBE_PID_FILE" 2>/dev/null)
    [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null
}

net_probe_start() {
    rm -f "$NET_PROBE_RESULT_FILE"
    (
        _mode=$(detect_net_mode)
        _tmp="${NET_PROBE_RESULT_FILE}.tmp.$$"
        if printf '%s\n' "$_mode" > "$_tmp"; then
            mv "$_tmp" "$NET_PROBE_RESULT_FILE" 2>/dev/null || rm -f "$_tmp"
        fi
    ) &
    echo $! > "$NET_PROBE_PID_FILE"
}

net_probe_stop() {
    _pid=$(cat "$NET_PROBE_PID_FILE" 2>/dev/null)
    [ -n "$_pid" ] && kill "$_pid" 2>/dev/null
    rm -f "$NET_PROBE_PID_FILE" "$NET_PROBE_RESULT_FILE"
    rm -f "${NET_PROBE_RESULT_FILE}".tmp.* 2>/dev/null
}

# ---------- GPIO sysfs ----------
GPIO_SYSFS_BASE=""

gpio_detect_base() {
    if [ ! -d /sys/class/gpio ]; then
        log_err "/sys/class/gpio отсутствует (в ядре не включён CONFIG_GPIO_SYSFS)"
        return 1
    fi
    for chip in /sys/class/gpio/gpiochip*; do
        [ -r "$chip/label" ] || continue
        case "$(cat "$chip/label")" in
            pinctrl-bcm2711|pinctrl-bcm2712|pinctrl-bcm2835)
                GPIO_SYSFS_BASE=$(cat "$chip/base")
                return 0
                ;;
        esac
    done
    log_err "не найден GPIO-контроллер pinctrl-bcm2711/bcm2712/bcm2835"
    return 1
}

gpio_sysfs_number() {
    echo "$(( GPIO_SYSFS_BASE + $1 ))"
}

gpio_sysfs_path() {
    echo "/sys/class/gpio/gpio$(gpio_sysfs_number "$1")"
}

gpio_export() {  # $1 = BCM gpio, $2 = in|out
    gpio=$1
    direction=$2
    number=$(gpio_sysfs_number "$gpio")
    path="/sys/class/gpio/gpio$number"

    if [ ! -d "$path" ]; then
        if ! echo "$number" > /sys/class/gpio/export 2>/dev/null; then
            [ -d "$path" ] || { log_err "не удалось экспортировать BCM GPIO$gpio как sysfs GPIO$number"; return 1; }
        fi
        sleep_ms 100
    fi

    if ! echo "$direction" > "$path/direction" 2>/dev/null; then
        log_err "не удалось настроить BCM GPIO$gpio как $direction"
        return 1
    fi
    return 0
}

led_export() { gpio_export "$1" out; }
button_export() { gpio_export "$BUTTON_GPIO" in; }

button_stop() {
    if [ -f "$BUTTON_PID_FILE" ]; then
        kill "$(cat "$BUTTON_PID_FILE")" 2>/dev/null
        rm -f "$BUTTON_PID_FILE"
    fi
}

button_start() {
    button_stop
    if [ ! -x "$BUTTON_HELPER" ] || ! command -v lua >/dev/null 2>&1; then
        log_err "обработчик кнопки недоступен: нужен $BUTTON_HELPER и Lua"
        return 1
    fi
    path="$(gpio_sysfs_path "$BUTTON_GPIO")/value"
    "$BUTTON_HELPER" "$path" "$BUTTON_HOLD_SECONDS" "$BUTTON_TRIPLE_WINDOW_MS" &
    echo $! > "$BUTTON_PID_FILE"
    log "кнопка: GPIO${BUTTON_GPIO}, удержание ${BUTTON_HOLD_SECONDS}с = poweroff, три нажатия = reboot"
    return 0
}

led_raw_set() {  # $1 = BCM gpio, $2 = 0|1
    path=$(gpio_sysfs_path "$1")
    [ -e "$path/value" ] && echo "$2" > "$path/value" 2>/dev/null
}

led_fault_set() {  # $1 = 0|1
    [ "$LED_FAULT_ENABLED" -eq 1 ] && led_raw_set "$LED_FAULT_GPIO" "$1"
}

# ---------- Светодиод сети ----------
LED_NET_CURRENT="off"

led_net_blink_stop() {
    if [ -f "$LED_NET_BLINK_PID_FILE" ]; then
        pid=$(cat "$LED_NET_BLINK_PID_FILE" 2>/dev/null)
        [ -n "$pid" ] && kill "$pid" 2>/dev/null
        rm -f "$LED_NET_BLINK_PID_FILE"
    fi
}

led_net_blink_start() {
    path="$(gpio_sysfs_path "$LED_NET_GPIO")/value"
    if [ -x "$LED_BREATHE_HELPER" ] && command -v lua >/dev/null 2>&1; then
        "$LED_BREATHE_HELPER" "$path" breathe &
        echo $! > "$LED_NET_BLINK_PID_FILE"
        return
    fi

    (
        while true; do
            led_raw_set "$LED_NET_GPIO" 1
            sleep_ms "$LED_NET_BLINK_MS"
            led_raw_set "$LED_NET_GPIO" 0
            sleep_ms "$LED_NET_BLINK_MS"
        done
    ) &
    echo $! > "$LED_NET_BLINK_PID_FILE"
}

# Режим "белого списка": три коротких вспышки — пауза — три коротких вспышки...
led_net_triple_start() {
    path="$(gpio_sysfs_path "$LED_NET_GPIO")/value"
    if [ -x "$LED_BREATHE_HELPER" ] && command -v lua >/dev/null 2>&1; then
        "$LED_BREATHE_HELPER" "$path" triple &
        echo $! > "$LED_NET_BLINK_PID_FILE"
        return
    fi

    (
        while true; do
            i=0
            while [ "$i" -lt 3 ]; do
                led_raw_set "$LED_NET_GPIO" 1
                sleep_ms 120
                led_raw_set "$LED_NET_GPIO" 0
                sleep_ms 120
                i=$((i + 1))
            done
            sleep_ms 800
        done
    ) &
    echo $! > "$LED_NET_BLINK_PID_FILE"
}

led_net_set_state() {  # on|off|blink|whitelist
    want="$1"
    have=$(cat "$LED_NET_STATE_FILE" 2>/dev/null)
    if [ "$want" = "$have" ]; then
        LED_NET_CURRENT="$want"
        # Если фоновый хелпер анимации умер, перезапускаем его, а не оставляем LED погасшим.
        if [ "$want" = "blink" ] || [ "$want" = "whitelist" ]; then
            pid=$(cat "$LED_NET_BLINK_PID_FILE" 2>/dev/null)
            if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
                led_net_blink_stop
                if [ "$want" = "whitelist" ]; then
                    led_net_triple_start
                else
                    led_net_blink_start
                fi
            fi
        fi
        return
    fi

    case "$want" in
        on)        led_net_blink_stop; led_raw_set "$LED_NET_GPIO" 1 ;;
        off)       led_net_blink_stop; led_raw_set "$LED_NET_GPIO" 0 ;;
        blink)     led_net_blink_stop; led_net_blink_start ;;
        whitelist) led_net_blink_stop; led_net_triple_start ;;
    esac
    echo "$want" > "$LED_NET_STATE_FILE"
    LED_NET_CURRENT="$want"
    log "LED сети: ${have:-unknown} -> $want"
}

# ---------- Heartbeat ----------
led_heartbeat_start() {
    path="$(gpio_sysfs_path "$LED_HEARTBEAT_GPIO")/value"
    if [ -x "$LED_BREATHE_HELPER" ] && command -v lua >/dev/null 2>&1; then
        "$LED_BREATHE_HELPER" "$path" heartbeat &
        echo $! > "$LED_HEARTBEAT_PID_FILE"
        return
    fi

    (
        while true; do
            led_raw_set "$LED_HEARTBEAT_GPIO" 1
            sleep_ms 100
            led_raw_set "$LED_HEARTBEAT_GPIO" 0
            sleep_ms 100
            led_raw_set "$LED_HEARTBEAT_GPIO" 1
            sleep_ms 100
            led_raw_set "$LED_HEARTBEAT_GPIO" 0
            sleep_ms 700
        done
    ) &
    echo $! > "$LED_HEARTBEAT_PID_FILE"
}

led_heartbeat_stop() {
    if [ -f "$LED_HEARTBEAT_PID_FILE" ]; then
        kill "$(cat "$LED_HEARTBEAT_PID_FILE")" 2>/dev/null
        rm -f "$LED_HEARTBEAT_PID_FILE"
    fi
}

led_all_init() {
    led_export "$LED_NET_GPIO" || return 1
    if [ "$LED_FAULT_ENABLED" -eq 1 ]; then
        led_export "$LED_FAULT_GPIO" || return 1
    fi
    led_export "$LED_HEARTBEAT_GPIO" || return 1

    led_raw_set "$LED_NET_GPIO" 0
    led_fault_set 0
    echo "off" > "$LED_NET_STATE_FILE"
    LED_NET_CURRENT="off"

    led_heartbeat_stop
    led_heartbeat_start
    return 0
}

# ---------- Файл статуса для LuCI ----------
write_status() {
    tmp="${STATUS_FILE}.tmp.$$"
    {
        echo "UPDATED=$(date +%s 2>/dev/null || echo 0)"
        echo "CPU_TEMP=${cpu_c:-0}"
        echo "CPU_FILTERED=${cpu_filt:-0}"
        echo "DUTY=${last_duty:-0}"
        echo "FAN_FAIL_COUNT=${fan_fail_count:-0}"
        echo "FAN_FAULT=${fan_fault_flag:-0}"
        echo "TACH_ENABLED=${TACH_ENABLED:-0}"
        echo "MODEM_PRESENT=${modem_present:-0}"
        echo "MODEM_TEMP=${modem_c:-0}"
        echo "MODEM_TEMP_VALID=${modem_temp_valid:-0}"
        echo "NET_UP=${net_up:-0}"
        echo "NET_MODE=${net_mode:-offline}"
        echo "LED_NET_STATE=${LED_NET_CURRENT:-off}"
    } > "$tmp" 2>/dev/null && mv "$tmp" "$STATUS_FILE"
}

# ---------- Завершение ----------
cleanup() {
    button_stop
    led_net_blink_stop
    led_heartbeat_stop
    net_probe_stop
    led_raw_set "$LED_NET_GPIO" 0
    led_fault_set 0
    led_raw_set "$LED_HEARTBEAT_GPIO" 0
    echo 0 > "$PWM_PATH/duty_cycle" 2>/dev/null
    echo 0 > "$PWM_PATH/enable" 2>/dev/null
    release_lock
}

# ---------- Основной цикл ----------
load_config
acquire_lock
trap 'cleanup; exit 0' TERM INT
trap 'release_lock' EXIT

PWM_PATH="$PWM_CHIP/pwm$PWM_CH"

if ! pwm_init; then
    release_lock
    exit 1
fi
if ! gpio_detect_base; then
    release_lock
    exit 1
fi
if ! led_all_init; then
    release_lock
    exit 1
fi
if ! button_export; then
    release_lock
    exit 1
fi
button_start || true
tach_init

last_duty=-1
iter=0
fan_fail_count=0
fan_fault_flag=0
cpu_filt=""
modem_present=0
modem_c=0
modem_temp_valid=0
net_up=0
net_mode="offline"
net_candidate=""
net_candidate_count=0
net_probe_due=1
modem_label="n/a"
last_modem_err=""

while true; do
    if modem_is_present; then
        modem_present=1

        # Температура модема: второй AT-порт, опрос не каждый цикл. При ошибке
        # оставляем последнее удачное значение; пока удачного чтения не было,
        # modem_temp_valid=0 и модем в расчёт оборотов не подмешивается.
        if [ "$MODEM_TEMP_ENABLED" -eq 1 ] && [ $(( iter % MODEM_TEMP_EVERY )) -eq 0 ]; then
            if modem_temp_now=$(get_modem_temp); then
                modem_c=$modem_temp_now
                modem_temp_valid=1
                modem_label="${modem_c}C"
                last_modem_err=""
            else
                if [ "$last_modem_err" != "temp" ]; then
                    log "не удалось прочитать температуру модема (порт $MODEM_AT_PORT)"
                    last_modem_err="temp"
                fi
                [ "$modem_temp_valid" -eq 1 ] || modem_label="n/a"
            fi
        fi

        # Сетевая проба идёт в фоне (каждые NET_CHECK_EVERY циклов): здесь только
        # забираем её результат, чтобы HTTPS-запросы не тормозили вентилятор.
        probe_mode=""
        if [ -f "$NET_PROBE_RESULT_FILE" ]; then
            probe_mode=$(cat "$NET_PROBE_RESULT_FILE" 2>/dev/null)
            rm -f "$NET_PROBE_RESULT_FILE"
        fi
        if [ -n "$probe_mode" ]; then
            # Дебаунс режима сети: одна неудачная проверка не должна дёргать LED.
            if [ "$probe_mode" = "$net_mode" ]; then
                net_candidate=""
                net_candidate_count=0
            else
                if [ "$probe_mode" = "$net_candidate" ]; then
                    net_candidate_count=$((net_candidate_count + 1))
                else
                    net_candidate="$probe_mode"
                    net_candidate_count=1
                fi
                limit="$INTERNET_OK_LIMIT"
                [ "$probe_mode" = "online" ] || limit="$INTERNET_FAIL_LIMIT"
                if [ "$net_candidate_count" -ge "$limit" ]; then
                    log "сеть: ${net_mode} -> ${probe_mode}"
                    net_mode="$probe_mode"
                    net_candidate=""
                    net_candidate_count=0
                fi
            fi
        fi

        # Запускаем очередную пробу, если пришло время и предыдущая уже завершилась.
        if [ "$net_probe_due" -eq 1 ] || [ $(( iter % NET_CHECK_EVERY )) -eq 0 ]; then
            if ! net_probe_running; then
                net_probe_start
                net_probe_due=0
            fi
        fi

        case "$net_mode" in
            online)    led_net_set_state on ;;
            whitelist) led_net_set_state whitelist ;;
            *)         led_net_set_state blink ;;
        esac
    else
        modem_present=0
        net_probe_due=1
        rm -f "$NET_PROBE_RESULT_FILE"
        modem_c=0
        modem_temp_valid=0
        modem_label="n/a"
        net_mode="offline"
        net_candidate=""
        net_candidate_count=0
        led_net_set_state off
    fi

    if [ "$net_mode" = "offline" ]; then
        net_up=0
    else
        net_up=1
    fi

    # --- температура CPU, сглаживание и расчёт оборотов ---
    cpu_c=$(get_cpu_temp)
    if [ -z "$cpu_filt" ]; then
        cpu_filt=$cpu_c
    else
        cpu_filt=$(( (cpu_filt * (TEMP_FILTER - 1) + cpu_c) / TEMP_FILTER ))
    fi

    duty_cpu=$(duty_from_temp "$cpu_filt" "$CPU_TMIN" "$CPU_TMAX")
    duty=$duty_cpu
    if [ "$MODEM_TEMP_ENABLED" -eq 1 ] && [ "$modem_present" -eq 1 ] && [ "$modem_temp_valid" -eq 1 ]; then
        duty_modem=$(duty_from_temp "$modem_c" "$MODEM_TMIN" "$MODEM_TMAX")
        [ "$duty_modem" -gt "$duty" ] && duty=$duty_modem
    fi

    diff=$(( duty - last_duty ))
    [ "$diff" -lt 0 ] && diff=$(( -diff ))

    if [ "$diff" -ge "$HYST" ] || [ "$last_duty" -eq -1 ]; then
        if set_pwm_duty "$duty"; then
            log "CPU=${cpu_c}C (filtered=${cpu_filt}C) modem=${modem_label} present=${modem_present} -> duty=${duty}%"
            last_duty=$duty
        fi
    fi

    iter=$((iter + 1))

    # --- watchdog тахометра ---
    if [ "$duty" -gt 0 ] && [ "$TACH_ENABLED" -eq 1 ] && [ $(( iter % TACH_CHECK_EVERY )) -eq 0 ]; then
        if tach_check_spinning; then
            if [ "$fan_fail_count" -ge "$TACH_FAIL_LIMIT" ]; then
                log "тахометр снова видит вращение вентилятора"
            fi
            fan_fail_count=0
            fan_fault_flag=0
            led_fault_set 0
        else
            fan_fail_count=$((fan_fail_count + 1))
            log "тахометр не видит вращения (${fan_fail_count}/${TACH_FAIL_LIMIT}), duty=${duty}%"
            if [ "$fan_fail_count" -ge "$TACH_FAIL_LIMIT" ]; then
                if [ "$fan_fault_flag" -eq 0 ]; then
                    log_err "ВНИМАНИЕ: вентилятор не крутится при duty=${duty}% — возможен отказ вентилятора"
                    fan_fault_flag=1
                fi
                led_fault_set 1
                if [ "$FAN_RESTART_ON_FAULT" -eq 1 ] && [ "$fan_fail_count" -eq "$TACH_FAIL_LIMIT" ]; then
                    echo 0 > "$STATE_FILE"
                    set_pwm_duty "$duty"
                fi
            fi
        fi
    elif [ "$duty" -eq 0 ]; then
        fan_fail_count=0
        fan_fault_flag=0
        led_fault_set 0
    fi

    write_status
    sleep "$INTERVAL"
done
