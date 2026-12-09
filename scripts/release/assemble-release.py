#!/usr/bin/env python3
"""Lay out one NebulaOS release's files the way 1.0.5 was published (1.0.6).

1.0.5 was rearranged by hand after the release workflow; this does it in the
workflow, so the draft is right as built:

    assemble-release.py --version X.Y.Z --package DIR --community DIR
                        --slicer DIR --out DIR

  --package    package-release.sh's output with nebulaos-release.json in it
               (make-release-record.py --out the same directory)
  --community  NebulaOS-klipper-mcu's build-community.sh output:
               <board>/<chip>/{nebulaos-<board>-<chip>.bin, SHA256SUMS, ...}
  --slicer     the OrcaSlicer profiles (*.orca_printer)

Writes
  OUT/public/     the NebulaOS release (NebulaOS-KE/NebulaOS): the three .img,
                  the .ingenic, nebulaos-release.json, the OrcaSlicer profiles,
                  the community .bin files, one
                  nebulaos-<board>-community-build-details.zip per board, and
                  SHA256SUMS over all of them. No per-file .sha256 or
                  .manifest.txt.
  OUT/developer/  the developer release (NebulaOS-KE/NebulaOS-firmware):
                  xImage, rootfs.squashfs, build-manifest.txt,
                  release-manifest.txt, and SHA256SUMS over them.

Every file is checked against release-manifest.txt, nebulaos-release.json and
the community SHA256SUMS first. Prints ASSEMBLE_RELEASE=OK and both lists, or
ASSEMBLE_RELEASE=FAIL and what is wrong (exit 1).
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import sys
import zipfile

PRODUCT = "NebulaOS-Ender3V3KE"
DEVELOPER = ("xImage", "rootfs.squashfs", "build-manifest.txt", "release-manifest.txt")
ZIP_TIME = (1980, 1, 1, 0, 0, 0)


class Fail(Exception):
    pass


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def read_kv(path):
    out = {}
    with open(path) as handle:
        for line in handle:
            line = line.rstrip("\n")
            if "=" in line and not line.startswith("#"):
                key, value = line.split("=", 1)
                out.setdefault(key, value)
    return out


def public_images(version):
    return ("%s-%s.img" % (PRODUCT, version),
            "%s-F005_ota_img_V9.%s.img" % (PRODUCT, version),
            "NebulaOS-NebulaPad-NEBULA_ota_img_V9.%s.img" % version,
            "%s-%s.ingenic" % (PRODUCT, version))


def check_package(pkg, version):
    """The package directory against its own records."""
    names = public_images(version) + ("nebulaos-release.json",) + DEVELOPER
    missing = [n for n in names if not os.path.isfile(os.path.join(pkg, n))]
    if missing:
        raise Fail("missing in --package: %s" % ", ".join(missing))
    sums = {n: sha256_file(os.path.join(pkg, n)) for n in names}
    man = read_kv(os.path.join(pkg, "release-manifest.txt"))
    if man.get("RELEASE_VERSION") != version:
        raise Fail("release-manifest.txt RELEASE_VERSION=%s, not %s"
                   % (man.get("RELEASE_VERSION"), version))
    img, stock, retail, ingenic = public_images(version)
    for key, name in (("XIMAGE_SHA256", "xImage"), ("ROOTFS_SQUASHFS_SHA256", "rootfs.squashfs"),
                      ("BUILD_MANIFEST_SHA256", "build-manifest.txt"), ("IMG_SHA256", img),
                      ("STOCK_IMG_SHA256", stock), ("RETAIL_IMG_SHA256", retail),
                      ("INGENIC_SHA256", ingenic)):
        if man.get(key) != sums[name]:
            raise Fail("%s: sha256 %s, release-manifest.txt %s=%s"
                       % (name, sums[name], key, man.get(key)))
    for key, name in (("IMG_ARTIFACT", img), ("STOCK_IMG_ARTIFACT", stock),
                      ("RETAIL_IMG_ARTIFACT", retail), ("INGENIC_ARTIFACT", ingenic)):
        if man.get(key) != name:
            raise Fail("release-manifest.txt %s=%s, not %s" % (key, man.get(key), name))
    with open(os.path.join(pkg, "nebulaos-release.json")) as handle:
        record = json.load(handle)
    rec_img = record.get("img") or {}
    if (record.get("version") != version or rec_img.get("name") != img
            or rec_img.get("sha256") != sums[img]
            or rec_img.get("size") != os.path.getsize(os.path.join(pkg, img))):
        raise Fail("nebulaos-release.json does not describe %s %s" % (img, version))
    if record.get("source_head") != man.get("SOURCE_HEAD"):
        raise Fail("nebulaos-release.json source_head %s, release-manifest.txt SOURCE_HEAD %s"
                   % (record.get("source_head"), man.get("SOURCE_HEAD")))
    return sums


def community_boards(cdir):
    """{board: [(chip, bin name, sha256)]} from build-community.sh's output."""
    boards = {}
    for board in sorted(os.listdir(cdir)):
        bdir = os.path.join(cdir, board)
        if not os.path.isdir(bdir):
            continue
        for chip in sorted(os.listdir(bdir)):
            chdir = os.path.join(bdir, chip)
            if not os.path.isdir(chdir):
                continue
            want = "nebulaos-%s-%s.bin" % (board, chip)
            try:
                with open(os.path.join(chdir, "SHA256SUMS")) as handle:
                    lines = [l.split() for l in handle if l.strip()]
            except OSError:
                raise Fail("community %s/%s: no SHA256SUMS" % (board, chip))
            if len(lines) != 1 or len(lines[0]) != 2 or lines[0][1] != want:
                raise Fail("community %s/%s: SHA256SUMS must name %s only" % (board, chip, want))
            path = os.path.join(chdir, want)
            if not os.path.isfile(path) or sha256_file(path) != lines[0][0]:
                raise Fail("community %s/%s: %s does not match its SHA256SUMS" % (board, chip, want))
            boards.setdefault(board, []).append((chip, want, lines[0][0]))
    if not boards:
        raise Fail("no community firmware in --community")
    return boards


