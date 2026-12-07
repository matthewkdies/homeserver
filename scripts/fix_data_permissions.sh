#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# fix_data_permissions.sh
#
# Repairs ownership and POSIX/SGID permissions across the media & torrent data
# mounts (${DATA_DIR}, ${DATA2_DIR}, ${DATA3_DIR}).
#
# Architecture:
#   - Group ownership: plex_stack (GID 65536) across all media & torrent dirs
#   - Directory permissions: 2775 (drwxrwsr-x), so any new files/folders
#     created by any container automatically inherit group plex_stack
#   - File permissions: 0664 (-rw-rw-r--), so all containers in plex_stack can
#     read, write, and create atomic hardlinks under Linux fs.protected_hardlinks=1
#   - Excludes ${dir}/paperless (owned by paperless container user) and
#     Synology #recycle folders.
# -----------------------------------------------------------------------------

set -uo pipefail

if [ -f "/home/matthewkdies/.envvars" ]; then
	# shellcheck disable=SC1091
	. "/home/matthewkdies/.envvars"
fi

set_permissions() {
	local dirs=("$@")

	for dir in "${dirs[@]}"; do
		if [[ -d "${dir}" ]]; then
			echo "Checking ownership and permissions for directory: ${dir}"

			# Ensure top-level mount directory itself is plex:plex_stack and 2775
			chown plex:plex_stack "${dir}"
			chmod 2775 "${dir}"

			# 1. Media, transcode, usenet, and music directories -> plex:plex_stack
			for subdir in "${dir}/media" "${dir}/transcode" "${dir}/usenet" "${dir}/music"; do
				if [[ -d "${subdir}" ]]; then
					find "${subdir}" \( ! -user plex -o ! -group plex_stack \) -exec chown plex:plex_stack {} +
					find "${subdir}" -type d ! -perm 2775 -exec chmod 2775 {} +
					find "${subdir}" -type f ! -perm 0664 -exec chmod 0664 {} +
				fi
			done

			# 2. Torrents directory -> qbittorrent:plex_stack with 2775 dirs and 0664 files
			local torrents_dir="${dir}/torrents"
			if [[ -d "${torrents_dir}" ]]; then
				find "${torrents_dir}" \( ! -user qbittorrent -o ! -group plex_stack \) -exec chown qbittorrent:plex_stack {} +
				find "${torrents_dir}" -type d ! -perm 2775 -exec chmod 2775 {} +
				find "${torrents_dir}" -type f ! -perm 0664 -exec chmod 0664 {} +
			fi

			echo "Permissions verified/updated successfully for ${dir}"
		else
			echo "Warning: ${dir} does not exist or is not a directory." >&2
		fi
	done
}

set_permissions "${DATA_DIR}" "${DATA3_DIR}" "${DATA2_DIR}"
