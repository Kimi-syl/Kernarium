#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Sent to the build host. Both modes are read-only.
set -euo pipefail
work=$1 tree=$2 producer=$3 sync=$4 stamp=$5 base=$6 id=$7 sdk=$8 mode=$9 number=${10} publisher=${11}
case "$mode" in launch | verify | observe) ;; *) exit 64 ;; esac
export GIT_NO_LAZY_FETCH=1 GIT_NO_REPLACE_OBJECTS=1 GIT_OPTIONAL_LOCKS=0 GIT_ALLOW_PROTOCOL=none GIT_TERMINAL_PROMPT=0
export LC_ALL=C
shopt -s nullglob
prefix=
home_dir=
producer_head_verified=0
producer_clean_verified=0
check() {
	local name=$1
	shift
	if "$@" >/dev/null 2>&1; then
		if [ "$mode" = observe ]; then printf 'PASS %s%s\n' "$prefix" "$name"; fi
	elif [ "$mode" = observe ]; then
		printf 'REFUSE %s%s\n' "$prefix" "$name"
	else
		printf 'preflight-refused check=%s\n' "$name"
		exit 1
	fi
}
absent() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
value() {
	local actual
	actual=$(cat -- "$1") && [ "$actual" = "$2" ]
}
head_is() {
	local actual
	if actual=$(git -C "$producer" rev-parse HEAD) && [ "$actual" = "$base" ]; then
		producer_head_verified=1
	else
		return 1
	fi
}
clean_producer() {
	local changes
	if changes=$(git -C "$producer" status --porcelain --untracked-files=all) && [ -z "$changes" ]; then
		producer_clean_verified=1
	else
		return 1
	fi
}
prepared_digest() {
	local actual
	actual=$(sha256sum -- "$work/stamp-prepared") && [ "${actual%% *}" = "$stamp" ]
}
free_disk() {
	local available
	available=$(df -Pk -- "$1" | awk 'NR==2 {print $4}') && [ "$available" -ge "$2" ]
}
home_path() {
	local actual
	if actual=$(getent passwd "$(id -u)" | cut -d: -f6) &&
		[[ $actual =~ ^(/[A-Za-z0-9._-]+)+$ ]] && [ -d "$actual" ]; then
		home_dir=$actual
	else
		return 1
	fi
}
publish_receipt() {
	printf 'run=%s id=%s n=72 rc=0\n' "$publisher" "$id" | cmp -s "$work/rel-$id/publish-receipt" -
}
publication_floor() {
	[ -n "${home_dir:-}" ] || return 1
	python3 -I -B - "$producer" "$base" "$work" "$home_dir/u6-build-work" <<'PY'
import json
import os
import stat
import subprocess
import sys
import types
from pathlib import Path

producer, revision, work, legacy = sys.argv[1:]
source = subprocess.check_output(
    ["git", "-C", producer, "show", revision + ":tools/android_instance.py"],
    stdin=subprocess.DEVNULL, timeout=30,
)
module = types.ModuleType("android_instance")
sys.modules[module.__name__] = module
exec(compile(source, "tools/android_instance.py", "exec"), module.__dict__)

def unique(items):
    result = dict(items)
    if len(result) != len(items):
        raise ValueError("duplicate publication field")
    return result

def children(path, optional=False):
    try:
        with os.scandir(path) as directory:
            return sorted(directory, key=lambda entry: entry.name)
    except FileNotFoundError:
        if optional and not os.path.lexists(path):
            return []
        raise

for root in dict.fromkeys((work, legacy)):
    for publication in children(root, optional=root != work):
        if not publication.name.startswith("rel-") or not publication.is_dir():
            continue
        for candidate in children(Path(publication.path) / "releases", optional=True):
            if not candidate.is_dir():
                continue
            receipt = Path(candidate.path) / "release-manifest.json"
            if not stat.S_ISREG(receipt.lstat().st_mode):
                raise ValueError("publication manifest is not a regular file")
            with receipt.open(encoding="utf-8") as stream:
                number = json.load(stream, object_pairs_hook=unique)["android"]["build_number"]
            # The host manifest reader, including its legacy numbers, expects
            # a positive JSON integer. In particular, bool is an int subclass.
            if type(number) is not int or number <= 0:
                raise ValueError("invalid publication build number")
            if module.build_order(number) > module.build_order(71):
                raise ValueError("publication already uses build 72 or newer")
PY
}
old_requests_absent() {
	local request
	for request in "${work%/*}"/{r36-proof-work/request-*,u6-build-work/accsoong-requests/request-tts2*}; do
		absent "$request" || return 1
	done
}
android=$producer/android/lineage-24
verify_source() {
	[ "$producer_head_verified" = 1 ] && [ "$producer_clean_verified" = 1 ] || return 1
	python3 -B "$android/tools/$1.py" --android-root "$android" --aosp-source "$tree" "${@:2}"
}

if [ "$mode" = verify ]; then
	check published-directory test -d "$work/rel-$id"
	check published-directory-unlinked test ! -L "$work/rel-$id"
	check published-receipt test -f "$work/rel-$id/publish-receipt"
	check published-receipt-unlinked test ! -L "$work/rel-$id/publish-receipt"
	check published-receipt-identity publish_receipt
	check published-digests test -s "$work/rel-$id/release.sha256"
else
	check release-destination absent "$work/rel-$id"
fi
check work-directory test -d "$work"
check tree-directory test -d "$tree"
check sdk-directory test -d "$sdk"
check sync-done value "$sync/sync.done" rc=0
check prep-done value "$work/u6-prep.done" rc=0
check build-done value "$work/u6-build.done" rc=0
check prior-build-number value "$work/u6-build.number" "$number"
check user-variant value "$tree/out-andarium-user/.lineage24-build-variant" user
check prior-producer-head head_is
check prior-producer-clean clean_producer
check prepared-digest prepared_digest
for stage in check pin mesa access preflight apply port; do
	check "stamp-$stage" test -f "$work/stamp-$stage"
done
check prepared-heads test -s "$work/prep-out/heads.txt"
check work-free-space free_disk "$work" 262144000
check tree-free-space free_disk "$tree" 262144000
check login-home home_path
if [ "$mode" != verify ]; then
	check publication-floor publication_floor
fi
check old-requests old_requests_absent
check prepared-aosp verify_source verify-aosp-patches --expect final
check prepared-mesa verify_source verify-mesa-venus-source
if [ "$mode" = launch ]; then
	echo "PASS live build-71 baseline, prepared stamp, source, free disk and publication floor"
elif [ "$mode" = verify ]; then
	echo "PASS published build-72 baseline and prepared sources"
else
	printf 'OBSERVE builder complete\n'
fi
