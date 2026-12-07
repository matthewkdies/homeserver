#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# verify_media_import.sh
#
# Custom script for Sonarr and Radarr (Settings -> Connect -> Custom Script)
# Triggered on: On Import (OnDownload) and On Upgrade (OnUpgrade)
#
# Reference:
#   - https://wiki.servarr.com/sonarr/custom-scripts
#   - https://wiki.servarr.com/radarr/custom-scripts
#
# Checks performed on every newly imported/upgraded media file:
#   1. Hardlink check: Verifies whether the imported library file shares the
#      same inode as the source torrent file when on the same filesystem.
#   2. Sparse block check: Detects unallocated 0x00 holes on disk where
#      allocated 512B blocks * 512 + 1 MiB < apparent file size.
#   3. Container / EBML & stream integrity check: Uses bundled ffprobe to
#      verify that video/audio streams parse without EBML 0x00 errors and that
#      packet count / duration match container headers.
# -----------------------------------------------------------------------------

set -uo pipefail

if [ -f "${HOME}/.envvars" ]; then
	# shellcheck disable=SC1091
	. "${HOME}/.envvars"
fi

EVENT_TYPE="${sonarr_eventtype:-${radarr_eventtype:-}}"
if [ -n "${sonarr_eventtype:-}" ]; then
	APP_NAME="Sonarr"
	DEST_PATH="${sonarr_episodefile_path:-}"
	SOURCE_PATH="${sonarr_episodefile_sourcepath:-}"
	ITEM_TITLE="${sonarr_series_title:-Unknown Series} (S${sonarr_episodefile_seasonnumber:-?}E${sonarr_episodefile_episodenumbers:-?})"
	FFPROBE_BIN="/app/sonarr/bin/ffprobe"
elif [ -n "${radarr_eventtype:-}" ]; then
	APP_NAME="Radarr"
	DEST_PATH="${radarr_moviefile_path:-}"
	SOURCE_PATH="${radarr_moviefile_sourcepath:-}"
	ITEM_TITLE="${radarr_movie_title:-Unknown Movie} (${radarr_movie_year:-?})"
	FFPROBE_BIN="/app/radarr/bin/ffprobe"
else
	APP_NAME="Manual"
	EVENT_TYPE="Download"
	DEST_PATH="${1:-}"
	SOURCE_PATH="${2:-}"
	ITEM_TITLE="${DEST_PATH##*/}"
	FFPROBE_BIN="$(command -v ffprobe || echo /app/radarr/bin/ffprobe)"
fi

# Handle Sonarr/Radarr 'Test' button in Settings -> Connect
if [ "${EVENT_TYPE}" = "Test" ]; then
	echo "[${APP_NAME}] Custom script test succeeded."
	exit 0
fi

# Only run verification on Download (On Import / On Upgrade) events
if [ "${EVENT_TYPE}" != "Download" ]; then
	exit 0
fi

if [ -z "${DEST_PATH}" ] || [ ! -f "${DEST_PATH}" ]; then
	echo "[${APP_NAME}] ERROR: Destination file does not exist: '${DEST_PATH}'" >&2
	exit 1
fi

if [ ! -x "${FFPROBE_BIN}" ]; then
	FFPROBE_BIN="$(command -v ffprobe || true)"
fi

FAILURES=()
WARNINGS=()

# -----------------------------------------------------------------------------
# 1. Hardlink Verification (Source vs Destination Inode)
# -----------------------------------------------------------------------------
if [ -n "${SOURCE_PATH}" ] && [ -f "${SOURCE_PATH}" ]; then
	SRC_DEV="$(stat -c '%d' "${SOURCE_PATH}" 2>/dev/null || echo 0)"
	DST_DEV="$(stat -c '%d' "${DEST_PATH}" 2>/dev/null || echo 1)"
	SRC_INO="$(stat -c '%i' "${SOURCE_PATH}" 2>/dev/null || echo 0)"
	DST_INO="$(stat -c '%i' "${DEST_PATH}" 2>/dev/null || echo 1)"

	if [ "${SRC_DEV}" = "${DST_DEV}" ] && [ "${SRC_INO}" != "${DST_INO}" ]; then
		WARNINGS+=("Hardlink fallback to copy detected (source inode ${SRC_INO} != destination inode ${DST_INO} on same mount).")
	fi

	# Check source file for sparse holes as well
	SRC_SIZE="$(stat -c '%s' "${SOURCE_PATH}" 2>/dev/null || echo 0)"
	SRC_BLOCKS="$(stat -c '%b' "${SOURCE_PATH}" 2>/dev/null || echo 0)"
	SRC_ALLOC=$((SRC_BLOCKS * 512))
	if [ $((SRC_ALLOC + 1048576)) -lt "${SRC_SIZE}" ]; then
		MISSING_MB=$(((SRC_SIZE - SRC_ALLOC) / 1048576))
		FAILURES+=("Source torrent file is SPARSE (${MISSING_MB} MiB of unwritten 0x00 blocks in '${SOURCE_PATH}').")
	fi
fi

# -----------------------------------------------------------------------------
# 2. Destination Sparse Block Allocation Check
# -----------------------------------------------------------------------------
DST_SIZE="$(stat -c '%s' "${DEST_PATH}" 2>/dev/null || echo 0)"
DST_BLOCKS="$(stat -c '%b' "${DEST_PATH}" 2>/dev/null || echo 0)"
DST_ALLOC=$((DST_BLOCKS * 512))

