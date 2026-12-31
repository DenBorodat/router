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

# ---------- Чтение/запись полей суперблока и resize inode --------------------
# Ядро при онлайн-расширении (reserve_backup_gdb) требует, чтобы в DIND-блоке
# resize inode (inode 7) слоты (gdb_count + i) содержали номера зарезервированных
# GDT-блоков sb_blk + 1 + gdb_count + i. В некоторых образах часть слотов
# обнулена — тогда resize2fs падает с EINVAL ("While trying to add group #1"),
# а ядро пишет "reserved block N not at offset M". Чиним только несовпадающие слоты.

rd_uint() {  # rd_uint <file> <offset> <size: 2|4> -> десятичное значение (LE)
	if command -v hexdump >/dev/null 2>&1; then
		hexdump -v -s "$2" -n "$3" -e "1/$3 \"%u\"" "$1" 2>/dev/null | tr -d ' \n'
	else
		od -A n -t "u$3" -j "$2" -N "$3" "$1" 2>/dev/null | tr -d ' \n'
	fi
}

wr_uint32() {  # wr_uint32 <file> <offset> <value> -> 4 байта little-endian
	v="$3"
	printf "\\$(printf '%03o' $(( v        & 255 )))\\$(printf '%03o' $(( (v >> 8)  & 255 )))\\$(printf '%03o' $(( (v >> 16) & 255 )))\\$(printf '%03o' $(( (v >> 24) & 255 )))" | \
		dd of="$1" bs=1 seek="$2" conv=notrunc 2>/dev/null
}

repair_resize_inode() {  # repair_resize_inode <root_dev>
	_dev="$1"
	_sb=1024   # суперблок всегда со смещения 1024 от начала ФС

	_compat=$(rd_uint "$_dev" $(( _sb + 0x5C )) 4)
	_incompat=$(rd_uint "$_dev" $(( _sb + 0x60 )) 4)
	case "$_compat" in ''|*[!0-9]*) return 0 ;; esac
	case "$_incompat" in ''|*[!0-9]*) return 0 ;; esac

	# Нужен compat-флаг RESIZE_INODE (0x10); с meta_bg (0x10 в incompat) resize inode не используется.
	[ $(( _compat & 0x10 )) -ne 0 ] || return 0
	[ $(( _incompat & 0x10 )) -ne 0 ] && return 0

	_log_bsz=$(rd_uint "$_dev" $(( _sb + 0x18 )) 4)
	_blocks_count=$(rd_uint "$_dev" $(( _sb + 0x04 )) 4)
	_first_data=$(rd_uint "$_dev" $(( _sb + 0x14 )) 4)
	_bpg=$(rd_uint "$_dev" $(( _sb + 0x20 )) 4)
	_inode_size=$(rd_uint "$_dev" $(( _sb + 0x58 )) 2)
	_reserved_gdb=$(rd_uint "$_dev" $(( _sb + 0xCE )) 2)
	_desc_size=$(rd_uint "$_dev" $(( _sb + 0xFE )) 2)

	case "$_log_bsz$_blocks_count$_first_data$_bpg$_inode_size$_reserved_gdb$_desc_size" in
		''|*[!0-9]*)
			log_err "не удалось прочитать суперблок $_dev — resize inode не проверялся"
			return 1
			;;
	esac
	[ "$_reserved_gdb" -gt 0 ] || return 0
	[ "$_log_bsz" -le 6 ] || { log_err "неожиданный размер блока (log_block_size=$_log_bsz)"; return 1; }
	[ "$_bpg" -gt 0 ] || return 0
	[ "$_inode_size" -ge 128 ] || return 0

	_blocksize=$(( 1024 << _log_bsz ))
	# 64bit-ФС хранит размер дескриптора в s_desc_size, иначе 32 байта.
	if [ $(( _incompat & 0x80 )) -ne 0 ] && [ "$_desc_size" -ge 64 ]; then
		:
	else
		_desc_size=32
	fi
	_groups=$(( (_blocks_count + _bpg - 1) / _bpg ))
	[ "$_groups" -ge 1 ] || _groups=1
	_dpb=$(( _blocksize / _desc_size ))
	_gdb_count=$(( (_groups + _dpb - 1) / _dpb ))
	[ "$_gdb_count" -ge 1 ] || _gdb_count=1
	_apb=$(( _blocksize / 4 ))

	# Таблица дескрипторов группы 0 лежит сразу после суперблока.
	_gdt_off=$(( (_first_data + 1) * _blocksize ))
	_itable=$(rd_uint "$_dev" $(( _gdt_off + 0x8 )) 4)
	case "$_itable" in ''|*[!0-9]*) log_err "не удалось прочитать inode table"; return 1 ;; esac

	# resize inode — номер 7 (индекс 6); i_block[13] (DIND) по смещению 0x28 + 13*4 = 0x5C.
	_inode_off=$(( _itable * _blocksize + 6 * _inode_size ))
	_dind=$(rd_uint "$_dev" $(( _inode_off + 0x5C )) 4)
	case "$_dind" in ''|*[!0-9]*) return 1 ;; esac
	[ "$_dind" -gt 0 ] || return 0
	_dind_off=$(( _dind * _blocksize ))

	_fixed=0
	_i=0
	while [ "$_i" -lt "$_reserved_gdb" ]; do
		_slot=$(( (_gdb_count + _i) % _apb ))
		_expect=$(( _first_data + 1 + _gdb_count + _i ))
		_cur=$(rd_uint "$_dev" $(( _dind_off + _slot * 4 )) 4)
		case "$_cur" in ''|*[!0-9]*) _cur=-1 ;; esac
		if [ "$_cur" -ne "$_expect" ]; then
			if wr_uint32 "$_dev" $(( _dind_off + _slot * 4 )) "$_expect"; then
				_fixed=$(( _fixed + 1 ))
			else
				log_err "не удалось записать слот $_slot DIND-блока $_dind"
				return 1
			fi
		fi
		_i=$(( _i + 1 ))
	done
	if [ "$_fixed" -gt 0 ]; then
		sync
		[ -w /proc/sys/vm/drop_caches ] && echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
		log "resize inode: исправлено слотов DIND — $_fixed (блок $_dind)"
	fi
	return 0
}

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

