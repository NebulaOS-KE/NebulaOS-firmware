#!/usr/bin/env bash
#
# Publish a NebulaOS release drafted by the release workflow (1.0.6) - only on
# the human's explicit go, after the build was tested on a printer:
#
#   scripts/release/publish-release.sh --version X.Y.Z --firmware-sha <40-hex> \
#       --run <workflow run id> [--dry-run]
#
#   1. the developer release NebulaOS-KE/NebulaOS-firmware vX.Y.Z ("NebulaOS
#      X.Y.Z - developer files"), tagged at the firmware commit, from the
#      run's developer-files artifact (checked against its SHA256SUMS and
#      release-manifest.txt first);
#   2. the NebulaOS draft vX.Y.Z published WITH its tag: tag_name and
#      target_commitish are sent with draft=false. 1.0.5's draft published as
#      "untagged-..." and had to be re-tagged by hand.
#   3. both tags and both releases are read back.
#
# --dry-run reads everything and prints the writes instead of doing them.
# Overrides: NEBULAOS_REPO, FIRMWARE_REPO, GH (the gh binary).
set -uo pipefail
export LC_ALL=C

REPO=${NEBULAOS_REPO:-NebulaOS-KE/NebulaOS}
FWREPO=${FIRMWARE_REPO:-NebulaOS-KE/NebulaOS-firmware}
GH=${GH:-gh}
VERSION=; FWSHA=; RUN=; DRY=0

die() { echo "ERROR: $*" >&2; echo "PUBLISH_RELEASE=FAIL"; exit 1; }
usage() { echo "usage: publish-release.sh --version X.Y.Z --firmware-sha <40-hex> --run <id> [--dry-run]" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION=${2:-}; shift 2 ;;
    --firmware-sha) FWSHA=${2:-}; shift 2 ;;
    --run) RUN=${2:-}; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) usage ;;
  esac
