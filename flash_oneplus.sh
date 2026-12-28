#!/usr/bin/env bash
# ==============================================================================
# OnePlus Qualcomm Fastboot Flasher (Linux Bash)
# 通用一加高通机型 Fastboot / Fastbootd 线刷脚本
# ==============================================================================

set -euo pipefail

readonly SCRIPT_NAME="$(basename "$0")"

# ------------------------------ 颜色与日志 ------------------------------------
if [[ -t 1 ]]; then
	C_RESET=$'\033[0m' C_BOLD=$'\033[1m' C_RED=$'\033[31m' C_GREEN=$'\033[32m'
	C_YELLOW=$'\033[33m' C_BLUE=$'\033[34m' C_CYAN=$'\033[36m' C_DIM=$'\033[2m'
else
	C_RESET="" C_BOLD="" C_RED="" C_GREEN="" C_YELLOW="" C_BLUE="" C_CYAN="" C_DIM=""
fi

LOG_FILE=""
FLASHING_STARTED=0

log_raw() {
	printf '%s\n' "$1"
	[[ -n "$LOG_FILE" ]] && printf '%s\n' "$1" | sed -E 's/\x1B\[[0-9;]*[mK]//g' >>"$LOG_FILE" || true
}
log_info() { log_raw "${C_BLUE}[INFO]${C_RESET} $*"; }
log_ok() { log_raw "${C_GREEN}[ OK ]${C_RESET} $*"; }
log_warn() { log_raw "${C_YELLOW}[WARN]${C_RESET} $*"; }
log_err() { log_raw "${C_RED}[ERR ]${C_RESET} $*" >&2; }
log_step() {
	log_raw ""
	log_raw "${C_BOLD}${C_CYAN}==> $*${C_RESET}"
}

trap 'echo ""; if (( FLASHING_STARTED )); then
    log_err "刷机过程被中断！请勿立即重启或断电，保持当前界面排查后重新刷入。"
else
    log_warn "用户已取消操作，未对设备执行写入。"
fi; exit 130' INT TERM

# ------------------------------ 默认配置 --------------------------------------
IMAGE_DIR=""
SLOT_MODE="all" # 默认双槽位同时刷写 (all | current | a | b | other)
WIPE_DATA=1     # 默认全新线刷 (fastboot -w)
WIPE_EXPLICIT=0
DISABLE_AVB=0
DRY_RUN=0
AUTO_YES=0
NO_REBOOT=0
REBUILD_SUPER=1
BOOT_FIRST=0
BOOTLOADER_FW=0
WAIT_TIMEOUT=60
DEVICE_SERIAL=""
FASTBOOT_BIN=""
SKIP_LIST_RAW=""
ONLY_LIST_RAW=""

# 运行时设备状态与单次解析缓存
CURRENT_SLOT=""
TARGET_SLOT=""
OTHER_SLOT=""
LOGICAL_SLOT=""
DUAL_LOGICAL=0 # 当 super 容量足够容纳双槽逻辑镜像时自动开启
DEVICE_PRODUCT=""
DEVICE_UNLOCKED=""
IS_USERSPACE="no"
SNAP_STATUS=""
SUPER_SIZE_BYTES=0
SLOT_ACTIVATED=0

# ------------------------------ 分区有序表与集合 ------------------------------
readonly -a BOOT_AVB_ORDER=(
	boot init_boot vendor_boot vendor_kernel_boot dtbo recovery
	vbmeta vbmeta_system vbmeta_vendor vbmeta_product vbmeta_odm vbmeta_system_ext
)

readonly -a FIRMWARE_ORDER=(
	xbl xbl_config xbl_ramdump abl aop aop_config tz hyp devcfg keymaster
	uefi uefisecapp shrm cpucp cpucp_dtb qupfw imagefv featenabler
	pdp pdp_cdb pvmfw soccp_dcd soccp_debug spuservice storsec cmnlib cmnlib64
	multiimgoem multiimgqti oplus_sec oplusstanvbk engineering_cdt vm-bootsys
	bluetooth dsp splash core_nhlos logfs toolsfv qweslicstore rtice
)

# 需在 Bootloader 模式下刷写的固件分区
readonly -a BL_ONLY_FW_ORDER=(
	modem
)

readonly -a LOGICAL_ORDER=(
	system system_ext system_dlkm product vendor vendor_dlkm odm odm_dlkm
	my_manifest my_product my_stock my_region my_carrier my_heytap
	my_bigball my_engineering my_company my_preload my_version my_custom
)

readonly -a PROTECTED_DENYLIST=(
	persist modemst1 modemst2 fsg fsc
	oplusreserve1 oplusreserve2 oplusreserve3 oplusreserve4 oplusreserve5
	userdata metadata cache misc frp ssd keystore super_empty
)

declare -a BOOT_PARTS=() FW_PARTS=() BL_FW_PARTS=() LOGICAL_PARTS=() EXTRA_FW_PARTS=() SKIPPED_PARTS=()
declare -a DEFERRED_BL_TARGETS=() # Bootloader 阶段补刷队列 ("part|target")
declare -A IMG_FILES=() IMG_SIZES=() SKIP_MAP=() ONLY_MAP=() DENY_SET=()
declare -A SLOTTED_PARTS=() SINGLE_PARTS=() LOGICAL_EXISTING=()
HAS_RAW_SUPER_IMG=0
TOTAL_LOGICAL_BYTES=0

for _p in "${PROTECTED_DENYLIST[@]}"; do DENY_SET["$_p"]=1; done
unset _p

# ------------------------------ 帮助信息 --------------------------------------
usage() {
	cat <<EOF
${C_BOLD}OnePlus Qualcomm Fastboot Flasher${C_RESET}
通用一加高通机型 Fastboot / Fastbootd 线刷脚本（Linux Bash）

${C_BOLD}用法:${C_RESET}
  ./${SCRIPT_NAME} [选项] [镜像目录]

${C_BOLD}选项:${C_RESET}
  -s, --slot <模式>      槽位策略（默认: all）
                           all     : 双槽位同时刷写（默认）
                           current : 仅刷入当前活动槽位
                           a | b   : 仅刷入指定槽位并设为活动槽
                           other   : 仅刷入当前非活动槽并切换至该槽
      --keep-data        保留用户数据（跳过末尾的 fastboot -w）
      --wipe             强制执行 fastboot -w 清除数据（配合 --only 时可用）
      --disable-avb      刷入 vbmeta* 时附加 --disable-verity --disable-verification
      --dry-run          预演模式：仅打印计划与命令，不写入设备（无需连接设备）
      --no-super-rebuild 跳过 fastbootd 中的 -cow 清理与逻辑分区重建
      --boot-first       先在 Bootloader 刷入启动/AVB 分区再进 fastbootd
      --bootloader-fw    在 Bootloader 模式刷入底层物理固件
      --skip <分区列表>  跳过指定分区，逗号分隔（例: --skip modem,splash）
      --only <分区列表>  仅刷入指定分区，逗号分隔（默认不重建 super 且不清数据）
      --timeout <秒>     模式切换等待超时时间（默认: 60）
      --serial <序列号>  指定目标设备序列号
      --fastboot <路径>  指定 fastboot 可执行文件路径
      --log <日志文件>   将完整输出保存到文件
      --no-reboot        刷完停留在当前模式，不自动重启
  -y, --yes              跳过所有交互确认提示
  -h, --help             显示帮助信息

${C_BOLD}示例:${C_RESET}
  ./${SCRIPT_NAME} --dry-run ./ROMs/固件目录
  ./${SCRIPT_NAME} ./ROMs/固件目录
  ./${SCRIPT_NAME} --slot current --keep-data --disable-avb ./ROMs/固件目录
  ./${SCRIPT_NAME} --only boot,init_boot ./ROMs/固件目录
EOF
}

