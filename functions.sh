#!/bin/bash
#

# shellcheck disable=SC2164,SC2155

########################################
# Global Variables and Configuration  #
########################################

# USB device handling
export usb_devs=""
export usb_device_count=0

# System detection
export isChromeOS=true
isChromiumOS=false
isMusl=false

# Firmware tool paths
export flashromcmd=""
export flashrom_params=""
export flashrom_programmer="-p internal:boardmismatch=force"
export cbfstoolcmd=""
export gbbutilitycmd=""
export ectoolcmd=""
export tpmccmd=""

# Firmware state
export firmwareType=""
export isStock=true
export isFullRom=false
export isUEFI=false
export wpEnabled=false
export smmBiosProtect=false
export secureBoot=false
export spiPrProtect=false
export ti50RoVerify=false

# Terminal color codes for UI
NORMAL=$(echo "\033[m")
MENU=$(echo "\033[36m") #Blue
NUMBER=$(echo "\033[33m") #yellow
FGRED=$(echo "\033[41m")
RED_TEXT=$(echo "\033[31m")
GRAY_TEXT=$(echo "\033[1;30m")
GREEN_TEXT=$(echo "\033[1;32m")
ENTER_LINE=$(echo "\033[33m")

########################################
# Utility Functions                    #
########################################

# Print text in red color
function echo_red() {
	echo -e "\E[0;31m$1"
	echo -e '\e[0m'
}

# Print text in green color
function echo_green() {
	echo -e "\E[0;32m$1"
	echo -e '\e[0m'
}

# Print text in yellow color
function echo_yellow() {
	echo -e "\E[1;33m$1"
	echo -e '\e[0m'
}
# Print error message and wait for user input
function exit_red() {
	echo_red "$@"
	read -rep "Press [Enter] to return to the main menu."
}

# Show a menu error and return failure to the caller
function fail_menu() {
	exit_red "$@"
	return 1
}

# Return 0 if apt has an installable candidate for the named package
function apt_pkg_available() {
	local candidate
	candidate=$(apt-cache policy "$1" 2>/dev/null | awk '/Candidate:/ {print $2; exit}')
	[[ -n "$candidate" && "$candidate" != "(none)" ]]
}

# Run apt-get, waiting if another package manager process holds the lock
function apt_get_wait() {
	DEBIAN_FRONTEND=noninteractive run_quiet apt-get -o DPkg::Lock::Timeout=180 "$@"
}

# Install 7zip with the system package manager
function install_7z_package() {
	if command -v apt-get >/dev/null 2>&1; then
		if command -v fuser >/dev/null 2>&1 && \
			{ fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 || \
			  fuser /var/lib/apt/lists/lock >/dev/null 2>&1; }; then
			echo_yellow "Waiting for another package install to finish..."
		fi
		apt_get_wait update || return 1
		if apt_pkg_available 7zip; then
			apt_get_wait install -y 7zip && return 0
		fi
		if apt_pkg_available p7zip-full; then
			apt_get_wait install -y p7zip-full && return 0
		fi
		return 1
	fi
	if command -v dnf >/dev/null 2>&1; then
		run_quiet dnf install -y 7zip && return 0
		run_quiet dnf install -y p7zip p7zip-plugins && return 0
		return 1
	fi
	if command -v yum >/dev/null 2>&1; then
		run_quiet yum install -y 7zip && return 0
		run_quiet yum install -y p7zip p7zip-plugins && return 0
		return 1
	fi
	if command -v pacman >/dev/null 2>&1; then
		run_quiet pacman -Sy --noconfirm --needed 7zip && return 0
		run_quiet pacman -Sy --noconfirm --needed p7zip && return 0
		return 1
	fi
	if command -v zypper >/dev/null 2>&1; then
		run_quiet zypper --non-interactive install 7zip && return 0
		run_quiet zypper --non-interactive install p7zip-full && return 0
		return 1
	fi
	if command -v apk >/dev/null 2>&1; then
		run_quiet apk add 7zip && return 0
		return 1
	fi
	echo_red "No supported package manager found; install 7zip manually and try again."
	return 1
}

# Ensure 7z is available, prompting to install it if missing
function ensure_7z() {
	command -v 7z >/dev/null 2>&1 && return 0
	if [[ "${SEVENZ_UNAVAILABLE:-}" = true ]]; then
		return 1
	fi

	echo_yellow "\n7z is required but was not found."
	read -rep "Install 7zip now using the system package manager? [y/N] "
	if [[ "$REPLY" != "y" && "$REPLY" != "Y" ]]; then
		SEVENZ_UNAVAILABLE=true
		echo_red "7z is required; cannot continue without it."
		return 1
	fi

	echo
	echo_yellow "Installing 7zip..."
	if ! install_7z_package; then
		SEVENZ_UNAVAILABLE=true
		echo_red "Failed to install 7zip."
		return 1
	fi
	hash -r 2>/dev/null || true
	if ! command -v 7z >/dev/null 2>&1; then
		SEVENZ_UNAVAILABLE=true
		echo_red "7zip was installed, but 7z is still not available."
		return 1
	fi
	echo_green "7z is now available."
	return 0
}

# Disable software WP and clear the WP range before flashing.
# Returns 0 on success, 1 if --wp-disable failed, 2 if --wp-range failed.
# strict: require disable and range clear to succeed (GBB partial writes)
# flash: only fail if swWp was enabled when disable/range clear fails
function clear_software_wp() {
	local mode="${1:-flash}"

	if [[ "$mode" = strict ]]; then
		run_quiet ${flashromcmd} --wp-disable || return 1
	else
		if ! run_quiet ${flashromcmd} --wp-disable && [[ "$swWp" = "enabled" ]]; then
			return 1
		fi
	fi

	if run_quiet ${flashromcmd} --wp-range 0 0; then
		return 0
	fi

	if [[ "$mode" = strict ]]; then
		run_quiet ${flashromcmd} --wp-range 0,0 || return 2
	else
		if ! run_quiet ${flashromcmd} --wp-range 0,0 && [[ "$swWp" = "enabled" ]]; then
			return 2
		fi
	fi
}