done
echo "$VERSION" | grep -Eqx '[0-9]+\.[0-9]+\.[0-9]+' || usage
echo "$FWSHA" | grep -Eqx '[0-9a-f]{40}' || usage
echo "$RUN" | grep -Eqx '[0-9]+' || usage
TAG="v$VERSION"
write() { # a write to GitHub: printed in --dry-run, else run
  if [ "$DRY" = 1 ]; then printf 'DRY-RUN:'; printf ' %q' "$@"; echo; else "$@"; fi
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/publish-release.XXXXXX") || die "mktemp"
[ -n "$WORK" ] && [ -d "$WORK" ] || die "mktemp"
trap 'rm -rf "$WORK"' EXIT

# --- the NebulaOS draft -------------------------------------------------------
if "$GH" api "repos/$REPO/releases/tags/$TAG" >/dev/null 2>&1; then
  die "$REPO $TAG is published already"
fi
drafts=$("$GH" api "repos/$REPO/releases?per_page=100" \
  --jq ".[] | select(.draft and .tag_name == \"$TAG\") | \"\(.id) \(.target_commitish)\"") \
  || die "cannot list the releases of $REPO"
[ "$(printf '%s\n' "$drafts" | grep -c .)" = 1 ] || die "want exactly one draft $TAG in $REPO, found: ${drafts:-none}"
DRAFT_ID=${drafts%% *}; TARGET=${drafts#* }
# The tag must name a commit, not a branch that moves on.
echo "$TARGET" | grep -Eqx '[0-9a-f]{40}' \
  || TARGET=$("$GH" api "repos/$REPO/commits/$TARGET" --jq .sha) \
  || die "cannot resolve the draft's target '$TARGET'"
echo "$TARGET" | grep -Eqx '[0-9a-f]{40}' || die "the draft's target is not a commit: $TARGET"
echo "DRAFT=$REPO $TAG id=$DRAFT_ID target=$TARGET"

# --- the developer files ------------------------------------------------------
DEV=$WORK/developer
"$GH" run download "$RUN" -R "$REPO" -n developer-files -D "$DEV" >/dev/null \
  || die "cannot download the developer-files artifact of run $RUN"
FILES="xImage rootfs.squashfs build-manifest.txt release-manifest.txt SHA256SUMS"
for f in $FILES; do [ -f "$DEV/$f" ] || die "developer-files has no $f"; done
[ "$(ls -A "$DEV" | sort | tr '\n' ' ')" = "$(echo $FILES | tr ' ' '\n' | sort | tr '\n' ' ')" ] \
  || die "developer-files holds more than $FILES"
(cd "$DEV" && sha256sum -c --quiet SHA256SUMS) || die "developer-files does not match its SHA256SUMS"
grep -qx "SOURCE_HEAD=$FWSHA" "$DEV/release-manifest.txt" || die "the developer files are not from $FWSHA"
grep -qx "RELEASE_VERSION=$VERSION" "$DEV/release-manifest.txt" || die "the developer files are not $VERSION"

# --- 1. the developer release, tagged at the firmware commit ----------------
if "$GH" api "repos/$FWREPO/releases/tags/$TAG" >/dev/null 2>&1; then
  have=$("$GH" api "repos/$FWREPO/releases/tags/$TAG" --jq '[.assets[].name] | sort | join(" ")')
  [ "$have" = "$(echo $FILES | tr ' ' '\n' | sort | tr '\n' ' ' | sed 's/ $//')" ] \
    || die "$FWREPO $TAG exists with other files: $have"
  echo "DEVELOPER_RELEASE=$FWREPO $TAG exists already"
else
  cat > "$WORK/dev-notes.md" <<EOF
Developer files for [NebulaOS $VERSION](https://github.com/$REPO/releases/tag/$TAG), built from this repository at [\`${FWSHA:0:7}\`](https://github.com/$FWREPO/commit/$FWSHA).
To install NebulaOS on a printer, use the files of the NebulaOS release, not these.

- \`xImage\`: the kernel.
- \`rootfs.squashfs\`: the root filesystem (the whole system).
- \`build-manifest.txt\`: how they were built: every source, version and hash.
- \`release-manifest.txt\`: which printer files were packed from these two.
- \`SHA256SUMS\`: \`sha256sum -c SHA256SUMS\`.

Built on GitHub ([run](https://github.com/$REPO/actions/runs/$RUN)); two independent builds were byte-identical.
\`xImage\` and \`rootfs.squashfs\` can also be checked with \`gh attestation verify <file> -R $REPO\`.
EOF
  files=(); for f in $FILES; do files+=("$DEV/$f"); done
  write "$GH" release create "$TAG" -R "$FWREPO" --target "$FWSHA" \
    --title "NebulaOS $VERSION - developer files" --notes-file "$WORK/dev-notes.md" \
    "${files[@]}" || die "cannot create the developer release"
fi

# --- 2. the NebulaOS release, published with its tag ------------------------
write "$GH" api -X PATCH "repos/$REPO/releases/$DRAFT_ID" -f tag_name="$TAG" \
  -f target_commitish="$TARGET" -F draft=false -f make_latest=true --silent \
  || die "cannot publish the draft"

# --- 3. read back ---------------------------------------------------------
if [ "$DRY" = 1 ]; then echo "PUBLISH_RELEASE=DRY-RUN"; exit 0; fi
fwtag=$("$GH" api "repos/$FWREPO/git/ref/tags/$TAG" --jq .object.sha) || die "$FWREPO has no tag $TAG"
[ "$fwtag" = "$FWSHA" ] || die "$FWREPO tag $TAG is at $fwtag, not $FWSHA"
pub=$("$GH" api "repos/$REPO/releases/tags/$TAG" --jq '"\(.draft) \(.tag_name)"') || die "$REPO $TAG not found after publishing"
[ "$pub" = "false $TAG" ] || die "$REPO $TAG reads back as '$pub'"
tag=$("$GH" api "repos/$REPO/git/ref/tags/$TAG" --jq .object.sha) || die "$REPO has no tag $TAG"
[ "$tag" = "$TARGET" ] || die "$REPO tag $TAG is at $tag, not $TARGET"
echo "NEBULAOS_RELEASE=https://github.com/$REPO/releases/tag/$TAG (tag at $TARGET)"
echo "DEVELOPER_RELEASE=https://github.com/$FWREPO/releases/tag/$TAG (tag at $FWSHA)"
echo "PUBLISH_RELEASE=OK"
