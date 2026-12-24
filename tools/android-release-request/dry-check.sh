#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck disable=SC1007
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
exec </dev/null
umask 077
CDPATH= cd -- "$(dirname "$0")"
U6=$(pwd -P)
[ "$#" = 2 ] || {
	echo "usage: dry-check.sh REPO REQUEST_SEAL"; exit 64
}
verify_kit "$U6" "$2"
unset R38_BOUND BASH_ENV ENV
export REPO=$1 CHECK_ONLY=1
# shellcheck source=/dev/null
. "$U6/host/context.sh"
python3 -I -B "$U6/boot-identity.py" --check-console-path
python3 -I -B "$U6/host/producer.py" "$REPO" "$PRODUCER_PIN" "$PRODUCER_TREE"
python3 -I -B - "$U6/REQUEST.env" "$RELEASE_PIN" <<'DAY_PIN'
import datetime
import re
import sys
from pathlib import Path

rows = re.findall(r"^RELEASE_ID=([0-9]{8})-los24-r39$", Path(sys.argv[1]).read_text(), re.M)
if len(rows) != 1 or sys.argv[2] != rows[0] + "-los24-r39":
    raise SystemExit("expected one sealed release-day binding")
datetime.datetime.strptime(rows[0], "%Y%m%d")
print(f"PASS one sealed release-day binding {rows[0]}")
DAY_PIN
shasum -a 256 -c --quiet SHA256SUMS
(CDPATH= cd -- requests/build-stage && shasum -a 256 -c --quiet SHA256SUMS)
(CDPATH= cd -- requests/cmp-stage && shasum -a 256 -c --quiet SHA256SUMS)
(CDPATH= cd -- proof71 && shasum -a 256 -c --quiet SHA256SUMS)
echo "PASS release request, build stage, comparison stage and proof payload seals"
temporary=$(mktemp -d "${TMPDIR:-/tmp}/r38-archive.XXXXXX")
trap 'rm -rf -- "${temporary:?}"' EXIT
python3 -I -B "$U6/host/comparison-archive.py" "$U6/requests/cmp-stage" "$temporary/comparison-stage.tar"
stage=$(shasum -a 256 requests/build-stage/SHA256SUMS | cut -d' ' -f1)
STAGE_SHA256=$stage bash requests/u6-prep.sh
STAGE_SHA256=$stage N=72 FLOOR=71 bash requests/u6-build.sh
for override in U6_MIN_PREP_GB U6_MIN_FREE_GB U6_CANARY U6_CANARY_ONLY U6_CONFIG_ONLY U6_RESTAGE REMOTE_KEY_BASE; do
	if [ "${!override+x}" = x ]; then
		echo "refused inherited $override" >&2; exit 64
	fi
done
python3 -I -B - "$U6/host/settings.sh" "$temporary/settings" <<'TEMPLATE'
import re
import sys
from pathlib import Path

template, fixture = map(Path, sys.argv[1:])
rows = []
for row in template.read_text().splitlines():
    item = re.fullmatch(r"([A-Z_]+)='<[a-z0-9-]+>'", row)
    if not item:
        raise SystemExit("settings template has a bound or malformed line")
    name = item[1]
    value = "fixture" if name == "REMOTE_ALIAS" else "/fixture/" + name.lower()
    rows.append(f"{name}='{value}'\n")
fixture.write_text("".join(rows))
TEMPLATE
python3 -I -B "$U6/host/parse-settings.py" "$temporary/settings" >"$temporary/parsed-settings"
[ "$(wc -l <"$temporary/parsed-settings" | tr -d ' ')" = 11 ]
printf "REMOTE_KEY_BASE='/fixture/obsolete'\n" >>"$temporary/settings"
if python3 -I -B "$U6/host/parse-settings.py" "$temporary/settings" >/dev/null 2>&1; then
	echo "legacy key base was accepted" >&2
	exit 65
fi
echo "PASS eleven private bindings including the approved certificate inventory, no REMOTE_KEY_BASE"
(CDPATH= cd -- requests/unit-kit && shasum -a 256 -c --quiet SHA256SUMS)
bash host/chain-io.sh sign-request-check
python3 -I -B host/key-archive.py --check-only
python3 -I -B fixtures/preflight.py
python3 -I -B requests/unit-kit/unit.py check-only
token=00000000000000000000000000000000
N=72 RELEASE_ID=$RELEASE_PIN RUN_TOKEN=$token bash requests/u6-fetch.sh
python3 -B "$REPO/kernel/common/artifacts/verify-kernel-artifact.py" \
	--artifact "$U6/requests/build-stage/$KNAME_PIN" \
	--common-root "$REPO/kernel/common" --kernel-metadata "$REPO/kernel/mainline-6.18/patches/metadata.env" \
	--abi-metadata "$REPO/kernel/common/abi/identity.env"