# ------------------------------ 工具函数 --------------------------------------
is_vbmeta_part() { [[ "$1" == vbmeta || "$1" == vbmeta_* ]]; }
is_logical_name() { [[ "$1" == my_* || "$1" == *_dlkm ]]; }

human_size() {
	awk -v b="${1:-0}" 'BEGIN {
        split("B KiB MiB GiB TiB", u, " ")
        i = 1; while (b >= 1024 && i < 5) { b /= 1024; i++ }
        printf (i == 1 ? "%d%s" : "%.1f%s"), b, u[i]
    }'
}

format_cmd() {
	local out="" arg
	for arg in "$@"; do
		[[ "$arg" == *[[:space:]]* ]] && out+="\"$arg\" " || out+="$arg "
	done
	printf '%s' "${out% }"
}

find_fastboot() {
	if [[ -n "$FASTBOOT_BIN" ]]; then
		[[ -x "$FASTBOOT_BIN" ]] || {
			log_err "指定的 fastboot 不可执行: $FASTBOOT_BIN"; exit 1
		}
	elif command -v fastboot >/dev/null 2>&1; then
		FASTBOOT_BIN="$(command -v fastboot)"
	else
		local c
		for c in "$HOME/Android/Sdk/platform-tools/fastboot" /usr/local/bin/fastboot /opt/android-sdk/platform-tools/fastboot /usr/bin/fastboot; do
			[[ -x "$c" ]] && {
				FASTBOOT_BIN="$c"; break
			}
		done
	fi

	if [[ -z "$FASTBOOT_BIN" ]]; then
		((DRY_RUN)) && {
			FASTBOOT_BIN="fastboot"
			log_warn "未找到 fastboot，预演模式使用占位命令。"; return 0
		}
		log_err "未找到 fastboot！请安装 platform-tools 或使用 --fastboot 指定路径。"
		exit 1
	fi

	local ver major
	ver="$("$FASTBOOT_BIN" --version 2>&1 | head -n 1 || true)"
	log_info "Fastboot: ${FASTBOOT_BIN} (${ver})"
	major="$(printf '%s\n' "$ver" | sed -nE 's/.*version[[:space:]]+([0-9]+)\..*/\1/p')"
	[[ -n "$major" ]] && ((major < 33)) && log_warn "fastboot 版本较旧 (v${major})，建议升级至 platform-tools >= 34。" || true
}

# 统一 fastboot 执行器：fb_run [--ignore-err] <fastboot args...>
fb_run() {
	local ignore_err=0
	if [[ "${1:-}" == "--ignore-err" ]]; then
		ignore_err=1
		shift
	fi

	local -a cmd=("$FASTBOOT_BIN")
	[[ -n "$DEVICE_SERIAL" ]] && cmd+=(-s "$DEVICE_SERIAL")
	cmd+=("$@")

	local pretty
	pretty="$(format_cmd "${cmd[@]}")"

	if ((DRY_RUN)); then
		log_raw "${C_YELLOW}[DRY-RUN]${C_RESET} ${pretty}$( ((ignore_err)) && printf ' %s(忽略不存在错误)%s' "$C_DIM" "$C_RESET")"
		return 0
	fi

	log_raw "${C_DIM}    \$ ${pretty}${C_RESET}"
	if ((ignore_err)); then
		local out rc=0
		out="$("${cmd[@]}" 2>&1)" || rc=$?
		[[ -n "$LOG_FILE" ]] && printf '%s\n' "$out" >>"$LOG_FILE"
		if ((rc == 0)); then
			log_raw "${C_DIM}      -> 成功${C_RESET}"
		else
			log_raw "${C_DIM}      -> 跳过 (${out//$'\n'/ | })${C_RESET}"
		fi
		return 0
	fi

	if [[ -n "$LOG_FILE" ]]; then
		"${cmd[@]}" 2>&1 | tee -a "$LOG_FILE"
		return "${PIPESTATUS[0]}"
	else
		"${cmd[@]}"
	fi
}

fb_getvar() {
	local -a cmd=("$FASTBOOT_BIN")
	[[ -n "$DEVICE_SERIAL" ]] && cmd+=(-s "$DEVICE_SERIAL")
	cmd+=(getvar "$1")
	"${cmd[@]}" 2>&1 | tr -d '\r' | sed -E 's/^\(bootloader\)[[:space:]]*//' | awk -F':' -v k="$1" '
        $1 == k { sub(/^[^:]*:[[:space:]]*/, ""); gsub(/[[:space:]]+$/, ""); print; exit }
    '
}

# 读取 getvar all 并索引设备状态与分区表
load_device_metadata() {
	((DRY_RUN)) && return 0
	local -a cmd=("$FASTBOOT_BIN")
	[[ -n "$DEVICE_SERIAL" ]] && cmd+=(-s "$DEVICE_SERIAL")
	cmd+=(getvar all)

	local tag key val
	while IFS=$'\t' read -r tag key val; do
		case "$tag" in
		VAR)
			case "$key" in
			current-slot) CURRENT_SLOT="${val#_}" ;;
			product) DEVICE_PRODUCT="$val" ;;
			unlocked) DEVICE_UNLOCKED="$val" ;;
			is-userspace) IS_USERSPACE="$val" ;;
			snapshot-update-status) SNAP_STATUS="$val" ;;
			esac
			;;
		SUPER)
			[[ "$val" =~ ^0[xX][0-9a-fA-F]+$ ]] && SUPER_SIZE_BYTES=$((val)) || true
			;;
		SLOT) SLOTTED_PARTS["$key"]=1 ;;
		SINGLE) SINGLE_PARTS["$key"]=1 ;;
		LOGICAL) LOGICAL_EXISTING["$key"]=1 ;;
		esac
	done < <("${cmd[@]}" 2>&1 | tr -d '\r' | awk '
        {
            sub(/^\(bootloader\)[[:space:]]*/, "")
            sub(/[[:space:]]+$/, "")
            if ($0 == "" || $0 ~ /^all:/ || $0 ~ /^Finished\./) next
            idx = index($0, ":")
            if (idx == 0) next
            k = substr($0, 1, idx - 1)
            v = substr($0, idx + 1)
            sub(/^[[:space:]]+/, "", v)

            if (k == "current-slot" || k == "product" || k == "unlocked" || k == "is-userspace" || k == "snapshot-update-status") {
                printf "VAR\t%s\t%s\n", k, v
            } else if (k == "partition-size" || k == "partition-type") {
                idx2 = index(v, ":")
                if (idx2 == 0) next
                p = substr(v, 1, idx2 - 1)
                pv = substr(v, idx2 + 1)
                sub(/^[[:space:]]+/, "", pv)
                if (k == "partition-size" && p == "super") {
                    printf "SUPER\tsuper\t%s\n", pv
                }
                if (p ~ /_a$/) {
                    sub(/_a$/, "", p)
                    printf "SLOT\t%s\t1\n", p
                } else if (p !~ /_b$/) {
                    printf "SINGLE\t%s\t1\n", p
                }
            } else if (k == "has-slot") {
                idx2 = index(v, ":")
                if (idx2 > 0) {
                    p = substr(v, 1, idx2 - 1)
                    pv = substr(v, idx2 + 1)
                    sub(/^[[:space:]]+/, "", pv)
                    if (pv == "yes") printf "SLOT\t%s\t1\n", p
                }
            } else if (k == "is-logical") {
                idx2 = index(v, ":")
                if (idx2 > 0) {
                    p = substr(v, 1, idx2 - 1)
                    pv = substr(v, idx2 + 1)
                    sub(/^[[:space:]]+/, "", pv)
                    if (pv == "yes") printf "LOGICAL\t%s\t1\n", p
                }
            }
        }
    ')
}