# True if a PR0/GPR0 read-only range overlaps the BIOS FREG.
# ME-only GPR0 is ignored; FREG0/FREG2 being read-only is normal.
function intel_pr_gpr_locked() {
	local output="$1"
	local line bios_start="" bios_end="" r_start r_end

	line=$(echo "$output" | grep 'FREG1: BIOS region' | head -1)
	if [[ -n "$line" ]]; then
		bios_start=$(echo "$line" | sed -E 's/.*\(0x([0-9a-fA-F]+)-0x([0-9a-fA-F]+)\).*/\1/')
		bios_end=$(echo "$line" | sed -E 's/.*\(0x([0-9a-fA-F]+)-0x([0-9a-fA-F]+)\).*/\2/')
	fi

	while IFS= read -r line; do
		[[ -n "$line" ]] || continue
		r_start=$(echo "$line" | sed -E 's/.*Warning: 0x([0-9a-fA-F]+)-0x([0-9a-fA-F]+) is read-only.*/\1/')
		r_end=$(echo "$line" | sed -E 's/.*Warning: 0x([0-9a-fA-F]+)-0x([0-9a-fA-F]+) is read-only.*/\2/')
		[[ "$r_start" =~ ^[0-9a-fA-F]+$ && "$r_end" =~ ^[0-9a-fA-F]+$ ]] || continue
		# No BIOS FREG: cannot prove the range is disjoint from BIOS.
		if [[ ! "$bios_start" =~ ^[0-9a-fA-F]+$ || ! "$bios_end" =~ ^[0-9a-fA-F]+$ ]]; then
			return 0
		fi
		if (( 16#$r_start <= 16#$bios_end && 16#$bios_start <= 16#$r_end )); then
			return 0
		fi
	done < <(echo "$output" | grep -E '(PR0|GPR0): Warning: 0x[0-9a-fA-F]+-0x[0-9a-fA-F]+ is read-only')

	return 1
}

# Print the UINT8 payload of an EFI global variable (after 4-byte attributes).
function efi_global_var_u8() {
	local var="/sys/firmware/efi/efivars/$1-8be4df61-93ca-11d2-aa0d-00e098032b8c"
	[[ -e "$var" ]] || return 1
	od -An -t u1 -j4 -N1 "$var" 2>/dev/null | tr -d '[:space:]'
}

# True if UEFI Secure Boot is enforced: SecureBoot == 1 and not in Setup Mode.
# Some firmware reports SecureBoot=1 with no PK enrolled; the kernel and
# mokutil treat that as disabled.
function efi_secure_boot_enabled() {
	[[ "$(efi_global_var_u8 SecureBoot)" = "1" ]] || return 1
	[[ "$(efi_global_var_u8 SetupMode)" = "1" ]] && return 1
	return 0
}

# Fail if BIOS Lock or Secure Boot is blocking host flash writes.
# Args: <action description>
function require_smm_writes_allowed() {
	local action="$1"
	local blockers=""
	[[ "$smmBiosProtect" = true ]] && blockers="BIOS Lock"
	if [[ "$secureBoot" = true ]]; then
		[[ -n "$blockers" ]] && blockers="${blockers} and "
		blockers="${blockers}Secure Boot"
	fi
	if [[ -n "$blockers" ]]; then
		fail_menu "\nCannot ${action}: ${blockers} enabled.
Reboot, disable ${blockers} in firmware setup, then try again." || return 1
	fi
}

# Fail if SMM BIOS write protection or hardware WP is blocking host flash writes.
# Args: <action description>
function require_host_flash_access() {
	local action="$1"
	require_smm_writes_allowed "$action" || return 1
	if [[ "$wpEnabled" = true ]]; then
		fail_menu "\nHardware write-protect enabled, cannot ${action}." || return 1
	fi
	if [[ "$spiPrProtect" = true ]]; then
		fail_menu "\nIntel SPI protected ranges (PR0/GPR0) overlap the BIOS region, cannot ${action}.
Disable hardware write-protect if it is still on, then reboot and try again." || return 1
	fi
	require_ti50_unverified_ro "$action" || return 1
}

# True if gsctool reports a Ti50 and AllowUnverifiedRo is not Always.
# gsctool exists only on ChromeOS; after UEFI the GSC flag is already latched.
function ti50_ro_verification_enabled() {
	local gsc_info="" ro_line=""
	command -v gsctool >/dev/null 2>&1 || return 1
	gsc_info=$(gsctool -a -I 2>/dev/null) || return 1
	ro_line=$(echo "$gsc_info" | grep -i AllowUnverifiedRo | head -1)
	[[ -n "$ro_line" ]] || return 1
	echo "$ro_line" | grep -qiE '\bAlways\b' && return 1
	return 0
}

# Block SW WP / RO changes on Ti50 until AllowUnverifiedRo=always.
# Args: <action description>
function require_ti50_unverified_ro() {
	local action="$1"
	[[ "$ti50RoVerify" = true ]] || return 0
	fail_menu "\nCannot ${action}: Ti50 RO verification is still on.

Unlock the GSC, then set AllowUnverifiedRo=always:
  sudo gsctool -a -o
  sudo gsctool -a -I AllowUnverifiedRo:always
Then press Power when asked.

See https://docs.mrchromebox.tech/docs/firmware/wp/disabling.html#using-gsctool-no-suzyqable" || return 1
}

# Require clear_software_wp success; show fail_menu on disable/range errors.
function require_software_wp_clear() {
	local mode="$1"
	local disable_msg="$2"
	local range_msg="$3"
	local _rc=0

	require_ti50_unverified_ro "change software write-protect" || return 1
	clear_software_wp "$mode" || _rc=$?
	case $_rc in
		1) fail_menu "$disable_msg" || return 1 ;;
		2) fail_menu "$range_msg" || return 1 ;;
	esac
}

# Print error message and exit script
function die() {
	echo_red "$@"
	exit 1
}

########################################
# Full ROM firmware resolution         #
########################################

function fullrom_build_file() {
	local dev="$1"
	local date="$2"

	[[ -n "$dev" && -n "$date" ]] || return 1
	echo "coreboot_edk2-${dev}-mrchromebox_${date}.rom"
}

# Sets _fullrom_slot_{date,folder,label,is_hotfix}
function fullrom_slot_info() {
	local slot="$1"
	local flat=false

	_fullrom_slot_date=""
	_fullrom_slot_folder=""
	_fullrom_slot_label=""
	_fullrom_slot_is_hotfix=false

	[[ "${fullrom_layout:-versioned}" = "flat" ]] && flat=true

	if [[ "$slot" = "latest" ]]; then
		if fullrom_has_hotfix; then
			_fullrom_slot_date="${FW_HOTFIX[$device]}"
			_fullrom_slot_folder=""
			_fullrom_slot_label=$(fullrom_format_display_date "${_fullrom_slot_date}")
			_fullrom_slot_is_hotfix=true
		else
			_fullrom_slot_date="${release_current_date}"
			[[ -n "$release_current_version" ]] || return 1
			if [[ "$flat" = true ]]; then
				_fullrom_slot_folder=""
			else
				_fullrom_slot_folder="MrChromebox-${release_current_version}"
			fi
			_fullrom_slot_label="MrChromebox-${release_current_version}"
		fi
	elif [[ "$slot" = "previous" ]]; then
		_fullrom_slot_date="${release_previous_date}"
		[[ -n "$release_previous_version" ]] || return 1
		if [[ "$flat" = true ]]; then
			_fullrom_slot_folder=""
		else
			_fullrom_slot_folder="MrChromebox-${release_previous_version}"
		fi
		_fullrom_slot_label="MrChromebox-${release_previous_version}"
	else
		return 1
	fi

	[[ -n "$_fullrom_slot_date" ]] || return 1
	if [[ "$flat" != true && "$_fullrom_slot_is_hotfix" != true ]]; then
		[[ -n "$_fullrom_slot_folder" ]] || return 1
	fi
	return 0
}

