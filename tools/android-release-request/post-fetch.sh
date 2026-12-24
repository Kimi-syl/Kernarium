#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck disable=SC1007
# Coordinator follow-up. Start detached with stdin closed after comparison review.
set -euo pipefail
verify_kit() {
	python3 -I -B - "$1" "$2" <<'VERIFY_KIT'
import hashlib, os, re, stat, sys
from pathlib import Path

root = Path(sys.argv[1]).resolve(strict=True)
manifest = root / "SHA256SUMS"
def readonly(path, kind):
    mode = path.lstat().st_mode
    if not kind(mode) or mode & 0o222:
        raise SystemExit("request must be sealed and read-only")
readonly(root, stat.S_ISDIR)
readonly(manifest, stat.S_ISREG)
raw = manifest.read_bytes()
if not re.fullmatch(r"[0-9a-f]{64}", sys.argv[2]) or hashlib.sha256(raw).hexdigest() != sys.argv[2]:
    raise SystemExit("request manifest does not match the supplied seal")
members = {}
for line in raw.decode("ascii").splitlines():
    match = re.fullmatch(r"([0-9a-f]{64})  \./([A-Za-z0-9_./-]+)", line)
    if not match:
        raise SystemExit("unsafe request manifest member")
    digest, name = match.groups()
    if name == "SHA256SUMS" or any(part in ("", ".", "..") for part in name.split("/")) or name in members:
        raise SystemExit("unsafe or repeated request manifest member")
    members[name] = digest
actual = set()
for here, dirs, files in os.walk(root, followlinks=False):
    for directory in dirs:
        readonly(Path(here) / directory, stat.S_ISDIR)
    for filename in files:
        path = Path(here) / filename
        readonly(path, stat.S_ISREG)
        if path != manifest:
            actual.add(path.relative_to(root).as_posix())
if actual != members.keys():
    raise SystemExit("request manifest membership mismatch")
for name, digest in members.items():
    with (root / name).open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != digest:
            raise SystemExit(f"sealed request member differs: {name}")
print("PASS trusted read-only request and supplied seal")
VERIFY_KIT
}
umask 077
exec </dev/null
CDPATH= cd -- "$(dirname "$0")"
root=$(pwd -P)
unset BASH_ENV ENV
[ "$#" = 7 ] || {
	echo "usage: post-fetch.sh REPO REQUEST_SEAL RUN_TOKEN FSCK_EROFS ADB DEPENDENCY_PREFIX GUEST_SLOT_WRAPPER"; exit 64
}
repo=$1 kit_seal=$2 token=$3 fsck=$4 adb=$5 prefix=$6 guest_slot=$7
verify_kit "$root" "$kit_seal"
[[ $token =~ ^[0-9a-f]{32}$ ]]
run_dir="${root}.runs/$token"
capture_seal=$(timeout -k 5 30 python3 -I -B "$root/host/driver.py" completed "$token" "$kit_seal")
timeout -k 5 60 python3 -I -B "$root/review-comparisons.py" "$run_dir/comparison" "$token" --seal "$capture_seal"
# shellcheck source=/dev/null
. "$root/REQUEST.env"
release=$run_dir/candidate/lineage24-mainline6.18-4k-$RELEASE_ID
timeout -k 10 900 python3 -I -B "$root/verify-candidate.py" "$repo" "$release"
mkdir "$run_dir/post-fetch"
logs=$run_dir/post-fetch
artifact=$logs/aot
run() {
	local name=$1 bound=$2 rc=0
	shift 2
	timeout -k 20 "$bound" nice -n 10 "$@" >"$logs/$name.log" 2>&1 || rc=$?
	printf '%s rc=%s\n' "$name" "$rc" | tee -a "$logs/status"
	return "$rc"
}
run producer-checkout 120 python3 -I -B "$root/host/producer.py" --checkout "$repo" "$PRODUCER" "$PRODUCER_TREE" "$logs/producer"
repo=$logs/producer
aot=$repo/tools/aot/release_artifact.py
run aot-build 2400 python3 -B "$aot" build --release "$release" --fsck-erofs "$fsck" --out "$artifact" --jobs 8
run aot-describe 900 python3 -B "$aot" describe --release "$release" --artifact "$artifact" --fsck-erofs "$fsck" --archives yes --jobs 8
run aot-verify 900 python3 -B "$aot" verify --release "$release" --artifact "$artifact" --fsck-erofs "$fsck"
build=$logs/launcher
CDPATH= cd -- "$repo"
run launcher-configure 900 cmake --preset macos-android17 -B "$build" \
	-DUML_DEPENDENCY_PREFIX="$prefix" \
	-DUML_ANDROID17_KERNEL_ARTIFACT_DIR="$root/requests/build-stage/android-6.18-arm64-4k-20261213-k61867r2-android-arm64" \
	-DUML_AOT_MODE=ON -DUML_AOT_ARTIFACT="$artifact" -DUML_AOT_GUEST_RELEASE="$release"
run launcher-build 4500 cmake --build "$build" --target uml-darwin-android17 --parallel 8
run boot-identity 5700 "$guest_slot" --vcpus 4 R39-signed-identity nice -n 10 \
	python3 -B "$root/boot-identity.py" "$repo" "$release" "$build/bin/uml-darwin-android17" "$adb" "$logs"
grep -Fx "PASS signed boot identity: build 72, matching fingerprint and kernel, release-keys, Enforcing" "$logs/boot-identity.log"
printf 'PASS AOT build, describe, verify, launcher rebuild and signed boot identity\n'
