#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck disable=SC2154,SC2034
# Append only to the read-only observation payload.
prefix=later-
stage_members=${12}
route_plan=${13}
out=$tree/out-andarium-user
W=$tree
LOG=/dev/null
log() { :; } # The sealed build's process scan writes no log during observation.

writable_directory() { [ -d "$1" ] && [ ! -L "$1" ] && [ -w "$1" ] && [ -x "$1" ]; }
private_directory_or_absent() {
	local owner
	absent "$1" || {
		writable_directory "$1" && owner=$(stat -c '%a:%u' -- "$1") && [ "$owner" = "700:$(id -u)" ]
	}
}
output_owner() {
	local marker=$out/.u6-lane-output actual
	if absent "$out"; then return 0; fi
	[ -d "$out" ] && [ ! -L "$out" ] && [ -f "$marker" ] && [ ! -L "$marker" ] &&
		actual=$(head -n 1 "$marker") &&
		[ "$actual" = 'u6b-build.sh output: delete the whole directory to start clean' ]
}
upload_paths() {
	python3 -I -B - "$work" "$stage_members" <<'PY'
import json, os, stat, sys
from pathlib import Path

root = Path(sys.argv[1])
for name in json.loads(sys.argv[2]):
    path = root
    parts = Path(name).parts
    for index, part in enumerate(parts):
        path /= part
        try:
            mode = path.lstat().st_mode
        except FileNotFoundError:
            if not os.access(path.parent, os.W_OK | os.X_OK):
                raise SystemExit(1)
            break
        if index + 1 == len(parts):
            if not stat.S_ISREG(mode) or not os.access(path, os.W_OK):
                raise SystemExit(1)
        elif not stat.S_ISDIR(mode) or not os.access(path, os.W_OK | os.X_OK):
            raise SystemExit(1)
PY
}
producer_writable() {
	local actual
	actual=$(git -C "$producer" rev-parse --absolute-git-dir) &&
		writable_directory "$producer" && writable_directory "$actual"
}
stamped_base() {
	local actual
	actual=$(sed -n 's/^producer=//p' "$work/stamp-prepared") && [ "$actual" = "$base" ]
}
build_free_space() {
	local available
	available=$(df -BG --output=avail -- "$work" | tail -n 1 | tr -dc 0-9) &&
		[ "${available:-0}" -ge 250 ]
}
routes_ready() {
	python3 -I -B - "$tree" "$route_plan" <<'PY'
import json, subprocess, sys
from pathlib import Path

def git(path, *words):
    return subprocess.check_output(
        ["git", "-C", path, *words], stdin=subprocess.DEVNULL, timeout=20,
    )

plan = json.loads(sys.argv[2])
if not isinstance(plan, list):
    raise SystemExit(1)
for path, old, new in plan:
    checkout = Path(sys.argv[1]) / path
    tree = git(checkout, "rev-parse", "HEAD^{tree}").decode().strip()
    if tree != new and (tree != old or git(checkout, "status", "--porcelain", "--untracked-files=all")):
        raise SystemExit(1)
PY
}
scan_projects() {
	local project changes
	[ -s "$tree/.repo/project.list" ] || return 1
	while IFS= read -r project; do
		[[ $project =~ ^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$ ]] || return 1
		case "/$project/" in */../* | */./*) return 1 ;; esac
		changes=$(git -C "$tree/$project" status --porcelain) && [ -z "$changes" ] || return 1
	done <"$tree/.repo/project.list"
}
project_status() {
	timeout -k 5 420 bash -c "$(declare -f scan_projects); tree=\$1; scan_projects" bash "$tree"
}
tool_versions() {
	local clang=$tree/prebuilts/clang/host/linux-x86/clang-r596125/bin actual tool
	for tool in "$clang/clang" "$clang/ld.lld"; do
		[ -f "$tool" ] && [ -x "$tool" ] &&
			actual=$("$tool" --version 2>&1) && [ -n "$actual" ] || return 1
	done
	tool="$tree/prebuilts/jdk/jdk21/linux-x86/bin/java"
	[ -f "$tool" ] && [ -x "$tool" ] &&
		actual=$("$tool" -XX:-UsePerfData -version 2>&1) && [ -n "$actual" ]
}
remote_tools() {
	local tool
	for tool in bash chmod git python3 repo sha256sum tar timeout; do
		command -v "$tool" >/dev/null || return 1
	done
}

check remote-tools remote_tools
check work-writable writable_directory "$work"
check tree-writable writable_directory "$tree"
check producer-writable producer_writable
check upload-destinations upload_paths
check helper-directory private_directory_or_absent "$work/r38-bin"
check runs-directory private_directory_or_absent "$work/r38-runs"
check state-directory private_directory_or_absent "$work/kg-state"
check remote-job-lock absent "$work/kg-state/lock"
check prepared-producer stamped_base
check prep-output-writable writable_directory "$work/prep-out"
check prep-free-space free_disk "$work" 157286400
check changed-routes routes_ready
check existing-accessibility verify_source verify-accessibility-source
check existing-project-cleanliness project_status
check other-build no_other_build
check reusable-build-output output_owner
check build-free-space build_free_space
check build-environment test -r "$tree/build/envsetup.sh"
check sdk-settings test -s "$sdk/SDKSettings.json"
check pinned-compiler-and-java tool_versions
# The planned kernel comes from the sealed upload, even if this builder has
# never used it. Check its destination's parent separately in upload_paths.
printf 'OBSERVE later complete\n'
