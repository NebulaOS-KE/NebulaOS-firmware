#!/usr/bin/env bash
#
# 1.0.6 release automation (offline):
#   scripts/release/assemble-release.py  the 1.0.5 asset layout, built
#   scripts/release/publish-release.sh   publish WITH the tag (1.0.5's draft
#                                        went public as "untagged-...")
# publish-release.sh runs against a fake gh that logs every call; nothing
# here talks to GitHub.
#
# Usage: bash tests/release-assemble-publish-tests.sh

set -uo pipefail
export LC_ALL=C
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
ASM=$REPO_ROOT/scripts/release/assemble-release.py
PUB=$REPO_ROOT/scripts/release/publish-release.sh
REC=$REPO_ROOT/tools/release/make-release-record.py

PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
expect() { [ "$2" = "$3" ] && pass "$1" || fail "$1 (got '$2', want '$3')"; }
WORK=$(mktemp -d "${TMPDIR:-/tmp}/release-tests.XXXXXX") || exit 1
[ -n "$WORK" ] && [ -d "$WORK" ] || exit 1
trap 'rm -rf "$WORK"' EXIT INT TERM
sha() { sha256sum "$1" | cut -d' ' -f1; }

V=1.0.6
FWSHA=0123456789abcdef0123456789abcdef01234567
IMG=NebulaOS-Ender3V3KE-$V.img
STOCK=NebulaOS-Ender3V3KE-F005_ota_img_V9.$V.img
RETAIL=NebulaOS-NebulaPad-NEBULA_ota_img_V9.$V.img
ING=NebulaOS-Ender3V3KE-$V.ingenic

fixture() { # $1 = dir: a package-release.sh output, community build, slicer dir
	local d=$1
	mkdir -p "$d/pkg" "$d/slicer" "$d/community"
	for f in xImage rootfs.squashfs build-manifest.txt "$IMG" "$STOCK" "$RETAIL" "$ING"; do
		printf 'content of %s\n' "$f" > "$d/pkg/$f"
	done
	cat > "$d/pkg/release-manifest.txt" <<EOF
# NebulaOS release manifest
RELEASE_VERSION=$V
SOURCE_HEAD=$FWSHA
XIMAGE_SHA256=$(sha "$d/pkg/xImage")
ROOTFS_SQUASHFS_SHA256=$(sha "$d/pkg/rootfs.squashfs")
BUILD_MANIFEST_SHA256=$(sha "$d/pkg/build-manifest.txt")
IMG_ARTIFACT=$IMG
IMG_SHA256=$(sha "$d/pkg/$IMG")
STOCK_IMG_ARTIFACT=$STOCK
STOCK_IMG_SHA256=$(sha "$d/pkg/$STOCK")
RETAIL_IMG_ARTIFACT=$RETAIL
RETAIL_IMG_SHA256=$(sha "$d/pkg/$RETAIL")
INGENIC_ARTIFACT=$ING
INGENIC_SHA256=$(sha "$d/pkg/$ING")
EOF
	# package-release.sh's per-file extras: must NOT reach the release
	printf 'x\n' > "$d/pkg/$IMG.sha256"; printf 'x\n' > "$d/pkg/$IMG.manifest.txt"
	python3 "$REC" --img "$d/pkg/$IMG" --version "$V" --source-head "$FWSHA" --out "$d/pkg" >/dev/null
	for chip in gd32f303 stm32f401; do
		local c=$d/community/ender-3-v3-se/$chip bin=nebulaos-ender-3-v3-se-$chip.bin
		mkdir -p "$c"
		printf 'firmware %s\n' "$chip" > "$c/$bin"
		(cd "$c" && sha256sum "$bin" > SHA256SUMS)
		printf 'klipper_sha=abc\n' > "$c/build-info.txt"
		printf 'CONFIG_X=y\n' > "$c/klipper.config"
	done
	printf 'orca\n' > "$d/slicer/NebulaOS-Ender3V3KE-OrcaSlicer.orca_printer"
	printf 'orca2\n' > "$d/slicer/NebulaOS-Ender3V3KE-OrcaSlicer-firmware-retraction.orca_printer"
}
assemble() { python3 -I "$ASM" --version "$V" --package "$1/pkg" --community "$1/community" \
	--slicer "$1/slicer" --out "$1/out"; }

