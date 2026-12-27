#!/bin/sh
# expand-rootfs.sh — расширение корневого раздела OpenWrt (ext4) на Raspberry Pi 4.
#
# Использование:
#   sh expand-rootfs.sh [размер_МБ]     (по умолчанию 1024 — 1 ГиБ)
#
# Что делает:
#   1. Находит корневой раздел по /proc/self/mountinfo.
#   2. Проверяет, что корень — ext4 и после раздела нет других разделов.
#   3. Сохраняет резервную копию таблицы разделов в /etc/router/.
#   4. Увеличивает раздел, не меняя его начало (sfdisk --no-reread).
#   5. Пытается обновить таблицу в ядре (partx -u) и сразу выполнить
#      resize2fs online. Если ядро не приняло новый размер — создаёт
#      одноразовый boot-скрипт и просит перезагрузку (код возврата 2).
#
# Коды возврата: 0 — готово/уже расширено, 2 — нужна перезагрузка, 1 — ошибка.
#
# Требуются пакеты: sfdisk, resize2fs, partx-utils.
# Работает только с ext4 factory-образом OpenWrt (не squashfs).

TARGET_MB="${1:-1024}"
PENDING_FILE="/etc/router/expand-rootfs.pending"
BACKUP_FILE="/etc/router/partition-table.backup"
BOOT_INIT="/etc/init.d/router-expand"
TAG="expand-rootfs"

log() { logger -t "$TAG" "$*" 2>/dev/null; echo "[$TAG] $*"; }
log_err() { logger -t "$TAG" -p daemon.err "$*" 2>/dev/null; echo "[$TAG] ОШИБКА: $*" >&2; }

case "$TARGET_MB" in
	''|*[!0-9]*) log_err "размер '$TARGET_MB' не является числом МБ"; exit 1 ;;
esac
[ "$TARGET_MB" -lt 128 ] && { log_err "слишком маленький размер: ${TARGET_MB} МБ"; exit 1; }

for cmd in sfdisk resize2fs awk; do
	command -v "$cmd" >/dev/null 2>&1 || {
		log_err "не найдена команда $cmd (установите sfdisk resize2fs)"
		exit 1
	}
done

[ -f /proc/self/mountinfo ] || { log_err "/proc/self/mountinfo недоступен"; exit 1; }

root_fs=$(awk '$5 == "/" {print $9; exit}' /proc/self/mountinfo 2>/dev/null)
# В mountinfo после " - " идут fstype, source, super options. Проще взять из /proc/mounts.
root_fs=$(awk '$2 == "/" {print $3; exit}' /proc/mounts 2>/dev/null)
if [ "$root_fs" != "ext4" ]; then
	log_err "корневая ФС '$root_fs', а не ext4. Используйте ext4 factory-образ OpenWrt."
	exit 1
fi