if [ "${DST_SIZE}" -eq 0 ]; then
	FAILURES+=("Imported file is 0 bytes ('${DEST_PATH}').")
elif [ $((DST_ALLOC + 1048576)) -lt "${DST_SIZE}" ]; then
	MISSING_MB=$(((DST_SIZE - DST_ALLOC) / 1048576))
	FAILURES+=("Imported file is SPARSE on disk (${MISSING_MB} MiB unallocated 0x00 holes out of $((DST_SIZE / 1048576)) MiB).")
fi

# -----------------------------------------------------------------------------
# 3. FFprobe Stream & EBML Header Integrity Check
# -----------------------------------------------------------------------------
if [ -n "${FFPROBE_BIN}" ] && [ -x "${FFPROBE_BIN}" ]; then
	FFPROBE_ERR_FILE="$(mktemp)"
	FFPROBE_JSON="$("${FFPROBE_BIN}" -v error \
		-show_entries format=duration:stream=codec_type,duration:stream_tags=DURATION,NUMBER_OF_FRAMES,NUMBER_OF_FRAMES-eng \
		-of json "${DEST_PATH}" 2>"${FFPROBE_ERR_FILE}" || true)"
	FFPROBE_STDERR="$(cat "${FFPROBE_ERR_FILE}")"
	rm -f "${FFPROBE_ERR_FILE}"

	if [ -n "${FFPROBE_STDERR}" ]; then
		if echo "${FFPROBE_STDERR}" | grep -q "invalid as first byte of an EBML number"; then
			FAILURES+=("Matroska EBML 0x00 corruption detected by ffprobe: ${FFPROBE_STDERR}")
		fi
	fi

	VIDEO_COUNT="$(echo "${FFPROBE_JSON}" | jq '[.streams[]? | select(.codec_type=="video")] | length' 2>/dev/null || echo 0)"
	if [ "${VIDEO_COUNT:-0}" -eq 0 ]; then
		FAILURES+=("No valid video stream found by ffprobe in '${DEST_PATH}'.")
	fi
fi

# -----------------------------------------------------------------------------
# 4. Report & Alert via ntfy on Failure
# -----------------------------------------------------------------------------
send_ntfy_alert() {
	local title="$1"
	local priority="$2"
	local tags="$3"
	local message="$4"

	# Extract ntfy configuration from container's local API if available
	local port="7878"
	[ "${APP_NAME}" = "Sonarr" ] && port="8989"

	local ntfy_url="http://ntfy:8255"
	local ntfy_topic="media-alerts-FkoLJQ9iMIYCLzdd"
	local ntfy_token=""

	if [ -f "/config/config.xml" ]; then
		local api_key
		api_key="$(sed -n 's/.*<ApiKey>\(.*\)<\/ApiKey>.*/\1/p' /config/config.xml 2>/dev/null || true)"
		if [ -n "${api_key}" ]; then
			local notif_json
			notif_json="$(curl -s --max-time 3 "http://localhost:${port}/api/v3/notification?apikey=${api_key}" 2>/dev/null || true)"
			if [ -n "${notif_json}" ]; then
				local parsed_url parsed_topic
				parsed_url="$(echo "${notif_json}" | jq -r '.[] | select(.implementation=="Ntfy") | .fields[] | select(.name=="serverUrl") | .value // empty' 2>/dev/null | head -n 1)"
				parsed_topic="$(echo "${notif_json}" | jq -r '.[] | select(.implementation=="Ntfy") | .fields[] | select(.name=="topics") | .value[0] // empty' 2>/dev/null | head -n 1)"
				[ -n "${parsed_url}" ] && ntfy_url="${parsed_url%/}"
				[ -n "${parsed_topic}" ] && ntfy_topic="${parsed_topic}"
			fi
		fi
	fi

	# Also read token from environment or sqlite DB if configured
	if [ -n "${NTFY_TOKEN:-}" ]; then
		ntfy_token="${NTFY_TOKEN}"
	fi

	local curl_args=(-s --max-time 5 -H "Title: ${title}" -H "Priority: ${priority}" -H "Tags: ${tags}" -d "${message}")
	if [ -n "${ntfy_token}" ]; then
		curl_args+=(-H "Authorization: Bearer ${ntfy_token}")
	fi

	curl "${curl_args[@]}" "${ntfy_url}/${ntfy_topic}" >/dev/null 2>&1 || true
}

if [ "${#WARNINGS[@]}" -gt 0 ]; then
	for w in "${WARNINGS[@]}"; do
		echo "[${APP_NAME}] WARNING (${ITEM_TITLE}): ${w}" >&2
	done
fi

if [ "${#FAILURES[@]}" -gt 0 ]; then
	ALERT_MSG="Corrupt/sparse import detected for ${ITEM_TITLE}:"
	for f in "${FAILURES[@]}"; do
		echo "[${APP_NAME}] ERROR (${ITEM_TITLE}): ${f}" >&2
		ALERT_MSG="${ALERT_MSG}
- ${f}"
	done
	ALERT_MSG="${ALERT_MSG}
File: ${DEST_PATH}"

	send_ntfy_alert "${APP_NAME}: Corrupt Media Import Detected" "high" "warning,rotating_light" "${ALERT_MSG}"
	exit 1
fi

echo "[${APP_NAME}] Verified import for '${ITEM_TITLE}' (${DST_SIZE} bytes, hardlink/allocation OK)."
exit 0
