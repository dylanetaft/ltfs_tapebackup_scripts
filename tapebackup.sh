#!/bin/sh
set -e
TAPE_PATH="/mnt/tape"
TAPE_DEV="/dev/sg5"
WORK_DIR="/mnt/coldstorage/tmp"
INDEX_DIR="/root/tapeindex"

# Only remove delta files; digests persist locally as epoch cache.
clear_work_deltas() {
	rm -f -- "${WORK_DIR}"/*.delta
}

get_snap_name() {
	lvpath=$1
	case "$lvpath" in
		*/*)
			vg="${lvpath%/*}"
			lv="${lvpath#*/}"
			if [ -z "$vg" ] || [ -z "$lv" ]; then
				echo "get_snap_name: empty vg or lv in '${lvpath}'" >&2
				exit 1
			fi
			;;
		*)
			echo "get_snap_name: invalid lvpath '${lvpath}' (expected vg/lv)" >&2
			exit 1
			;;
	esac
	snap_name=$(echo "${lvpath}" | tr '/' '_')_snap
	echo $snap_name
}

# Blake3 of a digest file (first field of b3sum output).
digest_b3() {
	b3sum --num-threads=1 "$1" | awk '{print $1}'
}

# Hash is the last _-separated field before the extension
# ({snap}_{b3}.digest or {snap}_{date}_{b3}.delta).
parse_hash_from_name() {
	base=${1##*/}
	base=${base%.*}
	echo "${base##*_}"
}

# True if basename is exactly {snap_name}_<64 hex>.digest
is_hashed_digest_name() {
	snap_name=$1
	base=$2
	echo "$base" | grep -Eq '_[0-9a-f]{64}\.digest$' || return 1
	hash=$(echo "$base" | grep -Eo '[0-9a-f]{64}\.digest$')
	hash=${hash%.digest}
	[ "$base" = "${snap_name}_${hash}.digest" ]
}

# First existing ${prefix}_<64 hex>.digest (prefix = dir/snap_name).
find_hashed_digest() {
	prefix=$1
	snap_name=${prefix##*/}
	for f in "${prefix}"_*.digest; do
		[ -f "$f" ] || continue
		base=${f##*/}
		is_hashed_digest_name "${snap_name}" "${base}" || continue
		echo "$f"
		return 0
	done
	return 1
}

mount_tape() {
	if mountpoint -q "${TAPE_PATH}"; then
		return 0
	fi

	ltfs -o devname="${TAPE_DEV}" -o capture_index -o eject -o sync_type=unmount -o iosched_backend=fcfs "${TAPE_PATH}" 
}
unmount_tape() {
	if mountpoint -q "${TAPE_PATH}"; then
		umount "${TAPE_PATH}"
		# Wait for LTFS process to finish writing index and schema files
		while pgrep -f "ltfs.*${TAPE_PATH}" >/dev/null 2>&1; do
			sleep 1
		done
		mv /tmp/ltfs/*.schema "${INDEX_DIR}" 
	fi
}
get_backup_type() {
	lvpath=$1
	fname=$(get_snap_name "${lvpath}")
	if [ -f "${TAPE_PATH}/${fname}.img" ] && find_hashed_digest "${TAPE_PATH}/${fname}" >/dev/null; then
		echo "diff"
	else
		echo "full"
	fi
}

backup_snapped_lv() {
	
	vg="${1}"
	origin="${2}"
	snap_name=$(get_snap_name "${vg}/${origin}")
	backuptype="${3}"
	snap_path="/dev/mapper/${vg}-${snap_name}"
	current_date=$(date +%m%d%Y)
	echo "Backing up ${snap_path} - ${backuptype}"
	if [ "$backuptype" = "diff" ]; then
		# Tape names the epoch; local is cache keyed by same basename.
		if ! tape_digest=$(find_hashed_digest "${TAPE_PATH}/${snap_name}"); then
			echo "No digest found on tape for ${snap_name}"
			exit 1
		fi
		digest_base=${tape_digest##*/}
		digest="${WORK_DIR}/${digest_base}"
		if [ ! -f "${digest}" ]; then
			cp "${tape_digest}" "${digest}"
		fi
		hash=$(parse_hash_from_name "${digest}")
		delta="${WORK_DIR}/${snap_name}_${current_date}_${hash}.delta"
		blocksync-fast -s "${snap_path}" \
		--digest="${digest}" \
		--make-delta -D "${delta}" \
		--progress
		cp "${delta}" "${TAPE_PATH}"
	elif [ "$backuptype" = "full" ]; then
		tmp_digest="${WORK_DIR}/${snap_name}.digest"
		img="${TAPE_PATH}/${snap_name}.img"
		blocksync-fast -s "${snap_path}" \
		-d "${img}" \
		--digest="${tmp_digest}" \
		-b 128K \
		--progress
		hash=$(digest_b3 "${tmp_digest}")
		digest="${WORK_DIR}/${snap_name}_${hash}.digest"
		mv "${tmp_digest}" "${digest}"
		cp "${digest}" "${TAPE_PATH}"
	else
		echo 'unknown backup type'
		exit 1
	fi

}

del_snap_lv() {
	vg="${1}"
	origin="${2}"
	snap_name=$(get_snap_name "${vg}/${origin}")
	if lvs "${vg}/${snap_name}" >/dev/null 2>&1 ; then
		#lvchange -an "${vg}/${snap_name}"
		lvremove -f $vg/$snap_name
		echo "removed ${vg}/${snap_name}"
	fi
}
snap_lv() {
	vg="${1}"
	origin="${2}"
	snap_name=$(get_snap_name "${vg}/${origin}")
	del_snap_lv "${vg}" "${origin}"
	#cow snapshot
	lvcreate --snapshot -l "5%ORIGIN" -n "${snap_name}" "${vg}/${origin}"
	#lvchange -ay -K "${vg}/${snap_name}"
	echo "created and activated lv"
}

backup_lv() {
	
	vg="${1}"
	origin="${2}"
	backup_type=$(get_backup_type "${vg}/${origin}")
	clear_work_deltas
	snap_lv "${vg}" "${origin}"
	backup_snapped_lv "${vg}" "${origin}" "${backup_type}"
	del_snap_lv "${vg}" "${origin}"
	clear_work_deltas

}

backup_loop() {
	mount_tape
	infile="${1}"
	while IFS= read -r line; do
		IFS=/ read -r p1 p2 <<-EOF
			$line
		EOF
		echo "${line} ${p1} ${p2}"
		backup_lv "${p1}" "${p2}"
	done < "${infile}"
	unmount_tape


}

if [ $# -ne 1 ]; then
	echo "Usage: tapebackup.sh listing.txt"
	exit 1 
fi

infile="${1}"
if [ ! -f "${infile}" ]; then
	echo "Listing TXT not valid"
	exit 1
fi
backup_loop "${infile}"