# --- assemble: the 1.0.5 layout ------------------------------------------
F=$WORK/a; fixture "$F"
out=$(assemble "$F"); rc=$?
expect "assemble succeeds" "$rc" 0
case "$out" in *ASSEMBLE_RELEASE=OK*) pass "says OK" ;; *) fail "no OK: $out" ;; esac
want_public="NebulaOS-Ender3V3KE-$V.img NebulaOS-Ender3V3KE-$V.ingenic NebulaOS-Ender3V3KE-F005_ota_img_V9.$V.img NebulaOS-Ender3V3KE-OrcaSlicer-firmware-retraction.orca_printer NebulaOS-Ender3V3KE-OrcaSlicer.orca_printer NebulaOS-NebulaPad-NEBULA_ota_img_V9.$V.img SHA256SUMS nebulaos-ender-3-v3-se-community-build-details.zip nebulaos-ender-3-v3-se-gd32f303.bin nebulaos-ender-3-v3-se-stm32f401.bin nebulaos-release.json"
expect "public = the 1.0.5 asset set" "$(ls "$F/out/public" | sort | tr '\n' ' ' | sed 's/ $//')" "$want_public"
expect "developer = the 1.0.5 developer set" "$(ls "$F/out/developer" | sort | tr '\n' ' ' | sed 's/ $//')" \
	"SHA256SUMS build-manifest.txt release-manifest.txt rootfs.squashfs xImage"
(cd "$F/out/public" && sha256sum -c --quiet SHA256SUMS) && pass "public SHA256SUMS verifies" || fail "public SHA256SUMS"
expect "public SHA256SUMS covers every other file" "$(wc -l < "$F/out/public/SHA256SUMS" | tr -d ' ')" 10
(cd "$F/out/developer" && sha256sum -c --quiet SHA256SUMS) && pass "developer SHA256SUMS verifies" || fail "developer SHA256SUMS"
expect "developer SHA256SUMS in the 1.0.5 order" "$(awk '{print $2}' "$F/out/developer/SHA256SUMS" | tr '\n' ' ')" \
	"xImage rootfs.squashfs build-manifest.txt release-manifest.txt "
ls "$F/out/public" | grep -q '\.sha256$\|\.manifest\.txt$' && fail "per-file .sha256/.manifest.txt leaked" \
	|| pass "no per-file .sha256/.manifest.txt"
zlist=$(python3 -c 'import sys,zipfile; print(" ".join(zipfile.ZipFile(sys.argv[1]).namelist()))' \
	"$F/out/public/nebulaos-ender-3-v3-se-community-build-details.zip")
expect "zip holds the board's build directory, sorted" "$zlist" \
	"ender-3-v3-se/ ender-3-v3-se/gd32f303/ ender-3-v3-se/gd32f303/SHA256SUMS ender-3-v3-se/gd32f303/build-info.txt ender-3-v3-se/gd32f303/klipper.config ender-3-v3-se/gd32f303/nebulaos-ender-3-v3-se-gd32f303.bin ender-3-v3-se/stm32f401/ ender-3-v3-se/stm32f401/SHA256SUMS ender-3-v3-se/stm32f401/build-info.txt ender-3-v3-se/stm32f401/klipper.config ender-3-v3-se/stm32f401/nebulaos-ender-3-v3-se-stm32f401.bin"
z1=$(sha "$F/out/public/nebulaos-ender-3-v3-se-community-build-details.zip")
touch -d '2001-02-03' "$F/community/ender-3-v3-se/gd32f303/build-info.txt"
mv "$F/out" "$F/out1"; assemble "$F" >/dev/null
expect "the zip is the same on a second run (other file times)" \
	"$(sha "$F/out/public/nebulaos-ender-3-v3-se-community-build-details.zip")" "$z1"
out=$(assemble "$F"); rc=$?
case "$rc:$out" in 1:*"is not empty"*) pass "refuses a non-empty output" ;; *) fail "non-empty output: $rc $out" ;; esac

# --- assemble: refuses what does not match its records -------------------
F=$WORK/b; fixture "$F"; printf 'changed\n' > "$F/pkg/xImage"
out=$(assemble "$F"); case "$out" in *"xImage: sha256"*) pass "a changed xImage is refused" ;; *) fail "changed xImage: $out" ;; esac
F=$WORK/c; fixture "$F"; printf 'changed\n' > "$F/pkg/$STOCK"
out=$(assemble "$F"); case "$out" in *"$STOCK: sha256"*) pass "a changed stock .img is refused" ;; *) fail "changed stock img: $out" ;; esac
F=$WORK/d; fixture "$F"; python3 "$REC" --img "$F/pkg/$IMG" --version 1.0.5 --source-head "$FWSHA" --out "$F/pkg" >/dev/null 2>&1
out=$(assemble "$F"); case "$out" in *"nebulaos-release.json does not describe"*) pass "a record for another version is refused" ;; *) fail "record version: $out" ;; esac
F=$WORK/e; fixture "$F"; printf 'other\n' > "$F/community/ender-3-v3-se/gd32f303/nebulaos-ender-3-v3-se-gd32f303.bin"
out=$(assemble "$F"); case "$out" in *"does not match its SHA256SUMS"*) pass "a community .bin off its SHA256SUMS is refused" ;; *) fail "community sha: $out" ;; esac
F=$WORK/f; fixture "$F"; rm "$F/pkg/$RETAIL"
out=$(assemble "$F"); rc=$?; case "$rc:$out" in 1:*"missing in --package: $RETAIL"*) pass "a missing retail .img is refused" ;; *) fail "missing retail: $out" ;; esac