mm=$(awk '$5 == "/" {print $3; exit}' /proc/self/mountinfo 2>/dev/null)
root_name=""
if [ -n "$mm" ]; then
	for blk in /sys/class/block/*; do
		[ -f "$blk/partition" ] || continue
		if [ "$(cat "$blk/dev" 2>/dev/null)" = "$mm" ]; then
			root_name=$(basename "$blk")
			break
		fi
	done
fi

if [ -z "$root_name" ] && [ -L /dev/root ]; then
	target=$(readlink -f /dev/root 2>/dev/null)
	[ -n "$target" ] && root_name=$(basename "$target")
fi

if [ -z "$root_name" ] || [ ! -d "/sys/class/block/$root_name" ]; then
	log_err "не удалось определить корневой блочный раздел (mm=$mm)"
	exit 1
fi

part_sys="/sys/class/block/$root_name"
[ -f "$part_sys/partition" ] || { log_err "$root_name не является разделом"; exit 1; }

partnum=$(cat "$part_sys/partition")
start=$(cat "$part_sys/start")
cur_size=$(cat "$part_sys/size")

disk_name=$(basename "$(readlink -f "$part_sys/..")")
disk_dev="/dev/$disk_name"
root_dev="/dev/$root_name"

[ -b "$disk_dev" ] || { log_err "не найден диск $disk_dev"; exit 1; }
[ -b "$root_dev" ] || root_dev="/dev/root"

disk_size=$(cat "/sys/class/block/$disk_name/size" 2>/dev/null)
case "$disk_size" in ''|*[!0-9]*) log_err "не удалось прочитать размер $disk_name"; exit 1 ;; esac

# 1 ГиБ = 2 097 152 сектора по 512 байт.
target_sectors=$(( TARGET_MB * 2048 ))
max_end=$(( disk_size - 2048 ))          # оставляем 1 МиБ в конце диска
target_end=$(( start + target_sectors - 1 ))
if [ "$target_end" -gt "$max_end" ]; then
	target_end=$max_end
fi
new_size=$(( target_end - start + 1 ))

if [ "$new_size" -le "$cur_size" ]; then
	log "раздел $root_dev уже имеет размер $(( cur_size / 2048 )) МБ — расширение не требуется"
	exit 0
fi

if [ "$new_size" -lt "$target_sectors" ]; then
	log "на диске недостаточно места для ${TARGET_MB} МБ — будет установлен максимально возможный размер $(( new_size / 2048 )) МБ"
fi

# Проверяем, что за корневым разделом нет других разделов (иначе рост их перекроет).
for blk in /sys/class/block/${disk_name}*; do
	[ -f "$blk/partition" ] || continue
	[ "$(basename "$blk")" = "$root_name" ] && continue
	pstart=$(cat "$blk/start" 2>/dev/null)
	case "$pstart" in ''|*[!0-9]*) continue ;; esac
	if [ "$pstart" -ge "$start" ] && [ "$pstart" -lt "$target_end" ]; then
		log_err "после $root_dev есть раздел $(basename "$blk") (start=$pstart) — расширение перекроет его. Удалите/переместите его вручную."
		exit 1
	fi
done

log "корень: $root_dev (раздел $partnum диска $disk_dev), сейчас $(( cur_size / 2048 )) МБ, цель $(( new_size / 2048 )) МБ"

command -v sfdisk >/dev/null 2>&1 || { log_err "sfdisk не установлен"; exit 1; }

mkdir -p /etc/router
if ! sfdisk -d "$disk_dev" > "$BACKUP_FILE" 2>/dev/null; then
	log_err "не удалось сохранить таблицу разделов в $BACKUP_FILE"
	exit 1
fi
log "резервная копия таблицы разделов: $BACKUP_FILE"

new_table="/tmp/expand-rootfs.table.$$"
awk -v dev="$root_dev" -v newsz="$new_size" '
	{
		line = $0
		if (substr(line, 1, length(dev)) == dev) {
			nextch = substr(line, length(dev) + 1, 1)
			if (nextch !~ /[0-9]/) {
				sub(/size= *[0-9]+/, "size=" newsz, line)
			}
		}
		print line
	}
' "$BACKUP_FILE" > "$new_table" || { log_err "не удалось подготовить новую таблицу"; rm -f "$new_table"; exit 1; }

if ! grep -q "size=$new_size" "$new_table"; then
	log_err "в новой таблице не найдена строка раздела $root_dev с новым размером"
	rm -f "$new_table"
	exit 1
fi

if ! sfdisk --no-reread --force "$disk_dev" < "$new_table"; then
	log_err "sfdisk не смог записать таблицу разделов"
	rm -f "$new_table"
	exit 1
fi
rm -f "$new_table"
sync
sleep 1

# Пытаемся сообщить ядру новый размер раздела (BLKPG ioctl).
if command -v partx >/dev/null 2>&1; then
	partx -u -n "$partnum" "$disk_dev" >/dev/null 2>&1 || \
	partx -u "$disk_dev" >/dev/null 2>&1 || true
fi
sleep 1

now_size=$(cat "$part_sys/size" 2>/dev/null)
if [ "$now_size" = "$new_size" ]; then
	log "ядро приняло новый размер раздела, выполняем resize2fs $root_dev"
	if resize2fs "$root_dev"; then
		rm -f "$PENDING_FILE"
		log "готово: корневая ФС расширена до $(( new_size / 2048 )) МБ"
		exit 0
	fi
	log_err "resize2fs завершился с ошибкой — попробуем после перезагрузки"
fi

# Ядро не обновило размер на лету — ставим одноразовый boot-скрипт.
cat > "$PENDING_FILE" <<EOF
ROOT_DEV="$root_dev"
TARGET_MB="$TARGET_MB"
EOF

cat > "$BOOT_INIT" <<'EOF'
#!/bin/sh /etc/rc.common
# Одноразовое расширение корневой ФС после перезагрузки (создано expand-rootfs.sh)
START=15

boot() {
	[ -f /etc/router/expand-rootfs.pending ] || return 0
	. /etc/router/expand-rootfs.pending
	[ -b "$ROOT_DEV" ] || { logger -t expand-rootfs -p daemon.err "не найден $ROOT_DEV"; return 1; }
	if resize2fs "$ROOT_DEV"; then
		logger -t expand-rootfs "корневая ФС расширена после перезагрузки ($ROOT_DEV)"
		rm -f /etc/router/expand-rootfs.pending
		/etc/init.d/router-expand disable 2>/dev/null
	else
		logger -t expand-rootfs -p daemon.err "resize2fs $ROOT_DEV не выполнен"
	fi
}
EOF
chmod 755 "$BOOT_INIT"
"$BOOT_INIT" enable 2>/dev/null || true

log "таблица разделов изменена; resize2fs выполнится автоматически после перезагрузки"
exit 2