function fullrom_cdn_base_for_slot() {
	local slot="$1"

	fullrom_slot_info "$slot" || return 1
	if [[ "${fullrom_layout:-versioned}" = "flat" ]]; then
		echo "${fullrom_source}"
	elif [[ -n "$_fullrom_slot_folder" ]]; then
		echo "${fullrom_source}${_fullrom_slot_folder}/"
	else
		echo "${fullrom_source}"
	fi
}

function fullrom_http_available() {
	local url="$1"
	local curl_cmd="${CURL:-curl}"

	[[ -n "$url" ]] || return 1
	${curl_cmd} -sfI -L "${url}" 2>/dev/null | grep -qiE '^HTTP/[0-9.]+ 200'
}

function fullrom_firmware_available() {
	local slot="$1"
	local file=""
	local base=""
	local url=""

	file=$(fullrom_resolve_slot "$slot") || return 1
	base=$(fullrom_cdn_base_for_slot "$slot") || return 1
	url="${base}${file}"

	fullrom_http_available "$url" && return 0

	# Fall back to flat CDN root if versioned path is missing
	if [[ "${fullrom_layout:-versioned}" = "versioned" && "$base" != "${fullrom_source}" ]]; then
		fullrom_http_available "${fullrom_source}${file}"
	else
		return 1
	fi
}

function download_fullrom_release() {
	local slot="$1"
	local file=""
	local base=""

	file=$(fullrom_resolve_slot "$slot") || return 1
	base=$(fullrom_cdn_base_for_slot "$slot") || return 1

	fullrom_files=(
		"${file}"
		"${file}.sha1"
	)
	if download_files fullrom_files "${base}"; then
		return 0
	fi

	if [[ "${fullrom_layout:-versioned}" = "versioned" && "$base" != "${fullrom_source}" ]]; then
		download_files fullrom_files "${fullrom_source}" && return 0
	fi
	return 1
}

function fullrom_file_date() {
	local file="$1"
	echo "$file" | grep -o 'mrchromebox_[0-9]\{8\}' | cut -d_ -f2
}

function fullrom_format_display_date() {
	local ymd="$1"
	echo "${ymd:4:2}/${ymd:6:2}/${ymd:0:4}"
}

function fullrom_installed_yyyymmdd() {
	local mm dd yy
	[[ -n "$fwDate" ]] || return 1
	mm=$(echo "$fwDate" | cut -f1 -d'/')
	dd=$(echo "$fwDate" | cut -f2 -d'/')
	yy=$(echo "$fwDate" | cut -f3 -d'/')
	printf "%04d%02d%02d" "$((10#$yy))" "$((10#$mm))" "$((10#$dd))"
}

function fullrom_has_hotfix() {
	[[ -n "${FW_HOTFIX[$device]:-}" ]]
}

function fullrom_resolve_slot() {
	local slot="$1"

	fullrom_slot_info "$slot" || return 1
	fullrom_build_file "$device" "${_fullrom_slot_date}"
}

function fullrom_slot_label() {
	local slot="$1"

	fullrom_slot_info "$slot" || return 1
	echo "${_fullrom_slot_label}"
}

# e.g. MrChromebox-2603.2 (05/17/2026)
function fullrom_slot_detail() {
	local slot="$1"

	fullrom_slot_info "$slot" || return 1
	if [[ "$_fullrom_slot_is_hotfix" = true ]]; then
		echo "${_fullrom_slot_label}"
	else
		echo "${_fullrom_slot_label} ($(fullrom_format_display_date "${_fullrom_slot_date}"))"
	fi
}

function fullrom_date_newer_than_installed() {
	local target_ymd="$1"
	local installed_ymd

	[[ -n "$target_ymd" ]] || return 1
	[[ "$firmwareType" = *"pending"* ]] && return 1
	installed_ymd=$(fullrom_installed_yyyymmdd) || return 1
	[[ "$target_ymd" -gt "$installed_ymd" ]]
}

function fullrom_can_rollback() {
	local installed

	[[ -n "$release_previous_date" ]] || return 1
	if [[ "${fullrom_layout:-versioned}" != "flat" ]]; then
		[[ -n "$release_previous_version" ]] || return 1
	fi
	[[ -n "$device" ]] || return 1
	installed=$(fullrom_installed_yyyymmdd) || return 0
	[[ "$installed" != "$release_previous_date" ]]
}

########################################
# Session Logging                      #
########################################

: "${MRCBX_LOG:=/tmp/mrchromebox.log}"

# Initialize session log after supporting scripts are sourced
function session_log_init() {
	diagnostic_report_set log.path "$MRCBX_LOG"
	{
		echo "=== session_log_init: supporting scripts loaded ==="
		echo "script_date: ${script_date:-unknown}"
		echo
	} >> "$MRCBX_LOG" 2>/dev/null || true
}

# Write a section banner to the session log
function log_section() {
	[[ -n "$MRCBX_LOG" ]] || return 0
	{
		echo "=== $* ==="
	} >> "$MRCBX_LOG" 2>/dev/null || true
}

# Log function entry (call as first line of action functions)
function log_fn() {
	[[ -n "$MRCBX_LOG" ]] || return 0
	{
		echo ">> ${FUNCNAME[1]}"
	} >> "$MRCBX_LOG" 2>/dev/null || true
}

# Append a captured command transcript to the session log
function _log_command() {
	local rc="$1" cmd="$2" output_file="$3"
	[[ -n "$MRCBX_LOG" ]] || return 0
	{
		echo "=== ${cmd} ==="
		if [[ -n "$output_file" && -f "$output_file" ]]; then
			cat "$output_file"
		fi
		echo "=== exit ${rc} ==="
		echo
	} >> "$MRCBX_LOG" 2>/dev/null || true
}

# Run a command quietly on the terminal, capturing output in the session log
function run_quiet() {
	local rc=0
	local cmd_output
	cmd_output=$(mktemp /tmp/mrcbx-cmd.XXXXXX) || cmd_output=""

	if [[ -n "$cmd_output" ]]; then
		"$@" > "$cmd_output" 2>&1
		rc=$?
	else
		"$@" >/dev/null 2>&1
		rc=$?
	fi

	_log_command "$rc" "$*" "$cmd_output"
	rm -f "$cmd_output"
	return "$rc"
}

# Run flashrom, capturing output in the session log and /tmp/flashrom.log
function run_flashrom() {
	local rc=0
	rm -f /tmp/flashrom.log
	# Match legacy ${flashromcmd} ... > /tmp/flashrom.log word-splitting
	# shellcheck disable=SC2086
	$* > /tmp/flashrom.log 2>&1
	rc=$?
	_log_command "$rc" "$*" /tmp/flashrom.log
	return "$rc"
}