is_slotted_partition() {
	local part="$1"
	((DRY_RUN)) && return 0
	[[ -n "${SLOTTED_PARTS[$part]:-}" ]] && return 0
	[[ -n "${SINGLE_PARTS[$part]:-}" ]] && return 1
	# 若元数据中未列出该分区，直接查询 partition-size:<part>_a 并缓存结果
	if [[ -n "$(fb_getvar "partition-size:${part}_a")" ]]; then
		SLOTTED_PARTS["$part"]=1
		return 0
	fi
	SINGLE_PARTS["$part"]=1
	return 1
}

# ------------------------------ 目录自动发现与镜像分类 ------------------------
resolve_image_dir() {
	if [[ -n "$IMAGE_DIR" ]]; then
		[[ -d "$IMAGE_DIR" ]] || {
			log_err "镜像目录不存在: $IMAGE_DIR"; exit 1
		}
		IMAGE_DIR="$(cd "$IMAGE_DIR" && pwd)"
		return 0
	fi

	shopt -s nullglob
	local -a here=("$PWD"/*.img)
	if ((${#here[@]} > 0)); then
		shopt -u nullglob
		IMAGE_DIR="$PWD"
		log_info "自动选中当前目录: $IMAGE_DIR"
		return 0
	fi

	local -a dirs=() sub
	local d
	for d in "$PWD"/*/ "$PWD"/*/*/; do
		[[ -d "$d" ]] || continue
		sub=("${d}"*.img)
		if ((${#sub[@]} > 0)); then
			dirs+=("${d%/}")
		fi
	done
	shopt -u nullglob

	if ((${#dirs[@]} == 0)); then
		log_err "未发现任何 .img 文件，请指定镜像目录，例: ./${SCRIPT_NAME} ./ROMs/固件目录"
		exit 1
	elif ((${#dirs[@]} == 1)); then
		IMAGE_DIR="${dirs[0]}"
		log_info "自动发现镜像目录: $IMAGE_DIR"
	else
		((AUTO_YES)) || [[ ! -t 0 ]] && {
			log_err "发现多个固件目录，请在命令行中明确指定。"; exit 1
		}
		log_info "发现多个固件目录，请选择："
		local i choice
		for ((i = 0; i < ${#dirs[@]}; i++)); do
			printf '  [%d] %s\n' "$((i + 1))" "${dirs[$i]#"$PWD"/}"
		done
		read -r -p "请输入序号 [1-${#dirs[@]}]: " choice
		[[ "$choice" =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#dirs[@]})) || {
			log_err "无效选择"; exit 1
		}
		IMAGE_DIR="${dirs[$((choice - 1))]}"
	fi
}

parse_csv_to_map() {
	local raw="$1"
	local -n _map_ref="$2"
	[[ -z "$raw" ]] && return 0
	local item
	IFS=',' read -ra _items <<<"$raw"
	for item in "${_items[@]}"; do
		item="${item%.img}"
		item="${item// /}"
		[[ -n "$item" ]] && _map_ref["$item"]=1
	done
}

scan_and_classify_images() {
	shopt -s nullglob
	local -a all_imgs=("$IMAGE_DIR"/*.img)
	shopt -u nullglob
	((${#all_imgs[@]} > 0)) || {
		log_err "目录中无 .img 文件: $IMAGE_DIR"; exit 1
	}

	parse_csv_to_map "$SKIP_LIST_RAW" SKIP_MAP
	parse_csv_to_map "$ONLY_LIST_RAW" ONLY_MAP

	local f base
	for f in "${all_imgs[@]}"; do
		base="$(basename "$f" .img)"
		IMG_FILES["$base"]="$f"
		IMG_SIZES["$base"]="$(stat -c '%s' "$f" 2>/dev/null || wc -c <"$f")"
	done

	local item
	for item in "${!ONLY_MAP[@]}"; do
		[[ -n "${IMG_FILES[$item]:-}" ]] || {
			log_err "--only 指定的镜像不存在: ${item}.img"; exit 1
		}
	done

	should_include() {
		local p="$1"
		if [[ -n "${SKIP_MAP[$p]:-}" ]]; then
			SKIPPED_PARTS+=("$p (--skip)")
			return 1
		fi
		if ((${#ONLY_MAP[@]} > 0)); then
			[[ -n "${ONLY_MAP[$p]:-}" ]]
			return
		fi
		if [[ -n "${DENY_SET[$p]:-}" ]]; then
			SKIPPED_PARTS+=("$p (高危保护分区，默认跳过)")
			return 1
		fi
		[[ "$p" != "super" ]]
	}

	local -A seen=()
	for item in "${BOOT_AVB_ORDER[@]}"; do
		[[ -n "${IMG_FILES[$item]:-}" ]] || continue
		seen["$item"]=1
		should_include "$item" && BOOT_PARTS+=("$item") || true
	done
	for item in "${FIRMWARE_ORDER[@]}"; do
		[[ -n "${IMG_FILES[$item]:-}" ]] || continue
		seen["$item"]=1
		should_include "$item" && FW_PARTS+=("$item") || true
	done
	for item in "${BL_ONLY_FW_ORDER[@]}"; do
		[[ -n "${IMG_FILES[$item]:-}" ]] || continue
		seen["$item"]=1
		should_include "$item" && BL_FW_PARTS+=("$item") || true
	done
	for item in "${LOGICAL_ORDER[@]}"; do
		[[ -n "${IMG_FILES[$item]:-}" ]] || continue
		seen["$item"]=1
		should_include "$item" && LOGICAL_PARTS+=("$item") || true
	done

	local -a rest=()
	for item in "${!IMG_FILES[@]}"; do
		[[ -n "${seen[$item]:-}" || "$item" == "super" ]] && continue
		rest+=("$item")
	done
	if ((${#rest[@]} > 0)); then
		IFS=$'\n' rest=($(printf '%s\n' "${rest[@]}" | sort))
		unset IFS
		for item in "${rest[@]}"; do
			if should_include "$item"; then
				if is_logical_name "$item"; then
					LOGICAL_PARTS+=("$item")
				else
					FW_PARTS+=("$item")
					EXTRA_FW_PARTS+=("$item")
				fi
			fi
		done
	fi

	if [[ -n "${IMG_FILES[super]:-}" ]]; then
		if ((${ONLY_MAP[super]:-0} == 1)) || { ((${#ONLY_MAP[@]} == 0)) && [[ -z "${SKIP_MAP[super]:-}" ]] && ((${#LOGICAL_PARTS[@]} == 0)); }; then
			HAS_RAW_SUPER_IMG=1
		elif ((${#LOGICAL_PARTS[@]} > 0)) && ((${#ONLY_MAP[@]} == 0)); then
			SKIPPED_PARTS+=("super (已存在拆分逻辑镜像，自动忽略)")
		fi
	fi

	for item in "${LOGICAL_PARTS[@]}"; do
		TOTAL_LOGICAL_BYTES=$((TOTAL_LOGICAL_BYTES + IMG_SIZES[$item]))
	done

	((${#BOOT_PARTS[@]} + ${#FW_PARTS[@]} + ${#BL_FW_PARTS[@]} + ${#LOGICAL_PARTS[@]} + HAS_RAW_SUPER_IMG > 0)) || {
		log_err "没有任何可刷入的镜像，请检查目录或 --only/--skip 参数。"; exit 1
	}

	# 仅刷 Boot/AVB 或 Bootloader 专用固件（如 --only boot,modem）时无需进入 fastbootd
	if ((${#FW_PARTS[@]} == 0 && ${#LOGICAL_PARTS[@]} == 0 && HAS_RAW_SUPER_IMG == 0)); then
		BOOT_FIRST=1
	fi
}

needs_fastbootd() {
	(((! BOOTLOADER_FW && ${#FW_PARTS[@]} > 0) || (! BOOT_FIRST && ${#BOOT_PARTS[@]} > 0) || ${#LOGICAL_PARTS[@]} > 0 || HAS_RAW_SUPER_IMG))
}

# ------------------------------ 设备检测与模式切换 ----------------------------
wait_for_fastboot_mode() {
	local expect_us="$1" timeout="${2:-$WAIT_TIMEOUT}"
	local label="Bootloader"
	[[ "$expect_us" == "yes" ]] && label="Fastbootd"

	if ((DRY_RUN)); then
		log_raw "${C_YELLOW}[DRY-RUN]${C_RESET} 等待设备进入 ${label} 模式 (is-userspace=${expect_us})"
		IS_USERSPACE="$expect_us"
		return 0
	fi

	log_info "等待设备进入 ${label} 模式（最多 ${timeout}s）..."
	local start_ts now_ts elapsed state warned=0
	start_ts="$(date +%s)"
	sleep 1

	while true; do
		now_ts="$(date +%s)"
		elapsed=$((now_ts - start_ts))
		if ((elapsed >= timeout)); then
			log_err "等待进入 ${label} 模式超时 (${timeout}s)！"
			log_err "排查：1) 请直连电脑主板 USB 口（避免 USB Hub）；2) 尝试拔插数据线；3) 确认当前槽位系统/recovery 未损坏。"
			exit 1
		fi
		if ((! warned && elapsed >= 12)); then
			warned=1
			log_warn "已等待 ${elapsed}s 仍未响应，若使用扩展坞或屏幕已就绪可尝试重新插拔数据线..."
		fi
		if "$FASTBOOT_BIN" devices 2>/dev/null | grep -Fq "${DEVICE_SERIAL}"; then
			state="$(fb_getvar is-userspace)"
			if [[ "$expect_us" == "yes" && "$state" == "yes" ]]; then
				IS_USERSPACE="yes"
				log_ok "设备已进入 Fastbootd 模式"
				return 0
			elif [[ "$expect_us" == "no" && ("$state" == "no" || -z "$state") && -n "$(fb_getvar current-slot)" ]]; then
				IS_USERSPACE="no"
				log_ok "设备已进入 Bootloader 模式"
				return 0
			fi
		fi
		sleep 1
	done
}

detect_device_and_prepare_mode() {
	if ((DRY_RUN)); then
		CURRENT_SLOT="a"
		DEVICE_PRODUCT="(dry-run 模拟)"
		DEVICE_UNLOCKED="yes (模拟)"
		IS_USERSPACE="no"
		compute_slots
		return 0
	fi

	log_step "检查设备连接与状态"
	local devs
	devs="$("$FASTBOOT_BIN" devices 2>&1 | tr -d '\r' || true)"

	if printf '%s\n' "$devs" | grep -qi "no permissions"; then
		log_err "Fastboot USB 无权限 (no permissions)！请配置 /etc/udev/rules.d/51-oneplus.rules（VID: 2a70 / 22d9 / 18d1）或使用 sudo 运行。"
		exit 1
	fi

	local -a serials=()
	local line ser
	while IFS= read -r line; do
		ser="$(awk '{print $1}' <<<"$line")"
		[[ -n "$ser" ]] && serials+=("$ser")
	done <<<"$devs"

	# 若未发现 Fastboot 设备，顺便检查 ADB 设备
	if ((${#serials[@]} == 0)) && command -v adb >/dev/null 2>&1; then
		local adb_ser
		adb_ser="$(adb devices 2>/dev/null | awk 'NR>1 && $2=="device" {print $1; exit}')"
		if [[ -n "$adb_ser" ]]; then
			log_warn "未检测到 Fastboot 设备，但检测到 ADB 设备: ${adb_ser}"
			if [[ -t 0 ]] && ((! AUTO_YES)); then
				local ans
				read -r -p "是否立即重启至 Bootloader 模式？[Y/n]: " ans
				[[ -z "$ans" || "$ans" =~ ^[Yy]$ ]] || exit 1
				adb -s "$adb_ser" reboot bootloader
				DEVICE_SERIAL="$adb_ser"
				wait_for_fastboot_mode "no" "$WAIT_TIMEOUT"
				serials=("$adb_ser")
			else
				log_err "请先执行 adb reboot bootloader 或手动按键进入 Fastboot 模式。"
				exit 1
			fi
		fi
	fi

	((${#serials[@]} > 0)) || {
		log_err "未检测到任何 Fastboot 设备！请确认设备已进入 Fastboot/Fastbootd 且直连电脑 USB 口。"; exit 1
	}

	if [[ -n "$DEVICE_SERIAL" ]]; then
		printf '%s\n' "${serials[@]}" | grep -Fxq "$DEVICE_SERIAL" || {
			log_err "未找到指定序列号设备: $DEVICE_SERIAL"; exit 1
		}
	elif ((${#serials[@]} > 1)); then
		log_err "检测到多台设备 (${serials[*]})，请使用 --serial <序列号> 指定目标。"
		exit 1
	else
		DEVICE_SERIAL="${serials[0]}"
	fi

	load_device_metadata
	[[ -z "$IS_USERSPACE" ]] && IS_USERSPACE="no"
	[[ "$CURRENT_SLOT" == "a" || "$CURRENT_SLOT" == "b" ]] || {
		log_err "无法识别 A/B 活动槽位 (current-slot='${CURRENT_SLOT}')"; exit 1
	}

	log_ok "已连接: serial=${DEVICE_SERIAL}, product=${DEVICE_PRODUCT:-unknown}, slot=${CURRENT_SLOT}, mode=$([[ "$IS_USERSPACE" == "yes" ]] && echo "Fastbootd" || echo "Bootloader")"

	if [[ "$DEVICE_UNLOCKED" == "no" ]]; then
		log_err "设备 Bootloader 未解锁 (unlocked=no)，已中止！"
		exit 1
	elif [[ "$DEVICE_UNLOCKED" != "yes" ]]; then
		log_warn "未获取到 unlocked=yes (返回: '${DEVICE_UNLOCKED:-空}')，请确认设备已解锁。"
	fi

	# 启动时处于 Bootloader 且需要 fastbootd 时，先询问用户是否重启进入 Fastbootd
	if [[ "$IS_USERSPACE" != "yes" ]] && needs_fastbootd && ((! BOOT_FIRST && ! BOOTLOADER_FW)); then
		if ((! AUTO_YES)); then
			[[ -t 0 ]] || {
				log_err "设备处于 Bootloader 模式且为非交互终端，请附加 --yes 或先手动进入 Fastbootd。"; exit 1
			}
			local ans
			read -r -p "检测到设备当前处于 Bootloader 模式，是否立即重启至 Fastbootd 模式以继续？[Y/n]: " ans
			if [[ -n "$ans" && ! "$ans" =~ ^[Yy]$ ]]; then
				log_warn "已取消重启至 Fastbootd，未对设备执行任何写入。"
				exit 0
			fi
		fi
		log_step "重启设备进入 Fastbootd 模式"
		fb_run reboot fastboot
		wait_for_fastboot_mode "yes" "$WAIT_TIMEOUT"
		load_device_metadata
	elif [[ "$IS_USERSPACE" == "yes" ]] && { (((BOOT_FIRST && ${#BOOT_PARTS[@]} > 0) || (BOOTLOADER_FW && (${#FW_PARTS[@]} > 0 || ${#BL_FW_PARTS[@]} > 0)))) || { ! needs_fastbootd && ((${#BL_FW_PARTS[@]} > 0)); }; }; then
		log_warn "当前处于 Fastbootd，需先切回 Bootloader 模式以执行 Bootloader 阶段刷写..."
		fb_run reboot bootloader
		wait_for_fastboot_mode "no" "$WAIT_TIMEOUT"
		load_device_metadata
	fi

	compute_slots
}

compute_slots() {
	case "$SLOT_MODE" in
	all)
		TARGET_SLOT="all"
		LOGICAL_SLOT="$CURRENT_SLOT"
		;;
	current)
		TARGET_SLOT="$CURRENT_SLOT"
		LOGICAL_SLOT="$CURRENT_SLOT"
		;;
	a | b)
		TARGET_SLOT="$SLOT_MODE"
		LOGICAL_SLOT="$SLOT_MODE"
		;;
	other)
		TARGET_SLOT=$([[ "$CURRENT_SLOT" == "a" ]] && echo "b" || echo "a")
		LOGICAL_SLOT="$TARGET_SLOT"
		;;
	*)
		log_err "不支持的 --slot 参数: $SLOT_MODE（可选: all, current, a, b, other）"; exit 1
		;;
	esac
	OTHER_SLOT=$([[ "$LOGICAL_SLOT" == "a" ]] && echo "b" || echo "a")

	# 判断 super 是否有足够空间同时刷入双槽逻辑镜像（留 64MiB 元数据余量）
	DUAL_LOGICAL=0
	if [[ "$SLOT_MODE" == "all" ]] && ((${#LOGICAL_PARTS[@]} > 0 && SUPER_SIZE_BYTES > 0)); then
		if ((TOTAL_LOGICAL_BYTES * 2 + 67108864 <= SUPER_SIZE_BYTES)); then
			DUAL_LOGICAL=1
		fi
	fi
}

# ------------------------------ 刷写核心函数 ----------------------------------
flash_one_target() {
	local part="$1" target="$2" img="$3" sz="$4" prefix="$5" allow_bl_defer="${6:-0}"
	local -a args=() extra=()
	if is_vbmeta_part "$part" && ((DISABLE_AVB)); then
		extra=(--disable-verity --disable-verification)
		args+=("${extra[@]}")
	fi
	args+=(flash "$target" "$img")

	log_info "${prefix} 刷入 ${target} (${sz})${extra:+ [${extra[*]}]}"

	# 在 fastbootd 刷写物理分区时，若遇权限限制则移入 Bootloader 补刷队列
	if ((allow_bl_defer && ! DRY_RUN)) && [[ "$IS_USERSPACE" == "yes" ]]; then
		local -a cmd=("$FASTBOOT_BIN")
		[[ -n "$DEVICE_SERIAL" ]] && cmd+=(-s "$DEVICE_SERIAL")
		cmd+=("${args[@]}")
		log_raw "${C_DIM}    \$ $(format_cmd "${cmd[@]}")${C_RESET}"

		local tmp_out rc=0
		tmp_out="$(mktemp)"
		if [[ -n "$LOG_FILE" ]]; then
			"${cmd[@]}" 2>&1 | tee "$tmp_out" | tee -a "$LOG_FILE"
			rc="${PIPESTATUS[0]}"
		else
			"${cmd[@]}" 2>&1 | tee "$tmp_out"
			rc="${PIPESTATUS[0]}"
		fi

		if ((rc != 0)); then
			if grep -qiE 'Operation not permitted|No such file or directory|Partition not found|Flashing is not allowed' "$tmp_out"; then
				rm -f "$tmp_out"
				log_warn "Fastbootd 拒绝写入 '${target}' (权限/模式限制)，已自动延后到 Bootloader 阶段补刷。"
				DEFERRED_BL_TARGETS+=("${part}|${target}")
				return 0
			fi
			rm -f "$tmp_out"
			log_err "刷入 '${target}' 失败！请勿立即重启设备，检查 USB 连接/ARB 防回滚后重刷。"
			exit 1
		fi
		rm -f "$tmp_out"
		return 0
	fi

	if ! fb_run "${args[@]}"; then
		log_err "刷入 '${target}' 失败！请勿立即重启设备，检查 USB 连接/ARB 防回滚后重刷。"
		exit 1
	fi
}

flash_physical_group() {
	local title="$1" allow_defer="$2"
	shift 2
	local -a parts=("$@")
	((${#parts[@]} == 0)) && return 0

	log_step "${title} (${#parts[@]} 个)"
	local i=0 total="${#parts[@]}" p img sz
	for p in "${parts[@]}"; do
		i=$((i + 1))
		img="${IMG_FILES[$p]}"
		sz="$(human_size "${IMG_SIZES[$p]}")"
		if is_slotted_partition "$p"; then
			if [[ "$TARGET_SLOT" == "all" ]]; then
				flash_one_target "$p" "${p}_a" "$img" "$sz" "[${i}/${total} A]" "$allow_defer"
				flash_one_target "$p" "${p}_b" "$img" "$sz" "[${i}/${total} B]" "$allow_defer"
			else
				flash_one_target "$p" "${p}_${TARGET_SLOT}" "$img" "$sz" "[${i}/${total}]" "$allow_defer"
			fi
		else
			flash_one_target "$p" "$p" "$img" "$sz" "[${i}/${total}]" "$allow_defer"
		fi
	done
}

# ------------------------------ 计划摘要与确认 --------------------------------
print_summary_and_confirm() {
	local total_bytes=0 p
	for p in "${BOOT_PARTS[@]}" "${FW_PARTS[@]}" "${BL_FW_PARTS[@]}" "${LOGICAL_PARTS[@]}"; do
		total_bytes=$((total_bytes + IMG_SIZES[$p]))
	done
	((HAS_RAW_SUPER_IMG)) && total_bytes=$((total_bytes + IMG_SIZES[super]))

	local logical_slot_desc
	if ((DUAL_LOGICAL)); then
		logical_slot_desc="双槽同时刷入 (a + b，super=$(human_size "$SUPER_SIZE_BYTES") 足够容纳)"
	elif [[ "$SLOT_MODE" == "all" && ${#LOGICAL_PARTS[@]} -gt 0 ]]; then
		if ((SUPER_SIZE_BYTES > 0)); then
			logical_slot_desc="写入活动槽 ${LOGICAL_SLOT}，槽 ${OTHER_SLOT} 建空占位（super $(human_size "$SUPER_SIZE_BYTES") < 双槽所需 $(human_size $((TOTAL_LOGICAL_BYTES * 2)))）"
		else
			logical_slot_desc="写入活动槽 ${LOGICAL_SLOT}，槽 ${OTHER_SLOT} 建空占位（Virtual A/B 自动适配）"
		fi
	else
		logical_slot_desc="写入槽 ${LOGICAL_SLOT}"
	fi

	log_raw ""
	log_raw "${C_BOLD}======================================================================${C_RESET}"
	log_raw "${C_BOLD}  OnePlus 高通机型 Fastboot 线刷计划${C_RESET}"
	log_raw "${C_BOLD}======================================================================${C_RESET}"
	log_raw "  镜像目录     : ${IMAGE_DIR} (镜像总计 $(human_size "$total_bytes"))"
	log_raw "  目标设备     : ${DEVICE_SERIAL:-<模拟>} (${DEVICE_PRODUCT:-unknown}, 当前: $([[ "$IS_USERSPACE" == "yes" ]] && echo "Fastbootd" || echo "Bootloader"), 解锁: ${DEVICE_UNLOCKED:-unknown})"
	log_raw "  物理槽位策略 : --slot=${SLOT_MODE} (当前活动槽: ${CURRENT_SLOT} -> 物理目标: $([[ "$TARGET_SLOT" == "all" ]] && echo "双槽 a + b 同时刷写" || echo "槽 ${TARGET_SLOT}"))"
	if ((${#LOGICAL_PARTS[@]} > 0)); then
		log_raw "  逻辑槽位策略 : ${logical_slot_desc}"
	fi
	log_raw "  动态分区重建 : $( ((REBUILD_SUPER && ${#LOGICAL_PARTS[@]} > 0)) && echo "开启 (取消快照 + 清理 -cow + 重建 super)" || echo "关闭")"
	log_raw "  AVB 校验     : $( ((DISABLE_AVB)) && echo "禁用 (--disable-verity --disable-verification)" || echo "保持原厂")"
	log_raw "  数据清理     : $( ((WIPE_DATA)) && echo "${C_RED}清除全部用户数据 (fastboot -w)${C_RESET}" || echo "${C_GREEN}保留用户数据 (--keep-data)${C_RESET}")"
	log_raw "  自动重启     : $( ((NO_REBOOT)) && echo "否 (--no-reboot)" || echo "是 (fastboot reboot)")"
	if ((DRY_RUN)); then
		log_raw "  运行模式     : ${C_YELLOW}DRY-RUN 预演模式（不写入设备）${C_RESET}"
	fi
	log_raw "----------------------------------------------------------------------"
	log_raw "  [底层/物理固件 (${#FW_PARTS[@]})] : ${FW_PARTS[*]:-(无)}"
	if ((${#BL_FW_PARTS[@]} > 0)); then
		log_raw "  [Bootloader 专用固件 (${#BL_FW_PARTS[@]})] : ${BL_FW_PARTS[*]} (返回 Bootloader 模式刷入)"
	fi
	log_raw "  [启动/AVB 分区 (${#BOOT_PARTS[@]})] : ${BOOT_PARTS[*]:-(无)}"
	if ((${#EXTRA_FW_PARTS[@]} > 0)); then
		log_raw "  ${C_YELLOW}[额外识别镜像 (${#EXTRA_FW_PARTS[@]})] : ${EXTRA_FW_PARTS[*]}${C_RESET}"
	fi
	if ((${#LOGICAL_PARTS[@]} > 0)); then
		log_raw "  [super 逻辑分区 (${#LOGICAL_PARTS[@]})] : ${LOGICAL_PARTS[*]}"
	elif ((HAS_RAW_SUPER_IMG)); then
		log_raw "  [super 整包] : super.img"
	fi
	if ((${#SKIPPED_PARTS[@]} > 0)); then
		log_raw "  [已跳过 (${#SKIPPED_PARTS[@]})] : ${SKIPPED_PARTS[*]}"
	fi
	log_raw "${C_BOLD}======================================================================${C_RESET}"

	((DRY_RUN)) && return 0

	log_warn "请确认镜像与机型完全匹配且未低于防回滚 (ARB) 版本；建议直连主板 USB 口，避免扩展坞。"
	if ((AUTO_YES)); then
		log_info "已指定 --yes，自动开始刷机..."
		return 0
	fi
	[[ -t 0 ]] || {
		log_err "非交互终端且未指定 --yes，已中止。"; exit 1
	}

	local confirm=""
	if ((WIPE_DATA)); then
		read -r -p "确认清空全部数据并开始刷机？请输入大写 YES 继续: " confirm
		[[ "$confirm" == "YES" ]] || {
			log_warn "未输入 YES，已取消。"; exit 0
		}
	else
		read -r -p "确认开始刷机？[y/N]: " confirm
		[[ "$confirm" =~ ^[Yy]$ ]] || {
			log_warn "已取消。"; exit 0
		}
	fi
}

# ------------------------------ 动态分区重建与刷入 ----------------------------
rebuild_super_partitions() {
	log_step "清理 Virtual A/B 快照 (-cow) 并重建 super 动态分区"

	if ((DRY_RUN)); then
		fb_run --ignore-err snapshot-update cancel
		local p
		for p in "${LOGICAL_PARTS[@]}"; do
			fb_run --ignore-err delete-logical-partition "${p}_${LOGICAL_SLOT}-cow"
			fb_run --ignore-err delete-logical-partition "${p}_${OTHER_SLOT}-cow"
			fb_run --ignore-err delete-logical-partition "${p}_a"
			fb_run --ignore-err delete-logical-partition "${p}_b"
		done
	else
		log_info "Virtual A/B 快照状态: ${SNAP_STATUS:-none}"
		if [[ "$SNAP_STATUS" == "snapshotted" || "$SNAP_STATUS" == "merging" ]]; then
			log_warn "检测到未完成快照 (${SNAP_STATUS})，正在取消..."
			fb_run --ignore-err snapshot-update cancel
			LOGICAL_EXISTING=()
			load_device_metadata
		fi

		local -a cows=() normals=()
		local lp
		for lp in "${!LOGICAL_EXISTING[@]}"; do
			[[ "$lp" == *-cow ]] && cows+=("$lp") || normals+=("$lp")
		done

		if ((${#cows[@]} > 0)); then
			log_warn "清理 ${#cows[@]} 个残留 -cow 快照分区..."
			for lp in "${cows[@]}"; do fb_run --ignore-err delete-logical-partition "$lp"; done
		fi

		if ((${#normals[@]} > 0)); then
			log_info "删除现有 ${#normals[@]} 个逻辑分区以释放完整 super 空间..."
			for lp in "${normals[@]}"; do fb_run --ignore-err delete-logical-partition "$lp"; done
		else
			local p
			for p in "${LOGICAL_PARTS[@]}"; do
				fb_run --ignore-err delete-logical-partition "${p}_a-cow"
				fb_run --ignore-err delete-logical-partition "${p}_b-cow"
				fb_run --ignore-err delete-logical-partition "${p}_a"
				fb_run --ignore-err delete-logical-partition "${p}_b"
			done
		fi
	fi

	log_info "重建 ${#LOGICAL_PARTS[@]} 个逻辑分区条目..."
	local p
	for p in "${LOGICAL_PARTS[@]}"; do
		fb_run create-logical-partition "${p}_${LOGICAL_SLOT}" 1000 || {
			log_err "创建 ${p}_${LOGICAL_SLOT} 失败"; exit 1
		}
		if ((DUAL_LOGICAL)); then
			fb_run create-logical-partition "${p}_${OTHER_SLOT}" 1000 || {
				log_err "创建 ${p}_${OTHER_SLOT} 失败"; exit 1
			}
		else
			fb_run --ignore-err create-logical-partition "${p}_${OTHER_SLOT}" 1000
		fi
	done
}

run_logical_phase() {
	if ((HAS_RAW_SUPER_IMG)); then
		log_step "刷入整包 super.img ($(human_size "${IMG_SIZES[super]}"))"
		fb_run flash super "${IMG_FILES[super]}"
		return 0
	fi
	((${#LOGICAL_PARTS[@]} == 0)) && return 0

	if ((REBUILD_SUPER)); then
		rebuild_super_partitions
	else
		log_info "跳过 super 重建，直接覆盖刷入目标逻辑分区。"
	fi

	local -a target_slots=("$LOGICAL_SLOT")
	((DUAL_LOGICAL)) && target_slots+=("$OTHER_SLOT")

	log_step "刷入 super 逻辑分区 -> 槽位 ${target_slots[*]} (${#LOGICAL_PARTS[@]} 个)"
	local i=0 total="${#LOGICAL_PARTS[@]}" p img sz s
	for p in "${LOGICAL_PARTS[@]}"; do
		i=$((i + 1))
		img="${IMG_FILES[$p]}"
		sz="$(human_size "${IMG_SIZES[$p]}")"
		for s in "${target_slots[@]}"; do
			log_info "[${i}/${total}] 刷入 ${p}_${s} (${sz})"
			if ! fb_run flash "${p}_${s}" "$img"; then
				log_err "刷入 '${p}_${s}' 失败！请勿立即重启设备，排查后保持在 fastbootd 重刷。"
				exit 1
			fi
		done
	done
}

# ------------------------------ 收尾阶段 --------------------------------------
run_finalize_phase() {
	local need_bl_stage=0
	if ((WIPE_DATA || ${#DEFERRED_BL_TARGETS[@]} > 0)) || { ((! BOOTLOADER_FW && ${#BL_FW_PARTS[@]} > 0)); }; then
		need_bl_stage=1
	fi

	log_step "收尾处理"

	if ((need_bl_stage)); then
		if [[ "$IS_USERSPACE" == "yes" ]] || { ((DRY_RUN)) && needs_fastbootd; }; then
			log_info "重启回 Bootloader 模式以完成 Bootloader 固件刷写/数据清理..."
			fb_run reboot bootloader
			wait_for_fastboot_mode "no" "$WAIT_TIMEOUT"
		fi

		# 刷写需在 Bootloader 下写入的固件（如 modem）
		if ((! BOOTLOADER_FW && ${#BL_FW_PARTS[@]} > 0)); then
			flash_physical_group "Bootloader 阶段：刷入基带/专用固件" 0 "${BL_FW_PARTS[@]}"
		fi

		# 补刷在 fastbootd 阶段因权限限制自动延后的分区
		if ((${#DEFERRED_BL_TARGETS[@]} > 0)); then
			log_step "Bootloader 阶段：补刷 Fastbootd 延后分区 (${#DEFERRED_BL_TARGETS[@]} 项)"
			local idx=0 total="${#DEFERRED_BL_TARGETS[@]}" entry dpart dtarget
			for entry in "${DEFERRED_BL_TARGETS[@]}"; do
				idx=$((idx + 1))
				dpart="${entry%%|*}"
				dtarget="${entry#*|}"
				flash_one_target "$dpart" "$dtarget" "${IMG_FILES[$dpart]}" "$(human_size "${IMG_SIZES[$dpart]}")" "[${idx}/${total}]" 0
			done
		fi

		if [[ "$TARGET_SLOT" != "all" ]] && ((! SLOT_ACTIVATED)); then
			fb_run set_active "$TARGET_SLOT"
			SLOT_ACTIVATED=1
		fi

		if ((WIPE_DATA)); then
			log_info "清除用户数据并重建文件系统 (fastboot -w)..."
			fb_run -w || log_warn "fastboot -w 返回异常，请开机前在 Recovery 手动清除数据。"
		fi
	elif [[ "$TARGET_SLOT" != "all" && "$TARGET_SLOT" != "$CURRENT_SLOT" ]] && ((! SLOT_ACTIVATED)); then
		fb_run set_active "$TARGET_SLOT"
		SLOT_ACTIVATED=1
	fi

	if ((NO_REBOOT)); then
		log_ok "全部刷写已完成（按 --no-reboot 停留在当前模式）。"
	else
		log_info "正在重启进入系统..."
		fb_run reboot
		log_ok "线刷全部完成！首次开机通常需要 2~5 分钟，请耐心等待。"
	fi
}

# ------------------------------ 参数解析 --------------------------------------
parse_args() {
	while (($# > 0)); do
		case "$1" in
		-s | --slot)
			[[ $# -ge 2 ]] || {
				log_err "$1 缺少参数"; exit 1
			}
			SLOT_MODE="$2"; shift 2
			;;
		--slot=*)
			SLOT_MODE="${1#*=}"; shift
			;;
		--keep-data)
			WIPE_DATA=0
			WIPE_EXPLICIT=1; shift
			;;
		--wipe)
			WIPE_DATA=1
			WIPE_EXPLICIT=1; shift
			;;
		--disable-avb)
			DISABLE_AVB=1; shift
			;;
		--dry-run)
			DRY_RUN=1; shift
			;;
		--no-super-rebuild)
			REBUILD_SUPER=0; shift
			;;
		--boot-first)
			BOOT_FIRST=1; shift
			;;
		--bootloader-fw)
			BOOTLOADER_FW=1; shift
			;;
		--skip)
			[[ $# -ge 2 ]] || {
				log_err "$1 缺少参数"; exit 1
			}
			SKIP_LIST_RAW="${SKIP_LIST_RAW:+${SKIP_LIST_RAW},}$2"; shift 2
			;;
		--skip=*)
			SKIP_LIST_RAW="${SKIP_LIST_RAW:+${SKIP_LIST_RAW},}${1#*=}"; shift
			;;
		--only)
			[[ $# -ge 2 ]] || {
				log_err "$1 缺少参数"; exit 1
			}
			ONLY_LIST_RAW="${ONLY_LIST_RAW:+${ONLY_LIST_RAW},}$2"; shift 2
			;;
		--only=*)
			ONLY_LIST_RAW="${ONLY_LIST_RAW:+${ONLY_LIST_RAW},}${1#*=}"; shift
			;;
		--timeout)
			[[ $# -ge 2 ]] || {
				log_err "$1 缺少参数"; exit 1
			}
			WAIT_TIMEOUT="$2"; shift 2
			;;
		--timeout=*)
			WAIT_TIMEOUT="${1#*=}"; shift
			;;
		--serial)
			[[ $# -ge 2 ]] || {
				log_err "$1 缺少参数"; exit 1
			}
			DEVICE_SERIAL="$2"; shift 2
			;;
		--serial=*)
			DEVICE_SERIAL="${1#*=}"; shift
			;;
		--fastboot)
			[[ $# -ge 2 ]] || {
				log_err "$1 缺少参数"; exit 1
			}
			FASTBOOT_BIN="$2"; shift 2
			;;
		--fastboot=*)
			FASTBOOT_BIN="${1#*=}"; shift
			;;
		--log)
			[[ $# -ge 2 ]] || {
				log_err "$1 缺少参数"; exit 1
			}
			LOG_FILE="$2"; shift 2
			;;
		--log=*)
			LOG_FILE="${1#*=}"; shift
			;;
		--no-reboot)
			NO_REBOOT=1; shift
			;;
		-y | --yes)
			AUTO_YES=1; shift
			;;
		-h | --help)
			usage; exit 0
			;;
		-*)
			log_err "未知选项: $1（使用 --help 查看用法）"; exit 1
			;;
		*)
			[[ -z "$IMAGE_DIR" ]] || {
				log_err "只能指定一个镜像目录（多余参数: $1）"; exit 1
			}
			IMAGE_DIR="$1"; shift
			;;
		esac
	done

	[[ "$WAIT_TIMEOUT" =~ ^[0-9]+$ ]] && ((WAIT_TIMEOUT > 0)) || {
		log_err "--timeout 必须为正整数"; exit 1
	}

	if [[ -n "$ONLY_LIST_RAW" ]]; then
		REBUILD_SUPER=0
		((WIPE_EXPLICIT)) || WIPE_DATA=0
	fi

	if [[ -n "$LOG_FILE" ]]; then
		mkdir -p "$(dirname "$LOG_FILE")"
		: >"$LOG_FILE"
	fi
}

# ------------------------------ 入口函数 --------------------------------------
main() {
	parse_args "$@"
	find_fastboot
	resolve_image_dir
	scan_and_classify_images
	detect_device_and_prepare_mode
	print_summary_and_confirm

	((DRY_RUN)) || FLASHING_STARTED=1
	local t_start t_end
	t_start="$(date +%s)"

	# 1. Bootloader 阶段
	if ((BOOTLOADER_FW && ${#FW_PARTS[@]} > 0)); then
		flash_physical_group "Bootloader 阶段：刷入高通底层固件" 0 "${FW_PARTS[@]}"
	fi
	if ((BOOTLOADER_FW && ${#BL_FW_PARTS[@]} > 0)); then
		flash_physical_group "Bootloader 阶段：刷入基带/专用固件" 0 "${BL_FW_PARTS[@]}"
	fi
	if ((BOOT_FIRST && ${#BOOT_PARTS[@]} > 0)); then
		flash_physical_group "Bootloader 阶段：刷入启动与 AVB 分区" 0 "${BOOT_PARTS[@]}"
	fi

	# 2. 进入 Fastbootd 阶段
	if needs_fastbootd && [[ "$IS_USERSPACE" != "yes" ]]; then
		if ((BOOT_FIRST)) && [[ "$TARGET_SLOT" != "all" && "$TARGET_SLOT" != "$CURRENT_SLOT" ]]; then
			fb_run set_active "$TARGET_SLOT"
			SLOT_ACTIVATED=1
		fi
		log_step "进入 Fastbootd 模式"
		fb_run reboot fastboot
		wait_for_fastboot_mode "yes" "$WAIT_TIMEOUT"
		load_device_metadata
	fi

	# 3. Fastbootd 阶段：刷入底层固件、启动/AVB 与 super 动态分区
	if ((! BOOTLOADER_FW && ${#FW_PARTS[@]} > 0)); then
		flash_physical_group "Fastbootd 阶段：刷入高通底层与物理固件" 1 "${FW_PARTS[@]}"
	fi
	if ((! BOOT_FIRST && ${#BOOT_PARTS[@]} > 0)); then
		flash_physical_group "Fastbootd 阶段：刷入启动与 AVB 分区" 1 "${BOOT_PARTS[@]}"
	fi
	run_logical_phase

	# 4. 收尾阶段
	run_finalize_phase

	t_end="$(date +%s)"
	if ((DRY_RUN)); then
		log_raw ""
		log_ok "DRY-RUN 预演完成，未对设备执行写入。"
	else
		local elapsed=$((t_end - t_start))
		log_ok "总耗时: $((elapsed / 60)) 分 $((elapsed % 60)) 秒"
	fi
}

main "$@"