# Тип корневой ФС берём из /proc/mounts (в mountinfo поля сложнее).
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

# Текущий размер ФС (в МБ). Раздел мог быть уже увеличен (например, прошлый
# запуск дошёл до sfdisk, а resize2fs не выполнился), а ФС при этом остаться прежней.
fs_kb=$(df -Pk / 2>/dev/null | awk 'NR == 2 { print $2 }')
case "$fs_kb" in ''|*[!0-9]*) fs_kb=0 ;; esac
fs_mb=$(( fs_kb / 1024 ))

need_table=1
# df у ext4 не учитывает метаданные (inode table, битмапы и т.п.) — допускаем ~5% запаса.
fs_ok_mb=$(( TARGET_MB * 95 / 100 ))
if [ "$new_size" -le "$cur_size" ]; then
	if [ "$fs_mb" -ge "$fs_ok_mb" ]; then
		log "раздел $root_dev и ФС уже имеют размер ${fs_mb} МБ (цель ${TARGET_MB} МБ) — расширение не требуется"
		exit 0
	fi
	log "раздел $root_dev уже $(( cur_size / 2048 )) МБ, но ФС — ${fs_mb} МБ: расширяем ФС без изменения таблицы разделов"
	need_table=0
fi

if [ "$need_table" -eq 1 ]; then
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
fi

# Чиним resize inode (зарезервированные GDT-блоки): при повреждённых слотах DIND
# ядро отказывает в онлайн-расширении с EINVAL (reserve_backup_gdb).
repair_resize_inode "$root_dev"

now_size=$(cat "$part_sys/size" 2>/dev/null)
case "$now_size" in ''|*[!0-9]*) now_size=0 ;; esac
if [ "$now_size" -ge "$new_size" ]; then
	log "раздел $root_dev: $(( now_size / 2048 )) МБ (ФС сейчас ${fs_mb} МБ), выполняем resize2fs $root_dev"
	if resize2fs "$root_dev"; then
		rm -f "$PENDING_FILE"
		if [ -f "$BOOT_INIT" ]; then
			"$BOOT_INIT" disable 2>/dev/null || true
			rm -f "$BOOT_INIT"
		fi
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