# Write a firmware image with flashrom.
# Uses flashrom_params when set (e.g. --ifd -i bios). On ChromeOS/ChromiumOS
# Intel without IFD, tries -i BIOS then -i SI_BIOS — older flashrom resolves -i
# against either the chip or write-file FMAP, and those names differ.
# Appends each attempt to /tmp/flashrom.log. Args: <image> [log_label]
function flashrom_write_image() {
	local img="$1"
	local label="${2:-write}"
	local supports_o=false
	local rc=1
	local params
	local -a params_list

	if ${flashromcmd} -V -o /dev/null > /dev/null 2>&1; then
		supports_o=true
	fi

	if [[ -n "$flashrom_params" ]]; then
		params_list=("$flashrom_params")
	elif [[ "$isIntel" = true ]] && { [[ "$isChromeOS" = true ]] || [[ "$isChromiumOS" = true ]]; }; then
		params_list=("-i BIOS" "-i SI_BIOS")
	else
		params_list=("")
	fi

	for params in "${params_list[@]}"; do
		{
			echo "=== ${label}: writing ${img} (${params:-full chip}) ==="
			date
		} >> /tmp/flashrom.log

		if [[ "$supports_o" = true ]]; then
			rm -f /tmp/flashrom-attempt.log
			# shellcheck disable=SC2086
			run_quiet ${flashromcmd} ${params} ${noverify} -w "${img}" -o /tmp/flashrom-attempt.log
			rc=$?
			[[ -f /tmp/flashrom-attempt.log ]] && cat /tmp/flashrom-attempt.log >> /tmp/flashrom.log
		else
			# shellcheck disable=SC2086
			${flashromcmd} ${params} ${noverify} -w "${img}" >> /tmp/flashrom.log 2>&1
			rc=$?
			_log_command "$rc" "${flashromcmd} ${params} ${noverify} -w ${img}" /tmp/flashrom.log
		fi
		[[ "$rc" -eq 0 ]] && return 0
	done
	return "$rc"
}

# Run a command, log output, and return output for capture
function run_capture() {
	local output rc=0
	output=$("$@" 2>&1) || rc=$?
	{
		echo "=== $* ==="
		echo "$output"
		echo "=== exit ${rc} ==="
		echo
	} >> "$MRCBX_LOG" 2>/dev/null || true
	echo "$output"
	return "$rc"
}

########################################
# Device Detection Functions           #
########################################