def write_zip(src_root, board, dest):
    """The board's build directory, entries sorted, fixed times: the same
    zip from the same files on every runner."""
    entries = []
    for dirpath, dirnames, filenames in os.walk(os.path.join(src_root, board)):
        dirnames.sort()
        rel = os.path.relpath(dirpath, src_root)
        entries.append((rel + "/", None))
        entries.extend((os.path.join(rel, f), os.path.join(dirpath, f)) for f in sorted(filenames))
    with zipfile.ZipFile(dest, "w", zipfile.ZIP_DEFLATED) as z:
        for arc, path in entries:
            info = zipfile.ZipInfo(arc, ZIP_TIME)
            if path is None:
                info.external_attr = (0o40755 << 16) | 0x10
                z.writestr(info, b"")
            else:
                info.external_attr = 0o100644 << 16
                info.compress_type = zipfile.ZIP_DEFLATED
                with open(path, "rb") as handle:
                    z.writestr(info, handle.read())


def place(src, dest):
    try:
        os.link(src, dest)
    except OSError:
        shutil.copyfile(src, dest)


def write_sums(directory, names):
    with open(os.path.join(directory, "SHA256SUMS"), "w") as handle:
        for name in names:
            handle.write("%s  %s\n" % (sha256_file(os.path.join(directory, name)), name))


def assemble(args):
    version = args.version
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise Fail("--version must be X.Y.Z, not %r" % version)
    check_package(args.package, version)
    boards = community_boards(args.community)
    profiles = sorted(f for f in os.listdir(args.slicer) if f.endswith(".orca_printer"))
    if not profiles:
        raise Fail("no *.orca_printer in --slicer")

    public = os.path.join(args.out, "public")
    developer = os.path.join(args.out, "developer")
    for d in (public, developer):
        if os.path.isdir(d) and os.listdir(d):
            raise Fail("%s is not empty" % d)
        os.makedirs(d, exist_ok=True)

    names = []
    for name in public_images(version) + ("nebulaos-release.json",):
        place(os.path.join(args.package, name), os.path.join(public, name))
        names.append(name)
    for name in profiles:
        place(os.path.join(args.slicer, name), os.path.join(public, name))
        names.append(name)
    for board, chips in sorted(boards.items()):
        for chip, binname, _sha in chips:
            place(os.path.join(args.community, board, chip, binname), os.path.join(public, binname))
            names.append(binname)
        zname = "nebulaos-%s-community-build-details.zip" % board
        write_zip(args.community, board, os.path.join(public, zname))
        names.append(zname)
    if len(set(names)) != len(names) or "SHA256SUMS" in names:
        raise Fail("two release files with the same name: %s" % sorted(names))
    names.sort()
    write_sums(public, names)

    for name in DEVELOPER:
        place(os.path.join(args.package, name), os.path.join(developer, name))
    write_sums(developer, DEVELOPER)

    for d, listed in ((public, names), (developer, list(DEVELOPER))):
        if sorted(os.listdir(d)) != sorted(listed + ["SHA256SUMS"]):
            raise Fail("%s holds %s" % (d, sorted(os.listdir(d))))
    print("ASSEMBLE_RELEASE=OK")
    print("VERSION=%s" % version)
    for label, d in (("PUBLIC", public), ("DEVELOPER", developer)):
        print("%s_DIR=%s" % (label, d))
        with open(os.path.join(d, "SHA256SUMS")) as handle:
            for line in handle:
                print("  " + line.rstrip("\n"))


def main(argv=None):
    p = argparse.ArgumentParser(description="Lay out a NebulaOS release's files (1.0.5 layout).")
    p.add_argument("--version", required=True)
    p.add_argument("--package", required=True)
    p.add_argument("--community", required=True)
    p.add_argument("--slicer", required=True)
    p.add_argument("--out", required=True)
    args = p.parse_args(argv)
    try:
        assemble(args)
    except Fail as exc:
        print("ASSEMBLE_RELEASE=FAIL")
        print("ERROR: %s" % exc)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