# --- publish: a fake gh ------------------------------------------------
F=$WORK/p; mkdir -p "$F/bin" "$F/devfiles" "$F/state"
cp "$WORK/a/out/developer/"* "$F/devfiles/"
TARGET=fedcba9876543210fedcba9876543210fedcba98
cat > "$F/bin/gh" <<EOF
#!/usr/bin/env bash
S=$F/state
echo "gh \$*" >> $F/gh.log
case "\$*" in
  "api repos/NebulaOS-KE/NebulaOS/releases/tags/v$V"*)
    [ -f \$S/published ] && { echo "false v$V"; exit 0; }; exit 1 ;;
  "api repos/NebulaOS-KE/NebulaOS/releases?per_page=100"*) echo "4242 main" ;;
  "api repos/NebulaOS-KE/NebulaOS/commits/main"*) echo "$TARGET" ;;
  "run download 777 -R NebulaOS-KE/NebulaOS -n developer-files -D "*)
    d=\${@: -1}; mkdir -p "\$d"; cp $F/devfiles/* "\$d/" ;;
  "api repos/NebulaOS-KE/NebulaOS-firmware/releases/tags/v$V"*) exit 1 ;;
  "release create v$V -R NebulaOS-KE/NebulaOS-firmware"*) touch \$S/fw-created ;;
  "api -X PATCH repos/NebulaOS-KE/NebulaOS/releases/4242 "*) touch \$S/published ;;
  "api repos/NebulaOS-KE/NebulaOS-firmware/git/ref/tags/v$V"*)
    [ -f \$S/fw-created ] && echo "$FWSHA" || exit 1 ;;
  "api repos/NebulaOS-KE/NebulaOS/git/ref/tags/v$V"*)
    [ -f \$S/published ] && echo "$TARGET" || exit 1 ;;
  *) echo "fake gh: unexpected: \$*" >&2; exit 9 ;;
esac
EOF
chmod 755 "$F/bin/gh"
publish() { GH="$F/bin/gh" bash "$PUB" --version "$V" --firmware-sha "$FWSHA" --run 777 "$@"; }

out=$(publish --dry-run 2>&1); rc=$?
case "$rc:$out" in 0:*PUBLISH_RELEASE=DRY-RUN*) pass "dry run reads everything and stops" ;; *) fail "dry run: $rc $out" ;; esac
grep -q 'PATCH\|release create' "$F/gh.log" && fail "dry run wrote to GitHub" || pass "dry run writes nothing"
case "$out" in *"DRY-RUN:"*"tag_name=v$V"*"target_commitish=$TARGET"*) pass "dry run shows the publish with its tag" ;; *) fail "dry run publish line: $out" ;; esac

: > "$F/gh.log"
out=$(publish 2>&1); rc=$?
case "$rc:$out" in 0:*PUBLISH_RELEASE=OK*) pass "publish succeeds and reads back" ;; *) fail "publish: $rc $out" ;; esac
patch=$(grep 'api -X PATCH' "$F/gh.log")
case "$patch" in *"tag_name=v$V"*"target_commitish=$TARGET"*"draft=false"*) pass "publish sends tag_name + target_commitish (a commit) with draft=false" ;; *) fail "publish call: $patch" ;; esac
create=$(grep 'release create' "$F/gh.log")
case "$create" in *"--target $FWSHA"*"developer files"*xImage*rootfs.squashfs*build-manifest.txt*release-manifest.txt*SHA256SUMS*) pass "developer release at the firmware commit with the 5 files" ;; *) fail "developer release call: $create" ;; esac
expect "developer release before the NebulaOS release" \
	"$(grep -n 'release create\|api -X PATCH' "$F/gh.log" | cut -d: -f1 | tr '\n' ' ')" \
	"$(grep -n 'release create' "$F/gh.log" | cut -d: -f1) $(grep -n 'api -X PATCH' "$F/gh.log" | cut -d: -f1) "

out=$(publish 2>&1); rc=$?
case "$rc:$out" in 1:*"published already"*) pass "a published release is not published again" ;; *) fail "republish: $rc $out" ;; esac

rm -f "$F/state/"*; : > "$F/gh.log"
sed -i "s/^SOURCE_HEAD=.*/SOURCE_HEAD=$TARGET/" "$F/devfiles/release-manifest.txt"
(cd "$F/devfiles" && sha256sum xImage rootfs.squashfs build-manifest.txt release-manifest.txt > SHA256SUMS)
out=$(publish 2>&1); rc=$?
case "$rc:$out" in 1:*"not from $FWSHA"*) pass "developer files of another commit are refused" ;; *) fail "other commit: $rc $out" ;; esac
grep -q 'PATCH\|release create' "$F/gh.log" && fail "wrote after refusing" || pass "nothing written after a refusal"

echo "release-assemble-publish-tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