# List all available USB devices with vendor/model info
function list_usb_devices() {
	# Enumerate USB-backed block devices via lsblk TRAN field
	lsblk -dnpo NAME,TRAN 2>/dev/null | awk '$2=="usb"{print $1}' > /tmp/usb_block_devices
	# Fallback: none -> try sysfs heuristic (older systems without TRAN)
	if [ ! -s /tmp/usb_block_devices ]; then
		stat -c %N /sys/block/sd* 2>/dev/null | grep usb | cut -f1 -d ' ' \
			| sed "s/[']//g;s|/sys/block|/dev|" > /tmp/usb_block_devices
	fi
	mapfile -t usb_devs < /tmp/usb_block_devices
	[ ${#usb_devs[@]} -gt 0 ] || return 1
	
	echo -e "\nDevices available:\n"
	usb_device_count=0
	for dev in "${usb_devs[@]}"
	do
		((usb_device_count+=1))
	# Resolve base device name for sysfs
	dev_base=$(basename "${dev}")
	# Read vendor/model from sysfs (most reliable)
	vendor=$(sed 's/^ *//;s/ *$//' "/sys/block/${dev_base}/device/vendor" 2>/dev/null)
	model=$(sed 's/^ *//;s/ *$//' "/sys/block/${dev_base}/device/model" 2>/dev/null)
	# Fallbacks for vendor/model
	if [ -z "${vendor}" ] || [ -z "${model}" ]; then
		# Try lsblk fields
		[ -z "${vendor}" ] && vendor=$(lsblk -dno VENDOR "${dev}" 2>/dev/null)
		[ -z "${model}" ] && model=$(lsblk -dno MODEL "${dev}" 2>/dev/null)
		# Try udevadm properties as last resort
		if [ -z "${vendor}" ] || [ -z "${model}" ]; then
			dev_info=$(udevadm info --query=property --name="${dev}" 2>/dev/null)
			[ -z "${vendor}" ] && vendor=$(echo "$dev_info" | grep "^ID_VENDOR=" | cut -d'=' -f2)
			[ -z "${model}" ] && model=$(echo "$dev_info" | grep "^ID_MODEL=" | cut -d'=' -f2)
		fi
	fi
	# Normalize whitespace: trim ends and squeeze internal spaces
	vendor=$(echo -n "${vendor}" | sed 's/^\s\+//;s/\s\+$//' | tr -s ' ')
	model=$(echo -n "${model}" | sed 's/^\s\+//;s/\s\+$//' | tr -s ' ')
	# Determine size (bytes -> human GB with 1 decimal)
	bytes=$(lsblk -dnbo SIZE "${dev}" 2>/dev/null)
	if [ -z "${bytes}" ]; then
		sectors=$(cat "/sys/block/${dev_base}/size" 2>/dev/null)
		if [ -n "${sectors}" ]; then
			bytes=$((sectors * 512))
		fi
	fi
	if [ -n "${bytes}" ] && [ "${bytes}" -gt 0 ] 2>/dev/null; then
		# Use awk for floating point division
		sz=$(awk -v b="${bytes}" 'BEGIN { printf "%.1f GB", b/1024/1024/1024 }')
	else
		sz=""
	fi
		label=""
		[ -n "${vendor}" ] && label="${vendor}"
		if [ -n "${model}" ]; then
			if [ -n "${label}" ]; then
				label="${label} ${model}"
			else
				label="${model}"
			fi
		fi
		echo -n "$usb_device_count)"
		[ -n "${label}" ] && echo -n " ${label}"
		[ -n "${sz}" ] && echo -e " (${sz})" || echo -e ""
	done
	echo -e ""
}

# Prompt for a USB block device. Sets usb_device; optionally mounts at /tmp/usb.
# mount_mode: rw, ro (default), or none (select only).
# Returns 0 on success, 1 if no devices, 2 if mount failed.
function select_usb_device() {
	local connect_prompt="$1"
	local select_prompt="$2"
	local mount_mode="${3:-ro}"

	if [[ -n "$connect_prompt" ]]; then
		echo -e ""
		read -rep "$connect_prompt "
	fi
	if ! list_usb_devices; then
		return 1
	fi
	usb_dev_index=""
	while [[ -z "$usb_dev_index" || $usb_dev_index -lt 1 || $usb_dev_index -gt $usb_device_count ]]; do
		read -rep "$select_prompt " usb_dev_index
		if [[ -z "$usb_dev_index" || $usb_dev_index -lt 1 || $usb_dev_index -gt $usb_device_count ]]; then
			echo -e "Error: Invalid option selected; enter a number from the list above."
		fi
	done
	usb_device="${usb_devs[${usb_dev_index}-1]}"
	if [[ "$mount_mode" = none ]]; then
		return 0
	fi
	run_quiet mkdir /tmp/usb
	if [[ "$mount_mode" = rw ]]; then
		if ! run_quiet mount -o rw "${usb_device}" /tmp/usb; then
			if ! run_quiet mount -o rw "${usb_device}1" /tmp/usb; then
				run_quiet rmdir /tmp/usb
				return 2
			fi
		fi
	else
		if ! run_quiet mount "${usb_device}" /tmp/usb; then
			if ! run_quiet mount "${usb_device}1" /tmp/usb; then
				run_quiet rmdir /tmp/usb
				return 2
			fi
		fi
	fi
	return 0
}

# List firmware files on the mounted USB (/tmp/usb) and prompt by number.
# $1: header text. $2: optional extra case-insensitive glob (e.g. '*.zip').
# Sets usb_firmware_file to the full path. Returns 1 if no files found.
function select_usb_firmware_file() {
	local header="$1"
	local extra_glob="${2:-}"
	local -a fw_files
	local i fw_index=""

	if [[ -n "$extra_glob" ]]; then
		mapfile -t fw_files < <(find /tmp/usb -maxdepth 1 -type f \
			\( -iname '*.rom' -o -iname '*.bin' -o -iname "$extra_glob" \) 2>/dev/null | sort)
	else
		mapfile -t fw_files < <(find /tmp/usb -maxdepth 1 -type f \
			\( -iname '*.rom' -o -iname '*.bin' \) 2>/dev/null | sort)
	fi
	[[ ${#fw_files[@]} -gt 0 ]] || return 1

	echo_yellow "\n${header}\n"
	for i in "${!fw_files[@]}"; do
		echo "$((i + 1))) $(basename "${fw_files[$i]}")"
	done
	echo -e ""
	while true; do
		read -rep "Enter the number for the firmware file to use: " fw_index
		if [[ "$fw_index" =~ ^[0-9]+$ ]] && (( fw_index >= 1 && fw_index <= ${#fw_files[@]} )); then
			break
		fi
		echo -e "Error: Invalid option selected; enter a number from the list above."
	done
	usb_firmware_file="${fw_files[$((fw_index - 1))]}"
	return 0
}

########################################
# Tool Management Functions            #
########################################

# Download and setup cbfstool utility if not present
function get_cbfstool() {
	if [ ! -f "${cbfstoolcmd}" ]; then
		(
			cd "$(dirname "${cbfstoolcmd}")"
			#echo_yellow "Downloading cbfstool utility"
			util_file=""
			if [[ "$isMusl" = true ]]; then
				util_file="cbfstool-musl.tar.gz"
			else
				util_file="cbfstool.tar.gz"
			fi
			if ! ${CURL} -sLo "cbfstool.tar.gz" "${util_source}${util_file}"; then
				echo_red "Error downloading cbfstool; cannot proceed."
				return 1
			fi
			if ! tar -zxf cbfstool.tar.gz --no-same-owner; then
				echo_red "Error extracting cbfstool; cannot proceed."
				return 1
			fi
			#set +x
			chmod +x cbfstool
		) || return 1
	fi
}

# Download and setup flashrom utility if not present
function get_flashrom() {
	local flashrom_help=""

	if [ ! -f "${flashromcmd}" ]; then
		(
			cd "$(dirname "${flashromcmd}")"
			util_file=""
			if [[ "$isChromeOS" = true ]]; then
				#needed to avoid dependencies not found on older ChromeOS
				util_file="flashrom_old.tar.gz"
			else
				if [[ "$isMusl" = true ]]; then
					util_file="flashrom-musl.tar.gz"
				else
					util_file="flashrom_ups_int_20260927.tar.gz"
				fi
			fi
			if ! ${CURL} -sLo "flashrom.tar.gz" "${util_source}${util_file}"; then
				echo_red "Error downloading flashrom; cannot proceed."
				return 1
			fi
			if ! tar -zxf flashrom.tar.gz --no-same-owner; then
				echo_red "Error extracting flashrom; cannot proceed."
				return 1
			fi
			#set +x
			chmod +x flashrom
		) || return 1
	fi

	# Verify flashrom runs; catch glibc/loader mismatches before setup continues
	if ! flashrom_help=$(${flashromcmd} -h 2>&1); then
		echo_red "\nDownloaded flashrom cannot run on this system:"
		echo_red "$flashrom_help"
		if echo "$flashrom_help" | grep -qiE 'GLIBC_|version .+ not found|error while loading shared libraries|cannot execute binary|No such file or directory'; then
			echo_red "\nYour OS libraries are too old for the bundled flashrom.
Live-boot a current Linux distro (eg Ubuntu 24.04+) and run this script again."
		fi
		return 1
	fi
	#check if flashrom supports --noverify-all
	if echo "$flashrom_help" | grep -q "noverify-all" ; then
		export noverify="-N"
	else
		export noverify="-n"
	fi
	# append programmer type
	[[ "$isChromeOS" = false ]] && flashrom_programmer="${flashrom_programmer} --use-first-chip"
	flashromcmd="${flashromcmd} ${flashrom_programmer}"

}

# Download and setup gbb_utility if not present
function get_gbb_utility() {
	if [ ! -f "${gbbutilitycmd}" ]; then
		(
			cd "$(dirname "${gbbutilitycmd}")"
			util_file=""
			if [[ "$isMusl" = true ]]; then
				util_file="gbb_utility-musl.tar.gz"
			else
			util_file="gbb_utility.tar.gz"
			fi
			if ! ${CURL} -sLo "gbb_utility.tar.gz" "${util_source}${util_file}"; then
				echo_red "Error downloading gbb_utility; cannot proceed."
				return 1
			fi
			if ! tar -zxf gbb_utility.tar.gz --no-same-owner; then
				echo_red "Error extracting gbb_utility; cannot proceed."
				return 1
			fi
			#set +x
			chmod +x gbb_utility
		) || return 1
	fi
}

# Download and setup ectool utility if not present
function get_ectool() {
	# Regardless if running under ChromeOS or Linux, can put ectool
	# in same place as cbfstool
	ectoolcmd="$(dirname "${cbfstoolcmd}")/ectool"
	if [ ! -f "${ectoolcmd}" ]; then
		(
			cd "$(dirname "${ectoolcmd}")"
			if ! ${CURL} -sLO "${util_source}ectool.tar.gz"; then
				echo_red "Error downloading ectool; cannot proceed."
				return 1
			fi
			if ! tar -zxf ectool.tar.gz --no-same-owner; then
				echo_red "Error extracting ectool; cannot proceed."
				return 1
			fi
			#set +x
			chmod +x ectool
		) || return 1
	fi
	return 0
}

# Download and setup tpmc utility if not present
function get_tpmc() {
	# Regardless if running under ChromeOS or Linux, can put tpmc
	# in same place as cbfstool
	tpmccmd="$(dirname "${cbfstoolcmd}")/tpmc"
	if [ ! -f "${tpmccmd}" ]; then
		(
			cd "$(dirname "${tpmccmd}")"
			if ! ${CURL} -sLO "${util_source}tpmc.tar.gz"; then
				echo_red "Error downloading tpmc; cannot proceed."
				return 1
			fi
			if ! tar -zxf tpmc.tar.gz --no-same-owner; then
				echo_red "Error extracting tpmc; cannot proceed."
				return 1
			fi
			#set +x
			chmod +x tpmc
		) || return 1
	fi
	return 0
}

########################################
# Diagnostic Report Functions          #
########################################

# Save diagnostic report for troubleshooting
# Save diagnostic report to temporary file
function diagnostic_report_save() {
	(
		echo "mrchromebox firmware-util diagnostic report"
		date
		echo
		for key in "${!diagnostic_report_data[@]}"; do
		echo "[$key]"
		echo "${diagnostic_report_data[$key]}"
		echo
		done
	) > /tmp/mrchromebox_diag.txt
}

# Set diagnostic report data for given key
function diagnostic_report_set() {
	declare -gA diagnostic_report_data
	local key="$1"
	shift
	diagnostic_report_data[$key]="$*"
}

########################################
# Main Setup and Initialization        #
########################################

# Return 0 if a Mains adapter is online, or the device has no battery
function ac_power_connected() {
	local ps type online
	local have_battery=false

	for ps in /sys/class/power_supply/*; do
		[[ -r "$ps/type" ]] || continue
		type=$(cat "$ps/type" 2>/dev/null)
		[[ "$type" = Battery ]] && have_battery=true
		if [[ "$type" = Mains ]]; then
			online=$(cat "$ps/online" 2>/dev/null)
			[[ "$online" = 1 ]] && return 0
		fi
	done

	[[ "$have_battery" = true ]] && return 1
	return 0
}

# Warn if running on battery and wait for Enter to continue
function warn_if_no_ac_power() {
	ac_power_connected && return 0
	echo_yellow "\nWARNING: AC power is not connected."
	echo_yellow "Connect the charger before flashing firmware."
	read -rep "Press [Enter] to continue "
}

# Perform preliminary setup and validation
function prelim_setup()
{
	log_fn
	# Must run as root
	[ "$(whoami)" = "root" ] || die "You need to run this script with sudo; use 'sudo bash <script name>'"

	# Recommend AC power before any firmware or TPM work
	warn_if_no_ac_power
	
	# Can't run from a VM/container
	[[ "$(cat /etc/hostname 2>/dev/null)" = "penguin" ]] && die "This script cannot be run from a ChromeOS Linux container;
you must use a VT2 terminal as directed per https://mrchromebox.tech/#fwscript"
	
	#must be x86_64
	[ "$(uname -m)"  = 'x86_64' ] \
		|| die "This script only supports 64-bit OS on x86_64-based devices; ARM devices are not supported."
	
	#check for required tools
	if ! command -v which > /dev/null 2>&1; then
		echo_red "Required package 'which' not found; cannot continue.  Please install and try again."
		return 1
	fi
	if ! which dmidecode > /dev/null 2>&1; then
		echo_red "Required package 'dmidecode' not found; cannot continue.  Please install and try again."
		return 1
	fi
	if ! which tar > /dev/null 2>&1; then
		echo_red "Required package 'tar' not found; cannot continue.  Please install and try again."
		return 1
	fi
	if ! which md5sum > /dev/null 2>&1; then	
		echo_red "Required package 'md5sum' not found; cannot continue.  Please install and try again."
		return 1
	fi
	if ! which sha1sum > /dev/null 2>&1; then
		echo_red "Required package 'sha1sum' not found; cannot continue.  Please install and try again."
		return 1
	fi
	
	#get device name
	if ! device=$(dmidecode -s system-product-name | tr '[:upper:]' '[:lower:]' | sed 's/ /_/g' | awk 'NR==1{print $1}'); then
		device=""
	fi
	diagnostic_report_set dmidecode.device "$device"
	if [[ -z "$device" ]]; then
		echo_red "Unable to determine Chromebox/book model; cannot continue."
		echo_red "It's likely you are using an unsupported ARM-based ChromeOS device,
only x86_64-based devices are supported at this time."
		echo_red "Please note that WSL (Windows Subsystem for Linux) is not supported and NEVER will.
Run this from a Linux Live USB instead."
		return 1
	fi

	#start with a known good state
	cleanup

	#check if running under ChromeOS / ChromiumOS
	if [ -f /etc/lsb-release ]; then
		diagnostic_report_set lsb-release "$(cat /etc/lsb-release)"
		if ! grep -q "Chrome OS" /etc/lsb-release; then
			isChromeOS=false
		fi
		if grep -q "Chromium OS" /etc/lsb-release; then
			isChromiumOS=true
		fi
	else
		isChromeOS=false
		isChromiumOS=false
	fi

	if [[ "$isChromeOS" = true || "$isChromiumOS" = true ]]; then
		#disable power mgmt
		run_quiet initctl stop powerd
		# try to mount p12 as /tmp/boot
		rootdev=$(rootdev -d -s)
		# Determine partition prefix based on device type
		if [[ "${rootdev}" =~ (mmcblk|nvme) ]]; then
			part_pfx="p"
		else
			part_pfx=""
		fi
		part_num="${part_pfx}12"
		export boot_mounted=false
		if mount | grep -q "${rootdev}""${part_num}"; then
			boot_mounted=true
		else
			#mount boot
			run_quiet mkdir /tmp/boot
			run_quiet mount "$(rootdev -d -s)""${part_num}" /tmp/boot && boot_mounted=true
		fi
		#set cmds
		#check if we need to use a newer flashrom which supports output to log file (-o)
		flashromcmd=$(which flashrom)
		if ! ${flashromcmd} -V -o /dev/null > /dev/null 2>&1 || [[ -d /sys/firmware/efi ]]; then
			flashromcmd=/usr/local/bin/flashrom
		fi
		cbfstoolcmd=/usr/local/bin/cbfstool
		gbbutilitycmd=$(which gbb_utility)
	else
		#set cmds
		flashromcmd=/tmp/flashrom
		cbfstoolcmd=/tmp/cbfstool
		gbbutilitycmd=/tmp/gbb_utility
	fi

	#check if running on a musl system
	ldd /bin/sh 2>/dev/null | grep -q musl && isMusl=true

	#get required tools
	echo -e "\nDownloading required tools..."
	if ! get_cbfstool; then
		echo_red "Unable to download cbfstool utility; cannot continue"
		return 1
	fi
	if ! get_gbb_utility; then
		echo_red "Unable to download gbb_utility utility; cannot continue"
		return 1
	fi
	if ! get_flashrom; then
		echo_red "Unable to set up flashrom; cannot continue"
		return 1
	fi

	# unload Intel SPI driver if loaded, causes issues with flashrom
	run_quiet rmmod spi_intel_platform
	run_quiet rmmod spi_intel_pci

	# Secure Boot blocks flashrom reads on Intel; check before probing the chip
	secureBoot=false
	if efi_secure_boot_enabled; then
		secureBoot=true
	fi
	diagnostic_report_set secureBoot "$secureBoot"
	if [[ "$secureBoot" = true ]]; then
		echo_yellow "\nWARNING: Secure Boot is enabled.\n
Secure Boot prevents the OS (including this script) from accessing the firmware.
Reboot, enter the firmware setup menu, disable Secure Boot, then run this script again."
		read -rep "Press Y (then enter) to reboot now, or just press enter to exit. "
		if [[ "$REPLY" =~ ^[Yy]$ ]]; then
			echo_green "\nRebooting in 5s"
			if ! reboot 2>/dev/null; then
				systemctl reboot -i
			fi
			die
		fi
		exit 0
	fi

	# Probe only: further flashrom ops can hang if BIOS Lock / SMM protection is on
	smmBiosProtect=false
	smm_probe_out=$(run_capture ${flashromcmd})
	if echo "$smm_probe_out" | grep -q "BIOS region SMM protection is enabled"; then
		smmBiosProtect=true
	fi
	diagnostic_report_set smmBiosProtect "$smmBiosProtect"
	if [[ "$smmBiosProtect" = true ]]; then
		echo_yellow "\nWARNING: BIOS Lock is enabled.\n
Firmware access from the OS (including this script) is blocked and may hang.
Reboot, enter the firmware setup menu, disable BIOS Lock, then run this script again."
		read -rep "Press Y (then enter) to reboot now, or just press enter to exit. "
		if [[ "$REPLY" =~ ^[Yy]$ ]]; then
			echo_green "\nRebooting in 5s"
			if ! reboot 2>/dev/null; then
				systemctl reboot -i
			fi
			die
		fi
		echo
		exit 0
	fi

	spiPrProtect=false
	if intel_pr_gpr_locked "$smm_probe_out"; then
		spiPrProtect=true
	fi
	diagnostic_report_set spiPrProtect "$spiPrProtect"
	if [[ "$spiPrProtect" = true ]]; then
		echo_yellow "\nWARNING: Intel SPI protected ranges (PR0/GPR0) cover the stock read-only firmware.\n
UEFI Full ROM, restoring stock firmware, and changing GBB flags or the HWID will fail until hardware write-protect is disabled and you reboot.\n
RW_LEGACY firmware does not modify that range and can be used with hardware write-protect enabled.\n"
		read -rep "Press enter to continue. "
	fi

	#check WP state
	echo -e "\nChecking WP state..."
	wp_status_out=$(run_capture ${flashromcmd} --wp-status)
	if echo "$wp_status_out" | grep -qiE 'enabled|protection mode: hardware'; then
		swWp="enabled"
	else
		swWp="disabled"
	fi
	run_quiet ${flashromcmd} --wp-disable
	[[ $? -ne 0 && $swWp = "enabled" ]] && wpEnabled=true
	[[ ${swWp} = "enabled" ]] && run_quiet ${flashromcmd} --wp-enable
	diagnostic_report_set wpEnabled "$wpEnabled"
	diagnostic_report_set swWp "$swWp"

	# Ti50 AP RO verification: gsctool is ChromeOS-only
	ti50RoVerify=false
	if [[ "$isChromeOS" = true ]]; then
		if ! command -v gsctool >/dev/null 2>&1; then
			echo_yellow "gsctool not found; skipping Ti50 AP RO verification check"
		elif ti50_ro_verification_enabled; then
			ti50RoVerify=true
		fi
	fi
	diagnostic_report_set ti50RoVerify "$ti50RoVerify"
	if [[ "$ti50RoVerify" = true ]]; then
		echo_yellow "\nWARNING: Ti50 RO verification is still on (AllowUnverifiedRo is not Always).
Do not disable software write-protect or flash Full ROM until you unlock the GSC and set AllowUnverifiedRo=always:
  sudo gsctool -a -o
  sudo gsctool -a -I AllowUnverifiedRo:always
Then press Power when asked.
See https://docs.mrchromebox.tech/docs/firmware/wp/disabling.html#using-gsctool-no-suzyqable"
		read -rep "Press enter to continue. "
	fi

	# disable SW WP and reboot if needed
	if [[ "$isChromeOS" = true && "${wpEnabled}" != "true" && "${swWp}" = "enabled" && "$ti50RoVerify" != true ]]; then
		echo_yellow "\nWARNING: your device currently has software write-protect enabled.\n
If you plan to flash the UEFI firmware, you must first disable it and reboot before flashing.
Would you like to disable software WP and reboot your device?"
		read -rep "Press Y (then enter) to disable software WP and reboot, or just press enter to skip and continue. "
		if [[ "$REPLY" =~ ^[Yy]$ ]]; then
			echo -e "\nDisabling software WP..."
			require_software_wp_clear strict \
				"\nError disabling software write-protect -- hardware WP is still enabled." \
				"\nError clearing software write-protect range." || return
			echo_green "\nSoftware WP disabled, rebooting in 5s"
			if ! reboot 2>/dev/null; then
				systemctl reboot -i
			fi
			die
		fi
	fi

	#get device firmware info
	echo -e "\nGetting device/system info..."
	flashrom_params=""
	flashrom_rc=1
	flashrom_has_ifd=false
	isIntel=false
	grep -q -i Intel /proc/cpuinfo && isIntel=true
	${flashromcmd} -h 2>&1 | grep -q -- '--ifd' && flashrom_has_ifd=true

	# Intel: prefer IFD BIOS-region access (FD/ME are typically host-locked).
	# Bundled Linux flashrom always supports --ifd; older ChromeOS flashrom may not.
	if [[ "$isIntel" = true && "$flashrom_has_ifd" = true ]]; then
		${flashromcmd} --ifd -i bios -r /tmp/bios.bin > /tmp/flashrom.log 2>&1
		flashrom_rc=$?
		_log_command "$flashrom_rc" "${flashromcmd} --ifd -i bios -r /tmp/bios.bin" /tmp/flashrom.log
		[[ "$flashrom_rc" -eq 0 ]] && flashrom_params="--ifd -i bios"
	fi
	# Non-IFD read: non-Intel, or ChromeOS when IFD is unavailable/failed.
	# Non-ChromeOS Intel must succeed via IFD (no fallback).
	# Intel stock ChromeOS uses FMAP region SI_BIOS; fall back to full-chip.
	if [[ "$flashrom_rc" -ne 0 ]] && { [[ "$isIntel" != true ]] || [[ "$isChromeOS" = true || "$isChromiumOS" = true ]]; }; then
		if [[ "$isIntel" = true ]]; then
			${flashromcmd} -i SI_BIOS -r /tmp/bios.bin > /tmp/flashrom.log 2>&1
			flashrom_rc=$?
			_log_command "$flashrom_rc" "${flashromcmd} -i SI_BIOS -r /tmp/bios.bin" /tmp/flashrom.log
		fi
		if [[ "$flashrom_rc" -ne 0 ]]; then
			${flashromcmd} -r /tmp/bios.bin > /tmp/flashrom.log 2>&1
			flashrom_rc=$?
			_log_command "$flashrom_rc" "${flashromcmd} -r /tmp/bios.bin" /tmp/flashrom.log
		fi
	fi
	
	if [[ "$flashrom_rc" -ne 0 ]]; then
		echo_red "\nFlashrom is unable to read current firmware; cannot continue:"
		if [ -f /tmp/flashrom.log ]; then
			cat /tmp/flashrom.log
			echo ""
		fi
		if [[ -n "$MRCBX_LOG" ]]; then
			echo_red "Session log: ${MRCBX_LOG}"
		fi
		echo_red "You may need to add 'iomem=relaxed' to your kernel parameters,
or try running from a Live USB with a more permissive kernel (eg, Ubuntu 23.04+)."
		return 1;
	fi

	# Sanity-check the read image has a usable CBFS/FMAP
	# Default region is COREBOOT; older Chromebooks use BOOT_STUB instead
	${cbfstoolcmd} /tmp/bios.bin print > /tmp/cbfs-print.log 2>&1
	cbfs_rc=$?
	_log_command "$cbfs_rc" "${cbfstoolcmd} /tmp/bios.bin print" /tmp/cbfs-print.log
	if [[ "$cbfs_rc" -ne 0 ]]; then
		${cbfstoolcmd} /tmp/bios.bin print -r BOOT_STUB > /tmp/cbfs-print.log 2>&1
		cbfs_rc=$?
		_log_command "$cbfs_rc" "${cbfstoolcmd} /tmp/bios.bin print -r BOOT_STUB" /tmp/cbfs-print.log
	fi
	if [[ "$cbfs_rc" -ne 0 ]]; then
		echo_red "\nFirmware read succeeded but the image is not a valid CBFS/FMAP; cannot continue:"
		if [ -f /tmp/cbfs-print.log ]; then
			cat /tmp/cbfs-print.log
			echo ""
		fi
		if [[ -n "$MRCBX_LOG" ]]; then
			echo_red "Session log: ${MRCBX_LOG}"
		fi
		echo_red "The SPI flash contents could not be read correctly.
You may need to add 'iomem=relaxed' to your kernel parameters,
or try running from a Live USB with a more permissive kernel (eg, Ubuntu 23.04+)."
		return 1
	fi

	# FMAP layout used for region checks / flashrom -i fallbacks
	${cbfstoolcmd} /tmp/bios.bin layout -w > /tmp/layout 2>/dev/null
	# Without IFD, ChromeOS writes try -i BIOS then -i SI_BIOS (flashrom_write_image).
	if [[ "$isIntel" = true && -z "$flashrom_params" ]] && { [[ "$isChromeOS" = true ]] || [[ "$isChromiumOS" = true ]]; }; then
		diagnostic_report_set flashrom_params "(try -i BIOS, -i SI_BIOS)"
	else
		diagnostic_report_set flashrom_params "${flashrom_params:-"(none)"}"
	fi
	# firmware date/version
	fwVer=$(dmidecode -s bios-version)
	fwVer="${fwVer#"${fwVer%%[![:space:]]*}"}"  # Remove leading whitespace
	fwVer="${fwVer%"${fwVer##*[![:space:]]}"}"  # Remove trailing whitespace
	fwVendor=$(dmidecode -s bios-vendor)
	# Workaround for ChromeOS devices booting Linux via RWL showing no BIOS version
	[[ -z "$fwVer" && "$fwVendor" = "coreboot" ]] && fwVer="Google_Unknown"
	fwDate=$(dmidecode -s bios-release-date)
	diagnostic_report_set fwVer "$fwVer"
	diagnostic_report_set fwDate "$fwDate"

	# check firmware type
	if [[ "$fwVer" = "Google_"* ]]; then
		# stock firmware
		isStock=true
		firmwareType="Stock ChromeOS"
		# check BOOT_STUB
		if grep -q "'BOOT_STUB'" /tmp/layout 2>/dev/null; then
			if ! ${cbfstoolcmd} /tmp/bios.bin print -r BOOT_STUB 2>/dev/null | grep -e "vboot" >/dev/null 2>&1 ; then
				[[ "${device^^}" != "LINK" ]] && firmwareType="Stock w/modified BOOT_STUB"
			fi
		fi
		# check RW_LEGACY
		if ${cbfstoolcmd} /tmp/bios.bin print -r RW_LEGACY 2>/dev/null | grep -e "payload" -e "altfw" >/dev/null 2>&1 ; then
			firmwareType="Stock ChromeOS w/RW_LEGACY"
		fi
	else
		# non-stock firmware
		isStock=false
		isFullRom=true
		if [[ -d /sys/firmware/efi ]]; then
			isUEFI=true
			firmwareType="Full ROM / UEFI"
		else
			firmwareType="Full ROM / Legacy"
		fi
	fi

	diagnostic_report_set firmwareType "$firmwareType"

	# Get/set HWID, boardname, device
	if echo "$firmwareType" | grep -q -e "Stock"; then
		if [[ "$isChromeOS" = true && ! -d /sys/firmware/efi ]]; then
			# Stock ChromeOS
			_hwid=$(crossystem hwid)
		else
			# Stock + RW_LEGACY: read HWID from GBB
			_hwid=$($gbbutilitycmd --get --hwid /tmp/bios.bin | sed -E 's/hardware_id: //g')
		fi
		_hwid=$(echo "$_hwid" | sed -E 's/X86//g' | sed -E 's/ *$//g')
		boardName=$(echo "${_hwid^^}" | cut -f1 -d '-' | cut -f1 -d ' ')
		device=${boardName,,}
	else
		_hwid=${device^^}
		boardName=${device^^}
	fi

	diagnostic_report_set _hwid "$_hwid"
	diagnostic_report_set boardName "$boardName"

	# get device info from database
	if get_device_info "$_hwid"; then
		deviceCpuType=$(get_cpu_type "$_hwid")
		deviceCpuTypeName=$(get_cpu_type_name "$deviceCpuType")
		deviceDesc=$(get_device_description "$_hwid")
		deviceOverride=$(get_device_override "$_hwid")
		if [[ -n "$deviceOverride" ]]; then
			device="$deviceOverride"
		fi
	else
		deviceCpuType="UNK"
		deviceCpuTypeName="(unrecognized)"
		deviceDesc="Unrecognized Device"
		isUnsupported=true
		hasUEFIoption=false
	fi
		
	diagnostic_report_set device "$device"
	diagnostic_report_set device.override "$deviceOverride"
	diagnostic_report_set deviceDesc "$deviceDesc"
	diagnostic_report_set deviceCpuType.id "$deviceCpuType"
	diagnostic_report_set deviceCpuType.Name "$deviceCpuTypeName"
	diagnostic_report_set hasUEFIoption "$hasUEFIoption"
	diagnostic_report_set isUnsupported "$isUnsupported"
}

########################################
# Cleanup Function                     #
########################################

# Clean up temporary files and mounts
function cleanup()
{
	# unmount p12 if mounted
	run_quiet umount /tmp/boot
}
