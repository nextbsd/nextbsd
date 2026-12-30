#!/bin/sh
# build.sh — assemble bootable NextBSD images.
#
# ASSEMBLY selects how the rootfs gets the OS:
#   pkg (default — every image this repo publishes)
#       One `pkg install $NB_META` from the nextbsd-pkg flat repo, done by
#       this repo's own build.sh: NextBSD-server for the Server images (the
#       default), NextBSD-desktop for Desktop images (nextbsd/nextbsd#680).
#       nextbsd-ci is used by this repo
#       only for the img/iso boot-test harness, never for assembly. It leaves
#       NextBSD's pkg (from the NextBSD repo, via NextBSD-server) and its
#       database in the image, and nextbsd-overlays supplies its config
#       (/private/etc/pkg.conf, /private/etc/pkg/NextBSD.conf), so an
#       installed system can `pkg update` / `pkg upgrade` out of the box and
#       every OS file is package-owned. Image freshness follows nextbsd-pkg's
#       last (manual) publish — dispatch it first if a component just moved.
#   artifacts (manual opt-in)
#       Lay the five component `continuous` tarballs straight into the rootfs
#       via nextbsd-ci's shared assembly script: a 1:1 snapshot of the
#       artifacts, no pkg in the image. This repo's workflow does not use
#       this mode; a hand run needs nextbsd-ci at $ROOT/nextbsd-ci.
#
# Either way: the user-editable /etc config (accounts, sshd_config, pam.d,
# ttys, ...) is NOT OS-owned — it is seeded from the nextbsd-overlays repo
# below so `pkg upgrade` can never clobber it. There is NO in-chroot compile
# — src/ is gone — and both modes are host-driven tar/makefs.
#
# Runs inside a FreeBSD 15.1 VM (vmactions) — a REAL FreeBSD host. The
# per-arch lanes (amd64, aarch64) run as independent parallel jobs.
#
# Everything is host-driven (tar/pkg -r, pwd_mkdb -d, cap_mkdb <target>) rather
# than chroot'd, so the aarch64 image assembles in the same x86 VM without
# qemu-user. Neither mode exec's anything from the staged tree: pkg installs run
# host-side with -r, and artifact layout is plain tar extraction; makefs/mkuzip/
# mkimg are arch-agnostic.
#
# Produces:
#   out/NextBSD-<Variant>-<arch>-<stamp>.img.zip   GPT disk image (BIOS+UEFI, rw UFS root)
#   out/NextBSD-<Variant>-<arch>-<stamp>.iso.zip   live ISO (mfsroot -> uzip -> vfs.pivot)
#
# BOARD=rpi500 instead produces one artifact and no ISO:
#   out/NextBSD-<Variant>-rpi5-<stamp>.img.zip     MBR: FAT32 boot + rw UFS root
#
# <Variant> is Server or Desktop, from the meta-package installed (NB_META,
# below): the Server Preview and Desktop Preview images (nextbsd/nextbsd#678).
#
# <stamp> is <version>-<build>, e.g. 27.0.0-42: the ProductVersion and
# ProductBuildVersion of the system the image installed, from the
# /System/Library/CoreServices/SystemVersion.plist that NextBSD-server (before
# nextbsd/nextbsd#680, NextBSD-everything) ships (nextbsd/nextbsd#536). Packages
# from before nextbsd-pkg shipped that plist have none, and then <stamp> is
# IMG_DATE, as it always was.
# The board image carries rpi5 where the others carry the arch, so the
# workflow's NextBSD-<Variant>-arm64-[0-9]* globs (anchored on the stamp's
# leading digit) never match it.

set -eu

: "${FREEBSD_VERSION:=15.1}"
: "${LABEL:=NEXTBSD}"
ARCH_EXPLICIT=${ARCH:+yes}
ARCH=${ARCH:-amd64}
# UTC build timestamp. The version itself comes from the installed
# SystemVersion.plist (step 6, nextbsd/nextbsd#536);
# IMG_DATE names the image, os-release and nextbsd-version only when the
# packages predate that plist. CI passes it so the names agree either way.
: "${IMG_DATE:=$(date -u +%Y%m%d-%H%M%S)}"

# Two names for 64-bit ARM, and they are NOT interchangeable:
#   ARCH=arm64      FreeBSD MACHINE. The download mirror path, the src tree's
#                   release/<arch>/ scripts, the nextbsd-pkg release tag
#                   (continuous-<arch>) and our artifact names all use this.
#   ABIARCH=aarch64 MACHINE_ARCH — what pkg(8) puts in the ABI string.
# Normalize an `aarch64` ARCH to `arm64` so a hand-run `ARCH=aarch64 sh build.sh`
# still finds the mirror, the pkg repo tag and mkisoimages.sh.
case "$ARCH" in arm64|aarch64) ARCH=arm64; ABIARCH=aarch64 ;; *) ABIARCH="$ARCH" ;; esac

# BOARD selects a board-specific media lane. Empty (the default) is the
# generic PC/UEFI lane that has always been here. The rootfs is identical
# either way -- the same packages, the same makefs -- and only the boot half
# and the partitioning differ, which is the whole reason this is one script.
BOARD=${BOARD:-}
case "$BOARD" in
"") ;;
rpi500)
    # The Pi 500+ is arm64 and only arm64. Catch a contradictory ARCH here
    # rather than 40 minutes later, when an amd64 rootfs meets an aarch64
    # kernel8.img and the board boots to silence.
    if [ "${ARCH}" != arm64 ] && [ -n "${ARCH_EXPLICIT:-}" ]; then
        echo "ERROR: BOARD=rpi500 is arm64; got ARCH=$ARCH." >&2
        exit 1
    fi
    ARCH=arm64; ABIARCH=aarch64
    ;;
*)
    echo "ERROR: unknown BOARD=$BOARD (known: rpi500)." >&2
    exit 1
    ;;
esac

ROOT=$(cd "$(dirname "$0")" && pwd)
WORK=$ROOT/work
OUT=$ROOT/out
DIST=$ROOT/distfiles
RF=$WORK/rootfs
MIRROR="https://download.freebsd.org/ftp/releases/${ARCH}/${FREEBSD_VERSION}-RELEASE"
# The channel this image is built from (nextbsd/nextbsd#697): continuous
# (main) or beta (the beta branch); the workflow sets NB_CHANNEL from the
# branch. It picks every release this build downloads: nextbsd-pkg's
# <channel>-<arch>, the component repos' continuous or beta-build release,
# nextbsd-overlays' main or beta branch and U-Boot's continuous-u-boot or
# beta-u-boot.
NB_CHANNEL=${NB_CHANNEL:-continuous}
case "$NB_CHANNEL" in
    continuous) BUILD_RELEASE=continuous OVERLAYS_REF=main ;;
    beta)       BUILD_RELEASE=beta-build OVERLAYS_REF=beta ;;
    *) echo "ERROR: NB_CHANNEL must be continuous or beta, not '$NB_CHANNEL'" >&2; exit 1 ;;
esac
# nextbsd-pkg flat repo: per-arch release tag (<channel>-<arch>).
# Used by ASSEMBLY=pkg — every image this repo publishes.
PKG_REPO_URL="https://github.com/nextbsd/nextbsd-pkg/releases/download/${NB_CHANNEL}-${ARCH}"

# fetch_retry OUT URL: fetch(1) URL to OUT, trying up to 5 times with a
# growing wait (5, 10, 15, 20 s) between tries, for hosts that answer a
# request with a transient error. raw.githubusercontent.com once returned
# "Service Unavailable" for one of the Pi device trees and failed a whole
# image build. Each try writes OUT.part and renames it only on success, so a
# failed try never leaves a half-written OUT for a later build to reuse.
fetch_retry() {
    _fr_out=$1 _fr_url=$2 _fr_try=1
    while :; do
        if fetch -o "$_fr_out.part" "$_fr_url"; then
            mv -f "$_fr_out.part" "$_fr_out"
            return 0
        fi
        if [ "$_fr_try" -ge 5 ]; then
            echo "ERROR: could not fetch $_fr_url after $_fr_try tries." >&2
            return 1
        fi
        echo "==> fetch failed (try $_fr_try of 5); retrying in $((_fr_try * 5))s" >&2
        sleep $((_fr_try * 5))
        _fr_try=$((_fr_try + 1))
    done
}

# NextBSD's package ABI (nextbsd-kernel#376), the same values nextbsd-pkg
# stamps on every package and on the catalogue: NextBSD:27:<arch> (aarch64 on
# arm64), OSVERSION 2700000. A NextBSD 27 system's own pkg computes exactly
# this ABI, so the package database baked into the image matches the
# installed system.
NBOSVERSION=2700000
NB_ABI="NextBSD:$((NBOSVERSION / 100000)):${ABIARCH}"

# How the rootfs gets the OS (see header): `pkg` = every published image
# (pkg install $NB_META); `artifacts` = manual 1:1 artifact
# snapshot via nextbsd-ci's shared assembly.
ASSEMBLY=${ASSEMBLY:-pkg}
# The meta-package a pkg-assembled image installs (nextbsd/nextbsd#680):
# NextBSD-server (the core OS; the Server images) or NextBSD-desktop
# (NextBSD-server plus GNUstep and the desktop; the Desktop images). A repo
# published before #680 has neither, only NextBSD-everything; then the
# default falls back to it (step 2), so this script works on either side of
# the nextbsd-pkg change.
NB_META=${NB_META:-NextBSD-server}
case "$NB_META" in
  NextBSD-server|NextBSD-desktop|NextBSD-everything) ;;
  *)
    echo "ERROR: unknown NB_META='$NB_META' (expected NextBSD-server, NextBSD-desktop or NextBSD-everything)" >&2
    exit 1
    ;;
esac
case "$ASSEMBLY" in
  artifacts|pkg) ;;
  *)
    echo "ERROR: unknown ASSEMBLY='$ASSEMBLY' (expected 'artifacts' or 'pkg')" >&2
    exit 1
    ;;
esac
# The image's variant, which names its files: Desktop for NextBSD-desktop,
# Server otherwise. The desktop exists only as packages, so an artifacts
# (1:1 component snapshot) image can't be a Desktop one.
case "$NB_META" in
  NextBSD-desktop) VARIANT=Desktop ;;
  *)               VARIANT=Server ;;
esac
if [ "$VARIANT" = Desktop ] && [ "$ASSEMBLY" != pkg ]; then
    echo "ERROR: NB_META=NextBSD-desktop needs ASSEMBLY=pkg (the desktop is only packaged)" >&2
    exit 1
fi
echo "==> assembly mode: $ASSEMBLY"

mkdir -p "$WORK" "$OUT" "$DIST"
# A prior run's rootfs carries schg (system-immutable) flags; clear before rm.
chflags -R noschg "$WORK" 2>/dev/null || true
rm -rf "$WORK"/* "$OUT"/*

echo "==> build: NextBSD $VARIANT $ARCH${BOARD:+ board=$BOARD} (pkg ABI $NB_ABI), stamp $IMG_DATE"

# ---------------------------------------------------------------------------
# 1. src.txz — ONLY for FreeBSD's release script (mkisoimages.sh) in the ISO
#    tail. Nothing is compiled from it; it is not laid into the rootfs.
# ---------------------------------------------------------------------------
if [ ! -f "$DIST/src.txz" ]; then
    echo "==> downloading src.txz"
    fetch -o "$DIST/src.txz" "$MIRROR/src.txz"
fi
echo "==> extracting src.txz for mkisoimages.sh"
mkdir -p "$WORK/freebsd-src"
tar -xJf "$DIST/src.txz" -C "$WORK/freebsd-src"

# ---------------------------------------------------------------------------
# 2. Lay the whole OS into the rootfs (mode-selected, see header).
# ---------------------------------------------------------------------------
mkdir -p "$RF"

# BOOTSTRAP TLS: rehash the build VM's CA store so fetch/pkg can talk https
# to GitHub release assets. certctl ships in the base VM; both modes need it.
certctl rehash 2>/dev/null || true

if [ "$ASSEMBLY" = artifacts ]; then
    # --- ARTIFACTS (manual): the five component `continuous` tarballs -------
    # The same components — and the same placement — that nextbsd-pkg's own
    # build.sh uses, taken straight from the source repos' rolling `continuous`
    # release tags, without the pkg repack. base is laid first and userland
    # after: the base build strips the base<->userland collisions upstream
    # (nextbsd-freebsd-compat scripts/strip-collisions.sh), so a plain
    # extract order is deterministic and last-writer-wins is by design.
    ART="$WORK/art"; mkdir -p "$ART"
    C=$BUILD_RELEASE
    echo "==> fetching component ${C} artifacts ($ARCH) into $ART"
    fetch -o "$ART/nextbsd-base-${ARCH}.tar.gz" \
        "https://github.com/nextbsd/nextbsd-freebsd-compat/releases/download/${C}/nextbsd-base-${ARCH}.tar.gz"
    fetch -o "$ART/nextbsd-kernel-${ARCH}.tar.gz" \
        "https://github.com/nextbsd/nextbsd-kernel/releases/download/${C}/nextbsd-kernel-${ARCH}.tar.gz"
    fetch -o "$ART/nextbsd-userland-${ARCH}.tar.gz" \
        "https://github.com/nextbsd/nextbsd-userland/releases/download/${C}/nextbsd-userland-${ARCH}.tar.gz"
    fetch -o "$ART/nextbsd-contrib-${ARCH}.tar.gz" \
        "https://github.com/nextbsd/nextbsd-contrib/releases/download/${C}/nextbsd-contrib-${ARCH}.tar.gz"
    # kexts are required: graphics and the FreeBSD kexts
    # (nextbsd/nextbsd#554) are per-arch; NVIDIA (nextbsd/nextbsd#548) exists
    # only for amd64. Each comes from its own repo.
    # A missing asset fails the build instead of shipping an image without
    # it (nextbsd/nextbsd#552).
    fetch -o "$ART/graphics-kexts-${ARCH}.tar.gz" \
        "https://github.com/nextbsd/nextbsd-kernel-extensions-graphics/releases/download/${C}/graphics-kexts-${ARCH}.tar.gz" \
        || { echo "ERROR: no graphics-kexts-${ARCH} artifact from nextbsd-kernel-extensions-graphics" >&2; exit 1; }
    fetch -o "$ART/freebsd-kexts-${ARCH}.tar.gz" \
        "https://github.com/nextbsd/nextbsd-kernel-extensions/releases/download/${C}/freebsd-kexts-${ARCH}.tar.gz" \
        || { echo "ERROR: no freebsd-kexts-${ARCH} artifact from nextbsd-kernel-extensions" >&2; exit 1; }
    if [ "$ARCH" = amd64 ]; then
        fetch -o "$ART/nvidia-kexts-amd64.tar.gz" \
            "https://github.com/nextbsd/nextbsd-kernel-extensions-nvidia/releases/download/${C}/nvidia-kexts-amd64.tar.gz" \
            || { echo "ERROR: no nvidia-kexts-amd64 artifact from nextbsd-kernel-extensions-nvidia" >&2; exit 1; }
    fi

    # The SHARED assembly (nextbsd-ci, expected at $ROOT/nextbsd-ci) does the
    # rest: stage the five components into $RF, the Apple /private layout,
    # the nextbsd-overlays /etc seed, kext auth, offline DBs, cert bundle,
    # ownership. One recipe, all consumers (userland PR lane, kext lane, and
    # a manual run of this one) share it.
    #
    # SKIP_ASSEMBLE: this lane keeps its OWN media tail (the 1.5G rw root,
    # the live ISO, the rpi500 image) on the staged rootfs, so the script
    # stages + fixes up and stops before makefs/mkimg.
    #
    # NOTE: no pkg database in an artifacts rootfs — that is the point of
    # this mode (the image is a 1:1 snapshot of the artifacts, nothing more).
    ASM="$ROOT/nextbsd-ci/scripts/assemble-image.sh"
    [ -f "$ASM" ] || { echo "ERROR: shared assembly $ASM missing (ASSEMBLY=artifacts needs nextbsd-ci checked out at $ROOT/nextbsd-ci)" >&2; exit 1; }
    OVL="$WORK/nextbsd-overlays"
    rm -rf "$OVL"; mkdir -p "$OVL"
    git clone --depth 1 --branch "$OVERLAYS_REF" https://github.com/nextbsd/nextbsd-overlays "$OVL"
    export WORK RF
    export BASE_TGZ="$ART/nextbsd-base-${ARCH}.tar.gz" \
           KERNEL_TGZ="$ART/nextbsd-kernel-${ARCH}.tar.gz" \
           USERLAND_TGZ="$ART/nextbsd-userland-${ARCH}.tar.gz" \
           CONTRIB_TGZ="$ART/nextbsd-contrib-${ARCH}.tar.gz" \
           MODULES_TGZ="$(ls "$ART"/*kext*.tar.gz 2>/dev/null | tr '\n' ' ')" \
           SEED_ROOTFS="$OVL/rootfs" \
           SKIP_ASSEMBLE=1
    sh "$ASM"
else
    # --- PKG: the user-facing install (default; see header) ------------------
    # ISOLATE to ONLY the NextBSD repo. The vmactions VM ships enabled FreeBSD
    # pkgbase/ports repos that are SIGNED with keys we don't have (they error
    # "Error loading trusted certificates" and jam the SAT solver). Point pkg
    # at a private REPOS_DIR that contains just the unsigned NextBSD flat repo.
    NBREPO="$WORK/nbrepo"; mkdir -p "$NBREPO"
    cat > "$NBREPO/NextBSD.conf" <<CONF
NextBSD: {
  url: "${PKG_REPO_URL}",
  enabled: yes,
  signature_type: none,
}
CONF

    # NextBSD's pkg-static, not the build VM's own pkg: the packages carry
    # the NextBSD ABI, which only NextBSD's pkg knows (nextbsd-contrib
    # src/pkg, patch 0005); FreeBSD's pkg stops at "Unknown OS 'NextBSD'".
    # The same tool nextbsd-pkg builds the repository with: the
    # nextbsd-contrib `continuous` pkg artifact for the BUILD HOST's arch
    # (amd64 in CI, whatever arch is being imaged -- it is a static binary
    # and only untars packages here, never runs them). The workflow
    # downloads it into art/tool/ before the VM starts; a hand run fetches
    # it. pkg-static is built against the releng/15.1 base, so the build VM
    # must be FreeBSD 15.1 or newer. NextBSD's pkg reads /private/etc/pkg.conf
    # and /private/etc/pkg/, which the VM doesn't have, so it gets an
    # explicit empty config (-C) and the isolated repo directory (-R).
    NBPKG_HOST=$(uname -m)
    NBPKG_TGZ="$ROOT/art/tool/nextbsd-contrib-pkg-${NBPKG_HOST}.tar.gz"
    if [ ! -s "$NBPKG_TGZ" ]; then
        mkdir -p "$ROOT/art/tool"
        fetch -o "$NBPKG_TGZ" \
            "https://github.com/nextbsd/nextbsd-contrib/releases/download/${BUILD_RELEASE}/nextbsd-contrib-pkg-${NBPKG_HOST}.tar.gz"
    fi
    NBTOOL="$WORK/nbpkg"; mkdir -p "$NBTOOL/root"
    tar -C "$NBTOOL/root" -xzf "$NBPKG_TGZ" ./usr/sbin/pkg-static
    : > "$NBTOOL/pkg.conf"

    # Install into $RF. `-r` sets the install root (host-driven, not chroot).
    # The target ABI goes in the ENVIRONMENT, not `-o ABI=`: with -r, pkg
    # would otherwise derive it from the (still empty) root.
    #   ABI=NextBSD:27:<arch>  -- for arm64 we cross-install aarch64 packages
    #                            in the x86 VM; nothing from them is executed.
    #   OSVERSION=2700000      -- pkg requires OSVERSION when ABI is set; it is
    #                            the stamp every NextBSD package carries.
    export ASSUME_ALWAYS_YES=yes
    export ABI="$NB_ABI" OSVERSION="$NBOSVERSION"
    PKG="$NBTOOL/root/usr/sbin/pkg-static -C $NBTOOL/pkg.conf -R $NBREPO -r $RF"
    $PKG --version
    # A pkg-static from before nextbsd-contrib's patch 0005 stops here with
    # "Unknown OS 'NextBSD' in ABI string".
    _tabi=$($PKG config ABI) || _tabi=
    [ "$_tabi" = "$ABI" ] || { echo "ERROR: nextbsd-contrib's pkg-static does not know the ABI ${ABI} (got '${_tabi}'); it needs nextbsd-contrib's patch 0005 (nextbsd-kernel#376)" >&2; exit 1; }

    # Apple /private layout BEFORE anything is installed: etc, var and tmp
    # are relative symlinks into private/ from the start, as on Darwin. pkg's
    # database and cache then land in private/var through /var, and a package
    # that ships /private/... (NextBSD-userland ships
    # /private/var/log/com.apple.launchd) lands in the same directories.
    # Laying the tree first and moving var into private/ afterwards nested
    # it as private/var/var once a package had created private/var, which
    # stranded the package database there: the image's `pkg info` listed
    # only pkg, and the 101 MiB package cache escaped step 5b's clean.
    mkdir -p "$RF/private/etc" "$RF/private/var" "$RF/private/tmp"
    for _pd in etc var tmp; do
        ln -s "private/$_pd" "$RF/$_pd"
    done

    $PKG update -f
    # NB_META must be in the catalogue. NextBSD-server falls back to
    # NextBSD-everything for a repo published before nextbsd/nextbsd#680;
    # NextBSD-desktop has no fallback (no desktop without it).
    if [ -z "$($PKG rquery -r NextBSD '%n' "$NB_META" 2>/dev/null || true)" ]; then
        if [ "$NB_META" = NextBSD-server ] \
           && [ -n "$($PKG rquery -r NextBSD '%n' NextBSD-everything 2>/dev/null || true)" ]; then
            echo "==> the NextBSD repo has no NextBSD-server (published before nextbsd/nextbsd#680); installing NextBSD-everything"
            NB_META=NextBSD-everything
        else
            echo "ERROR: the NextBSD repo ($PKG_REPO_URL) has no $NB_META" >&2
            exit 1
        fi
    fi
    echo "==> pkg install $NB_META into $RF (ABI=$ABI OSVERSION=$OSVERSION)"
    $PKG install -y "$NB_META"

    # A Desktop image boots into the graphical login: NextBSD-desktop-apps'
    # post-install script (Lua, which pkg runs against the -r root) enables
    # org.nextbsd.WindowServer and org.nextbsd.loginwindow in launchd's
    # overrides database, as `launchctl load -w` does. Check it did, and that
    # the jobs it enabled are there, rather than ship a Desktop image that
    # boots to a text console (nextbsd/nextbsd#678).
    if [ "$VARIANT" = Desktop ]; then
        for _f in System/Library/CoreServices/WindowServer \
                  System/Library/LaunchDaemons/org.nextbsd.WindowServer.plist \
                  System/Library/LaunchDaemons/org.nextbsd.loginwindow.plist; do
            [ -e "$RF/$_f" ] || { echo "ERROR: NextBSD-desktop installed no /$_f" >&2; exit 1; }
        done
        _ovr="$RF/private/var/db/launchd.db/com.apple.launchd/overrides.plist"
        for _l in org.nextbsd.WindowServer org.nextbsd.loginwindow; do
            grep -A 3 "<key>$_l</key>" "$_ovr" 2>/dev/null | grep -q '<false/>' || {
                echo "ERROR: $_l is not enabled in /var/db/launchd.db/com.apple.launchd/overrides.plist (NextBSD-desktop-apps' post-install script)" >&2
                exit 1
            }
        done
        echo "==> desktop: org.nextbsd.WindowServer and org.nextbsd.loginwindow start at boot"
    fi

    # The boot splash comes with the desktop (nextbsd/nextbsd#1136): the
    # loader boots text unless a loader.conf.d file sets boot_splash="YES",
    # and only NextBSD-bootloader-splash, which the desktop requires, does.
    # A Server image has none and boots to a muted text console.
    _splashers=$(grep -ls '^[[:space:]]*boot_splash[[:space:]]*=' \
        "$RF"/boot/loader.conf "$RF"/boot/loader.conf.d/*.conf 2>/dev/null | wc -l | tr -d ' ')
    # A repository published before the package (and the loader change it
    # ships with) has neither: its loader still shows the splash on its own.
    if [ "$VARIANT" = Desktop ] && [ -z "$($PKG rquery -r NextBSD '%n' NextBSD-bootloader-splash 2>/dev/null || true)" ]; then
        echo "==> desktop: the NextBSD repo has no NextBSD-bootloader-splash yet (published before nextbsd/nextbsd#1136); its loader shows the splash unasked"
    elif [ "$VARIANT" = Desktop ]; then
        [ "$_splashers" = 1 ] && grep -qsx 'boot_splash="YES"' "$RF/boot/loader.conf.d/bootsplash-enable.conf" || {
            echo "ERROR: a Desktop image needs exactly one boot_splash setter, /boot/loader.conf.d/bootsplash-enable.conf (NextBSD-bootloader-splash); found $_splashers" >&2
            exit 1
        }
        echo "==> desktop: graphical boot (boot_splash=\"YES\")"
    else
        [ "$_splashers" = 0 ] || {
            echo "ERROR: a Server image boots text, but a loader.conf file sets boot_splash:" >&2
            grep -ls '^[[:space:]]*boot_splash[[:space:]]*=' "$RF"/boot/loader.conf "$RF"/boot/loader.conf.d/*.conf >&2 || true
            exit 1
        }
        echo "==> server: text boot (no boot_splash)"
    fi
fi

# Fail loudly if the assembly laid down nothing (empty rootfs -> later steps
# die with confusing errors). The user /etc config is seeded from
# nextbsd-overlays below (deliberately NOT package-owned), so guard on a
# core binary both modes must provide.
[ -x "$RF/sbin/launchd" ] || { echo "ERROR: $ASSEMBLY assembly produced no /sbin/launchd" >&2; exit 1; }

# Runtime skeleton + the nextbsd-overlays /etc seed (steps 3 + 3b). In PKG
# mode build.sh does them (the /private symlinks were laid in step 2, before
# pkg ran, and the admin-owned /etc is deliberately NOT package-owned so
# `pkg upgrade` can never clobber it). In ARTIFACTS mode the shared assembly
# script (step 2) has already done all of it, hence the mode gate.
if [ "$ASSEMBLY" = pkg ]; then
# ---------------------------------------------------------------------------
# 3. Runtime skeleton. (The /private layout itself is laid in step 2,
#    before pkg installs anything.)
# ---------------------------------------------------------------------------

# 3b. Seed the admin-owned /etc from nextbsd-overlays. These are laid down by
#     the assembler, NOT any package, so `pkg upgrade` never clobbers a user's
#     accounts / SSH / PAM config. Cloned fresh each build so a new image always
#     carries the current defaults.
#     The files on its system-files list are the NextBSD-overlays package's
#     (nextbsd/nextbsd-overlays#43), installed in step 2: they are not copied,
#     so the image holds exactly what the package database says.
OVL="$WORK/nextbsd-overlays"
rm -rf "$OVL"
git clone --depth 1 --branch "$OVERLAYS_REF" https://github.com/nextbsd/nextbsd-overlays "$OVL"
[ -s "$OVL/system-files" ] || { echo "ERROR: nextbsd-overlays has no system-files list" >&2; exit 1; }
sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$OVL/system-files" | while IFS= read -r _pat; do
    ( cd "$OVL/rootfs" && for _f in $_pat; do
        [ -e "$RF/$_f" ] || [ -L "$RF/$_f" ] || { echo "ERROR: the NextBSD-overlays package did not install /$_f" >&2; exit 1; }
        rm "$_f"
    done ) || exit 1
done || exit 1
cp -R "$OVL/rootfs/." "$RF/"
chmod 0600 "$RF/private/etc/master.passwd"
# sudo refuses a sudoers that is not mode 0440; git stores the overlay's as 0644.
[ -f "$RF/private/etc/sudoers" ] && chmod 0440 "$RF/private/etc/sudoers"
[ -s "$RF/private/etc/master.passwd" ] || { echo "ERROR: nextbsd-overlays seed produced no master.passwd" >&2; exit 1; }

# launchd -w job-overrides DB dir so launchd loads cleanly at boot.
mkdir -p "$RF/private/var/db/launchd.db/com.apple.launchd"
# /var skeleton + utmpx (PAM pam_open_session needs utx.* or login aborts).
mkdir -p "$RF/var/run" "$RF/var/log" "$RF/var/db" "$RF/var/empty" \
         "$RF/var/tmp" "$RF/tmp" "$RF/dev"
chmod 1777 "$RF/tmp" "$RF/var/tmp"
# /usr/share/locale must exist or locale(1) err()s on opendir before it can
# even list the built-in C/POSIX locales (init_locales_list() aborts). The
# curated base ships no locale data; create the dir so the C locale works.
mkdir -p "$RF/usr/share/locale"
: > "$RF/var/run/utx.active"; : > "$RF/var/log/utx.lastlogin"; : > "$RF/var/log/utx.log"
chmod 644 "$RF/var/run/utx.active" "$RF/var/log/utx.lastlogin" "$RF/var/log/utx.log"
mkdir -p "$RF/root"; chmod 0700 "$RF/root"
fi

# ---------------------------------------------------------------------------
# 4. Regenerate /etc databases from the package's master.passwd/login.conf.
#    HOST-DRIVEN (no chroot) so this runs for aarch64 in the x86 VM too:
#    pwd_mkdb/cap_mkdb output is arch-neutral (both targets little-endian).
# ---------------------------------------------------------------------------
chown -RH 0:0 "$RF/etc" 2>/dev/null || true
pwd_mkdb -p -d "$RF/etc" "$RF/etc/master.passwd"
[ -f "$RF/etc/login.conf" ] && cap_mkdb "$RF/etc/login.conf"
[ -f "$RF/usr/share/misc/termcap" ] && cap_mkdb "$RF/usr/share/misc/termcap" || true
# CA trust store for the SHIPPED image (best-effort; the package ships cert.pem).
env DESTDIR="$RF" certctl rehash 2>/dev/null || true

# The three pkg-specific blocks that follow (5: in-image repo config check,
# 5b: pkglist bake, 5b: residue clean) run ONLY in pkg assembly mode. An
# artifacts (manual) image carries no pkg database and no cached tarballs —
# all three are skipped there.
if [ "$ASSEMBLY" = pkg ]; then
# ---------------------------------------------------------------------------
# 5. pkg config in the SHIPPED image. build.sh writes none (#545): NextBSD's
#    pkg (nextbsd-contrib src/pkg, patch 0002) reads /private/etc/pkg.conf and
#    the repos in /private/etc/pkg/, then /usr/local/etc/pkg/repos/, and
#    nextbsd-overlays (seeded in step 3b) ships exactly two files there:
#      - /private/etc/pkg.conf: IGNORE_OSVERSION only. No ABI pin: on the
#        installed system NextBSD's pkg computes NextBSD:27:<arch> itself
#        (nextbsd-contrib src/pkg, patch 0005), the ABI the packages and the
#        image's package database (installed above with ${NB_ABI}) carry.
#      - /private/etc/pkg/NextBSD.conf: the nextbsd-pkg continuous-${MACHINE}
#        flat repo, priority 100, unsigned (GitHub assets).
#    NextBSD ships no FreeBSD repo config (nextbsd-kernel#376): there is no
#    /usr/local/etc/pkg/repos/FreeBSD.conf, and /usr/local/etc/pkg/ is not
#    created. The NextBSD repo is the only repo the image knows; anything that
#    wants FreeBSD's packages (a user, by hand, or Gershwin's own setup)
#    writes its own config under /usr/local/etc/pkg/repos/. No
#    /usr/local/etc/pkg.conf is written: pkg's config lives in /private/etc.
#    The FreeBSD pkgbase base/kmods repos are never shipped; they stay on the
#    build VM (its own /etc/pkg).
# ---------------------------------------------------------------------------
for _pc in pkg.conf pkg/NextBSD.conf; do
    [ -s "$RF/private/etc/$_pc" ] || { echo "ERROR: no /private/etc/$_pc (nextbsd-overlays)" >&2; exit 1; }
done
# NextBSD.conf is a link to the channel's own file (nextbsd/nextbsd#799):
# nextbsd-overlays' main branch links channels/continuous.conf and its beta
# branch channels/beta.conf, and the channel files are NextBSD-overlays'.
# A plain file, a link to another channel or a dangling link (packages from
# before the channel files) fails here, not on someone's computer.
_link=$(readlink "$RF/private/etc/pkg/NextBSD.conf" || true)
[ "$_link" = "channels/${NB_CHANNEL}.conf" ] ||
    { echo "ERROR: /private/etc/pkg/NextBSD.conf links to '${_link}', not channels/${NB_CHANNEL}.conf" >&2; exit 1; }
grep -q "releases/download/${NB_CHANNEL}-" "$RF/private/etc/pkg/channels/${NB_CHANNEL}.conf" ||
    { echo "ERROR: channels/${NB_CHANNEL}.conf does not point at nextbsd-pkg's ${NB_CHANNEL} release" >&2; exit 1; }
echo "==> channel: ${NB_CHANNEL} (/private/etc/pkg/NextBSD.conf -> ${_link})"

# ---------------------------------------------------------------------------
# 5b. Bake pkglist.txt packages into the shipped rootfs, so BOTH the published
#     .img and .iso (same rootfs) ship them out of the box. They come from the
#     NextBSD repo only, through the same isolated REPOS_DIR ($NBREPO) as
#     $NB_META above, so pkg ignores the build VM's own signed repos
#     (which jam the SAT solver) and never reaches pkg.FreeBSD.org. Empty
#     since #545: pkg comes from the NextBSD repo through NextBSD-server.
#     pkg resolves each package's full dependency closure automatically — no
#     manual runtime-lib audit (unlike the base srclist); the libscan step
#     below then re-verifies the closure over the whole rootfs.
#     It uses the same NextBSD pkg-static ($PKG) with the NextBSD ABI; ABI /
#     OSVERSION / ASSUME_ALWAYS_YES are still exported, and the NextBSD
#     catalogue is still fresh, from the $NB_META install above.
# ---------------------------------------------------------------------------
if [ -f "$ROOT/pkglist.txt" ]; then
    EXTRA_PKGS=$(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$ROOT/pkglist.txt" | tr '\n' ' ')
    if [ -n "$EXTRA_PKGS" ]; then
        echo "==> installing pkglist.txt packages from the NextBSD repo: $EXTRA_PKGS"
        $PKG install -y $EXTRA_PKGS
    fi
fi

# ---------------------------------------------------------------------------
# 5b. Drop pkg's build residue before makefs bakes the tree in. Two separate
#     things accumulate in the rootfs, and neither is needed at runtime:
#
#       - the downloaded package tarballs, in PKG_CACHEDIR (/var/cache/pkg).
#         Every install above ($NB_META, then pkglist.txt) leaves its
#         .pkg files there. `pkg clean -a` is scoped to exactly this.
#       - the fetched repository catalogue, in PKG_DBDIR
#         (/var/db/pkg/repos/<repo>/db), written by the `pkg update` above.
#         `pkg clean` does NOT touch these and there is no pkg subcommand that
#         does, so they have to go by hand.
#
#     Both of those are the pkg-visible paths; on disk they live under
#     private/var, since step 2 made /var a relative symlink -> private/var.
#     `pkg -r` walks that symlink (only a *trailing* symlink wouldn't be
#     followed), so the clean below resolves to private/var/cache/pkg; the rm
#     names private/ explicitly, as the rest of this script does.
#
#     Both regenerate on the installed system: pkg redownloads a tarball when
#     asked to install, and refetches a catalogue on any install/fetch/search
#     (REPO_AUTOUPDATE defaults to YES) or an explicit `pkg update`.
#     The catalogues are not small — on gershwin-on-freebsd the upstream
#     `latest` catalogue grew 71 MiB -> 1.66 GiB, shipped twice, which added
#     3.3 GiB to the staged tree and ~446 MiB to the compressed image, and the
#     bloated /var then OOM'd that project's boot test.
#     Runs before ALL THREE consumers: the rw disk image (step 6), the compact
#     rootfs.uzip (step 7), and the mfsroot.
#     KEEP: /private/etc/pkg.conf and /private/etc/pkg/ — the repo *config*
#     from nextbsd-overlays (step 5), which the shipped system needs so
#     `pkg install` works out of the box — and
#     private/var/db/pkg/local.sqlite, the installed-package registry.
#     The catalogues under private/var/db/pkg/repos are named per repo (only
#     NextBSD: it is the only repo the build fetches); all of them go.
#     Host-driven via `pkg -r`, matching the rest of this script (no chroot),
#     and with the same NextBSD pkg-static that wrote the database.
# ---------------------------------------------------------------------------
echo "==> pkg clean: drop cached tarballs + fetched repository catalogues"
$PKG clean -a -y || true
# pkg clean leaves anything it does not recognise as its own (and its failure
# is ignored above), so empty the cache directory itself: no downloaded
# package ships in the image. The directory stays, as pkg expects it.
find "$RF/private/var/cache/pkg" -mindepth 1 -delete 2>/dev/null || true
rm -rf "$RF/private/var/db/pkg/repos"
else
    echo "==> artifacts mode: no pkg database, no residue to clean"
fi

# ---------------------------------------------------------------------------
# 6. Version identity (nextbsd/nextbsd#536). The single source is Darwin's
#    /System/Library/CoreServices/SystemVersion.plist, which NextBSD-server
#    owns (NextBSD-everything before nextbsd/nextbsd#680; NextBSD-desktop
#    requires NextBSD-server, so a Desktop image has it too): ProductName NextBSD, ProductVersion 27.0.0 (the kernel's
#    kern.osrelease) and ProductBuildVersion <build> (nextbsd-pkg's run
#    number), the same two values as the package version 27.0.0.<build>.
#    Every reader takes them from the installed plist, so a fresh image and a
#    `pkg upgrade`d system show the same thing:
#      - sw_vers(1) (nextbsd-userland) reads the plist itself;
#      - /bin/nextbsd-version, written below, reads it each time it runs;
#      - /etc/os-release, which the login banner (nextbsd-fetch, PRETTY_NAME)
#        reads, is generated from it: here for the image, and on the installed
#        system by NextBSD-server's Lua post-install script, which pkg runs
#        on every install and upgrade of the package. Both write these lines.
#    Packages from before nextbsd-pkg shipped the plist have none; then all
#    three fall back to IMG_DATE, as before.
# ---------------------------------------------------------------------------
SYSVER_PLIST=/System/Library/CoreServices/SystemVersion.plist
# plist_string <key> <file>: a <string> value of an XML plist, the way
# nextbsd-pkg writes this one (each <key> followed by its <string>).
plist_string() {
    awk -v k="<key>$1</key>" 'index($0, k) {
        if ($0 !~ /<string>/) getline
        if (match($0, /<string>[^<]*<\/string>/)) print substr($0, RSTART + 8, RLENGTH - 17)
        exit
    }' "$2"
}
NB_NAME= NB_VERSION= NB_BUILD=
if [ -f "$RF$SYSVER_PLIST" ]; then
    NB_NAME=$(plist_string ProductName "$RF$SYSVER_PLIST")
    NB_VERSION=$(plist_string ProductVersion "$RF$SYSVER_PLIST")
    NB_BUILD=$(plist_string ProductBuildVersion "$RF$SYSVER_PLIST")
fi
if [ -n "$NB_NAME" ] && [ -n "$NB_VERSION" ] && [ -n "$NB_BUILD" ]; then
    echo "==> version: $NB_NAME $NB_VERSION ($NB_BUILD), from $SYSVER_PLIST"
    # The same lines NextBSD-server's post-install script writes.
    cat > "$RF/etc/os-release" <<OSREL
NAME="${NB_NAME}"
VERSION="${NB_VERSION} (${NB_BUILD})"
VERSION_ID="${NB_VERSION}"
BUILD_ID="${NB_BUILD}"
PRETTY_NAME="${NB_NAME} ${NB_VERSION} (${NB_BUILD})"
ID=nextbsd
ID_LIKE=freebsd
HOME_URL="https://nextbsd.org"
OSREL
    # Image and ISO names: NextBSD-<Variant>-<arch>-27.0.0-<build>. It starts with a
    # digit, like the datestamp did, so the workflow's [0-9]* globs still
    # tell it from the rpi5 board image.
    IMG_STAMP="${NB_VERSION}-${NB_BUILD}"
else
    echo "==> version: no $SYSVER_PLIST in the installed packages (from before nextbsd/nextbsd#536); using $IMG_DATE"
    cat > "$RF/etc/os-release" <<OSREL
NAME="NextBSD"
PRETTY_NAME="NextBSD ${IMG_DATE}"
ID=nextbsd
ID_LIKE=freebsd
VERSION="${IMG_DATE}"
VERSION_ID="15.1"
HOME_URL="https://nextbsd.org"
OSREL
    IMG_STAMP="$IMG_DATE"
fi
# /bin/nextbsd-version (if the userland package didn't ship one): prints
# `NextBSD 27.0.0 (<build>)` from the installed plist each time it runs, so it
# follows `pkg upgrade`; the image's IMG_DATE only when there is no plist.
if [ ! -x "$RF/bin/nextbsd-version" ]; then
    cat > "$RF/bin/nextbsd-version" <<NBV
#!/bin/sh
# nextbsd-version: the installed NextBSD version and build, from
# ${SYSVER_PLIST}, which NextBSD-server installs and
# pkg upgrade replaces (nextbsd/nextbsd#536, #680). sw_vers(1) reads the same file.
p=${SYSVER_PLIST}
s() {
	awk -v k="<key>\$1</key>" 'index(\$0, k) {
		if (\$0 !~ /<string>/) getline
		if (match(\$0, /<string>[^<]*<\\/string>/)) print substr(\$0, RSTART + 8, RLENGTH - 17)
		exit
	}' "\$p" 2>/dev/null
}
n=\$(s ProductName) v=\$(s ProductVersion) b=\$(s ProductBuildVersion)
if [ -n "\$n" ] && [ -n "\$v" ] && [ -n "\$b" ]; then
	echo "\$n \$v (\$b)"
else
	# No plist: packages from before it existed. The image's build stamp.
	echo "NextBSD ${IMG_DATE}"
fi
NBV
    chmod 0555 "$RF/bin/nextbsd-version"
fi

# Retire the kld* user CLIs (#193, Apple-shape): macOS ships kextload/kextstat,
# not kldload — only the CLI front-ends go; the kld*(2) syscalls stay, and
# kext_tools (userland) provides the kext* replacements. The curated base ships
# only kldxref (rm the whole set anyway; harmless if a name is absent). The
# kernel has NO_MODULES, so no linker.hints to generate.
rm -f "$RF/sbin/kldload" "$RF/sbin/kldunload" "$RF/sbin/kldstat" \
      "$RF/sbin/kldconfig" "$RF/usr/sbin/kldxref" \
      "$RF/usr/lib/debug/usr/sbin/kldxref.debug"

# Bake root:wheel ownership across the tree before the media tail (which also
# re-chowns before makefs, but do it here so the pkg-installed perms are sane).
chown -R 0:0 "$RF" 2>/dev/null || true

#
# 6. assemble the bootable GPT disk image (BIOS + UEFI, rw UFS root).
#    No /etc/fstab is shipped (nextbsd-overlays#5, as on macOS since 10.4):
#    the kernel mounts the freebsd-ufs partition read-only from its baked-in
#    ROOTDEVNAME (nextbsd-kernel config/NEXTBSD, #188), and launchd PID 1
#    fscks it and remounts it rw,noatime before starting any daemon
#    (nextbsd-userland#185). nextbsd-overlays rootfs/boot/loader.conf.d/
#    carries the remaining loader settings.
#    No cd9660, no uzip, no unionfs, no ramdisk pivot.
#
CONTENT_BYTES=$(du -sk "$WORK/rootfs" | awk '{print $1*1024}')
echo "==> rootfs content = $CONTENT_BYTES bytes ($((CONTENT_BYTES / 1024 / 1024)) MiB)"

# 5z. ELF shared-library closure check. overlay-first builds the base from
#     a curated srclist; any tool whose NEEDED soname isn't provided in the
#     rootfs fails at ld-elf.so.1 load time (e.g. /sbin/mount needing the
#     silently-pkgbase-provided libxo.so.0 -> launchd's rw remount exited 1
#     -> read-only root). Scan every ELF's NEEDED entries against the .so
#     files actually present in the rootfs and report any with no provider.
#     Diagnostic only (never fatal): surfaces the COMPLETE missing-lib set
#     in one build instead of one boot-failure round-trip per missing lib.
echo "==> [libscan] ELF shared-library closure over rootfs"
( set +e
  RF="$WORK/rootfs"
  find "$RF" \( -name '*.so' -o -name '*.so.*' \) \( -type f -o -type l \) \
      -exec basename {} \; 2>/dev/null | sort -u > /tmp/provided.txt
  : > /tmp/needed.txt
  find "$RF/bin" "$RF/sbin" "$RF/usr/bin" "$RF/usr/sbin" "$RF/libexec" \
       "$RF/lib" "$RF/usr/lib" "$RF/usr/libexec" -type f 2>/dev/null | while IFS= read -r f; do
    readelf -d "$f" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p'
  done | sort -u > /tmp/needed.txt
  echo "    provided .so files: $(wc -l < /tmp/provided.txt), distinct NEEDED sonames: $(wc -l < /tmp/needed.txt)"
  miss=0
  while IFS= read -r so; do
    [ -z "$so" ] && continue
    grep -qx "$so" /tmp/provided.txt || { echo "    MISSING: $so"; miss=$((miss+1)); }
  done < /tmp/needed.txt
  echo "    total NEEDED sonames with no provider in rootfs: $miss"
)
echo "==> [libscan] end"

# 5z-rpi. The Pi boots through U-Boot and loader.efi (#687), and the loader
#     reads the kernel from the root file system: /boot/kernel.RPI5/kernel,
#     which the arm64 NextBSD-kernel package ships (nextbsd-pkg#53), so
#     pkg upgrade updates it. loader.conf.d/rpi5.conf picks it. Root needs
#     no line here: the kernel's ROOTDEVNAME is ufs:/dev/ufs/ROOTFS, and an
#     install gets its own (the installer's step 5b; none at all on ZFS,
#     where the loader passes the pool's bootfs).
if [ "$BOARD" = rpi500 ]; then
    _rk="$WORK/rootfs/boot/kernel.RPI5/kernel"
    if [ ! -f "$_rk" ]; then
        echo "ERROR: no /boot/kernel.RPI5/kernel in the rootfs." >&2
        echo "       The arm64 NextBSD-kernel package ships it from nextbsd-pkg#53 on;" >&2
        echo "       an older package can't boot a Pi through the loader." >&2
        exit 1
    fi
    if [ "$(od -An -tx1 -N4 "$_rk" | tr -d ' \n')" != 7f454c46 ]; then
        echo "ERROR: $_rk is not an ELF." >&2
        exit 1
    fi
    mkdir -p "$WORK/rootfs/boot/loader.conf.d"
    cat > "$WORK/rootfs/boot/loader.conf.d/rpi5.conf" <<'RPIEOF'
# Raspberry Pi 5 family (nextbsd/nextbsd#687): the firmware starts U-Boot,
# U-Boot starts loader.efi, and the loader boots this board's kernel, not the
# generic /boot/kernel/kernel. Both come from the NextBSD-kernel package.
kernel="kernel.RPI5"
RPIEOF
    echo "==> rpi500: loader.conf.d/rpi5.conf (kernel.RPI5, $(wc -c < "$_rk" | tr -d ' ') bytes)"
fi

# 6a. root UFS — content plus ~1.5 GB read-write headroom. UFS label
#     "ROOTFS" matches the kernel's baked-in ROOTDEVNAME
#     (ufs:/dev/ufs/ROOTFS, #188). softupdates for crash resilience.
# Force the ENTIRE staged tree to root:wheel (uid/gid 0) before makefs records
# it. makefs bakes in the staging tree's on-disk ownership, but the tree is
# assembled by the unprivileged build user: mkdir'd top-level dirs (/, /usr,
# /boot, /private) take the builder's gid via BSD parent-group inheritance, and
# anything cp'd/extracted from build-user-owned sources keeps its 1001:1001
# ownership. Both leaked into shipped images (e.g. / as root:1001, /usr /boot
# /private as 1001:1001). A blanket recursive chown fixes them all. We run as
# root, so setuid/setgid bits on already-0:0 files are preserved. This also
# subsumes the old narrow chown of / + System/Library/Extensions (OSKext's
# cache-dir walk requires / owned by root, else "Can't create kext cache
# under / - owner not root").
chown -R 0:0 "$WORK/rootfs"
echo "==> makefs ffs (rw root, +1.5G headroom)"
makefs -t ffs -B little \
    -o version=2,label=ROOTFS,softupdates=1 \
    -b 1500m \
    "$WORK/rootfs.ufs" "$WORK/rootfs"
ls -lh "$WORK/rootfs.ufs"

# TRIM (nextbsd/nextbsd#921). makefs has no option for the UFS trim flag, so
# the root shipped with "trim: disabled" and never told the SD card, SSD or
# stick which blocks were free. The medium's flash translation layer then
# keeps copying data that is already deleted, and writes get slower as the
# medium fills and ages. It only helps where the disk driver passes
# BIO_DELETE on to the medium (on the Pi, sdda as an SD erase).
# tunefs takes a disk image file as well as a device (libufs opens regular
# files), so the flag is set on the file itself, before anything reads its
# superblock for the ufsid below (tunefs leaves fs_id alone).
echo "==> tunefs: enable TRIM on the root"
tunefs -t enable "$WORK/rootfs.ufs"
tunefs -p "$WORK/rootfs.ufs" 2>&1 | grep -q '^tunefs: trim: (-t) *enabled$' || {
    echo "ERROR: TRIM is not enabled on rootfs.ufs after tunefs -t enable" >&2
    tunefs -p "$WORK/rootfs.ufs" >&2 || true
    exit 1
}

# ---------------------------------------------------------------------------
# 6b-rpi. Raspberry Pi 500+ boot partition + MBR image   (BOARD=rpi500)
#
#   The BCM2712 bootloader lives in EEPROM: it reads config.txt off the first
#   FAT partition, picks and patches a DTB (memory size, MAC, the RP1 window)
#   and starts kernel=.
#
#   This image (install and live media) starts kernel8.img directly, so it
#   boots from SD, NVMe or a USB stick: the EEPROM firmware reads all three
#   itself (nextbsd#757). An INSTALLED system boots through u-boot.bin
#   instead (#693, nextbsd#687): U-Boot provides the EFI interface the firmware
#   lacks and starts FreeBSD's loader.efi from this partition, which boots
#   /boot/kernel.RPI5/kernel from the root file system -- so pkg upgrade
#   updates the kernel, and on a ZFS install the loader boots the pool's boot
#   environment. The installer (nextbsd-userland do-install.sh) sets that up
#   from the u-boot.bin and EFI/BOOT this partition carries; the medium itself
#   doesn't use them. U-Boot can't drive USB on a Pi 5 (it sits behind RP1),
#   which is why the medium doesn't boot through it.
#
#   This lane produces an .img and no .iso: the firmware looks for a FAT
#   partition holding config.txt, and an ISO 9660 image has neither.
#
#   Every boot-critical driver is still compiled into the board kernel, so the
#   kernel8.img fallback, which has no loader, boots too.
#
#   None of bootcode.bin / start*.elf / fixup*.dat belong here. Those are the
#   pre-2712 VideoCore boot chain; Raspberry Pi OS ships them only because one
#   boot partition serves every model back to the Pi 2. Measured on the board:
#   a 2712 boot partition needs exactly config.txt, a DTB, and the kernel.
#
#   The board kernel carries ROOTDEVNAME="ufs:/dev/ufs/ROOTFS" and
#   INIT_PATH=/sbin/launchd compiled in (nextbsd-kernel#11 / #180), so it
#   mounts root by GEOM label and execs launchd with no root tunable. The
#   loader, though, has to find /boot on the root: hence the BSD label below.
# ---------------------------------------------------------------------------
if [ "$BOARD" = rpi500 ]; then
    echo "==> rpi500: staging the FAT boot partition"
    BOOTSTAGE="$WORK/rpi-boot"
    rm -rf "$BOOTSTAGE"
    mkdir -p "$BOOTSTAGE"

    # kernel8.img is kernel.bin -- the kernel wrapped in an arm64 Linux Image
    # header -- and NOT /boot/kernel/kernel, which is an ELF the firmware will
    # not enter. Default to a package-provided one so a shipping board kernel
    # (nextbsd-kernel#85) drops straight in; KERNEL8 overrides it for a PR
    # build that pulls nextbsd-kernel's rpi500-kernel8-arm64 artifact instead.
    KERNEL8=${KERNEL8:-$RF/boot/kernel8.img}
    if [ ! -f "$KERNEL8" ]; then
        echo "ERROR: no kernel8.img to put on the boot partition." >&2
        echo "       Either set KERNEL8=/path/to/kernel.bin, or install a board" >&2
        echo "       kernel package that ships /boot/kernel8.img." >&2
        exit 1
    fi
    cp "$KERNEL8" "$BOOTSTAGE/kernel8.img"

    # Assert the Image header before shipping it. The firmware validates
    # nothing: hand it an ELF and it jumps into the ELF header, and the board
    # goes black with no console and no message. Everything fails as silence on
    # this hardware, so the checks that can happen here, happen here.
    # magic 0x644d5241 at offset 56, little-endian -> bytes 41 52 4d 64.
    MAGIC=$(dd if="$BOOTSTAGE/kernel8.img" bs=1 skip=56 count=4 2>/dev/null |
        od -An -tx1 | tr -d ' \n')
    if [ "$MAGIC" != "41524d64" ]; then
        echo "ERROR: $KERNEL8 carries no arm64 Image header." >&2
        echo "       magic at offset 56 = ${MAGIC:-<empty>}, expected 41524d64." >&2
        echo "       This looks like /boot/kernel/kernel (ELF) rather than kernel.bin." >&2
        exit 1
    fi
    echo "    kernel8.img $(ls -l "$BOOTSTAGE/kernel8.img" | awk '{print $5}') bytes, Image header ok"

    # U-Boot and loader.efi (#687), for the INSTALLED system. config.txt below
    # starts kernel8.img, so this medium boots from USB as well as SD and NVMe
    # (nextbsd#757: U-Boot can't drive USB on a Pi 5, it sits behind RP1). The
    # installer copies u-boot.bin and EFI/BOOT/BOOTAA64.EFI, FreeBSD's loader,
    # onto the installed disk and points its config.txt at u-boot.bin, and the
    # loader boots /boot/kernel.RPI5/kernel from the root file system.
    #
    # u-boot.bin comes from nextbsd-kernel-extensions' continuous-u-boot
    # release (beta-u-boot for Beta; nextbsd-kernel-extensions#41) with its
    # sha256; UBOOT overrides it with a local file.
    if [ -n "${UBOOT:-}" ]; then
        cp "$UBOOT" "$BOOTSTAGE/u-boot.bin"
    else
        _ubtag=${NB_CHANNEL}-u-boot
        _ubrel=https://github.com/nextbsd/nextbsd-kernel-extensions/releases/download/$_ubtag
        echo "==> fetching u-boot.bin from nextbsd-kernel-extensions $_ubtag"
        fetch_retry "$WORK/u-boot.bin.sha256" "$_ubrel/u-boot.bin.sha256" &&
            fetch_retry "$BOOTSTAGE/u-boot.bin" "$_ubrel/u-boot.bin" ||
            { echo "ERROR: no u-boot.bin from $_ubtag (nextbsd-kernel-extensions#41)" >&2; exit 1; }
        _want=$(awk '{print $1; exit}' "$WORK/u-boot.bin.sha256")
        _got=$(sha256 -q "$BOOTSTAGE/u-boot.bin" 2>/dev/null || sha256sum "$BOOTSTAGE/u-boot.bin" | awk '{print $1}')
        if [ "$_got" != "$_want" ]; then
            echo "ERROR: u-boot.bin sha256 $_got, expected $_want" >&2
            exit 1
        fi
    fi
    echo "    u-boot.bin $(wc -c < "$BOOTSTAGE/u-boot.bin" | tr -d ' ') bytes"
    mkdir -p "$BOOTSTAGE/EFI/BOOT"
    if [ -f "$WORK/rootfs/boot/loader_lua.efi" ]; then
        cp "$WORK/rootfs/boot/loader_lua.efi" "$BOOTSTAGE/EFI/BOOT/BOOTAA64.EFI"
    elif [ -f "$WORK/rootfs/boot/loader.efi" ]; then
        cp "$WORK/rootfs/boot/loader.efi" "$BOOTSTAGE/EFI/BOOT/BOOTAA64.EFI"
    else
        echo "ERROR: no loader.efi in rootfs/boot/" >&2
        exit 1
    fi
    echo "    EFI/BOOT/BOOTAA64.EFI from the rootfs loader"

    # The device tree must be Raspberry Pi's own. The firmware reads, patches
    # and hands over THIS blob, and its patching only understands the vendor
    # layout -- a DTB we compiled ourselves would arrive without the memory
    # node, the MAC, or the RP1 window fixed up. Measured on the board:
    # /proc/device-tree/compatible reads "raspberrypi,500 brcm,bcm2712" and the
    # firmware selects bcm2712-rpi-500.dtb, which is the 500+ too.
    : "${RPI_FIRMWARE_TAG:=1.20250430}"

    # Ship EVERY BCM2712 device tree and let the firmware pick.
    #
    # The firmware selects a DTB by board revision code, which is the mechanism
    # designed for exactly this -- "This selection is automatic, and allows the
    # same SD card image to be used in a variety of devices". Pinning
    # device_tree= to one file is what made this image Pi 500/500+ only: any
    # other board would have been handed a device tree for hardware it is not.
    #
    # Note there are three separate Pi 5 B blobs, because the firmware
    # distinguishes silicon steppings. That is also the reason this is not a
    # guarantee for untested boards -- see the coverage note below.
    RPI_DTBS="bcm2712-rpi-5-b bcm2712d0-rpi-5-b bcm2712-d-rpi-5-b \
              bcm2712-rpi-500 \
              bcm2712-rpi-cm5-cm4io bcm2712-rpi-cm5-cm5io \
              bcm2712-rpi-cm5l-cm4io bcm2712-rpi-cm5l-cm5io"
    if [ -n "${DTB:-}" ]; then
        echo "==> rpi500: using DTB override $DTB"
        cp "$DTB" "$BOOTSTAGE/$(basename "$DTB")"
    else
        for d in $RPI_DTBS; do
            _dtb="$DIST/${RPI_FIRMWARE_TAG}-${d}.dtb"
            if [ ! -f "$_dtb" ]; then
                echo "==> fetching ${d}.dtb from raspberrypi/firmware $RPI_FIRMWARE_TAG"
                fetch_retry "$_dtb" \
                    "https://raw.githubusercontent.com/raspberrypi/firmware/${RPI_FIRMWARE_TAG}/boot/${d}.dtb" ||
                    exit 1
            fi
            cp "$_dtb" "$BOOTSTAGE/${d}.dtb"
            # A flattened device tree opens with magic 0xd00dfeed, big-endian.
            MAGIC=$(dd if="$BOOTSTAGE/${d}.dtb" bs=1 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')
            if [ "$MAGIC" != "d00dfeed" ]; then
                echo "ERROR: ${d}.dtb is not a flattened device tree (magic=$MAGIC)." >&2
                exit 1
            fi
        done
        _lic="$DIST/${RPI_FIRMWARE_TAG}-LICENCE.broadcom"
        [ -f "$_lic" ] || fetch -o "$_lic" \
            "https://raw.githubusercontent.com/raspberrypi/firmware/${RPI_FIRMWARE_TAG}/boot/LICENCE.broadcom"
        cp "$_lic" "$BOOTSTAGE/LICENCE.broadcom"
    fi
    echo "    $(ls "$BOOTSTAGE"/*.dtb | wc -l | tr -d ' ') device trees, FDT magic ok"

    # Device-tree overlays (nextbsd#429).
    #
    # These have to be on the FAT32 firmware partition, which no package can
    # write: pkg(8) installs into the UFS root, and this partition is neither
    # mounted at install time nor in any package's file list. The image build
    # is the only thing that writes here, so it stages them.
    #
    # They come from nextbsd-kernel-extensions-graphics' continuous release, where they
    # are published alongside the kexts, so an overlay stays versioned with the
    # driver it enables -- the two must agree about the node's compatible
    # string.
    #
    # Missing overlays are fatal (nextbsd/nextbsd#552): the image would still
    # boot, but the KMS drivers could not bind, and nothing else would notice.
    _ovl="$DIST/rpi5-overlays.tar.gz"
    if [ ! -f "$_ovl" ]; then
        echo "==> fetching rpi5-overlays.tar.gz from nextbsd-kernel-extensions-graphics"
        fetch -o "$_ovl" \
            "https://github.com/nextbsd/nextbsd-kernel-extensions-graphics/releases/download/${BUILD_RELEASE}/rpi5-overlays.tar.gz" \
            || { echo "ERROR: no rpi5-overlays.tar.gz from nextbsd-kernel-extensions-graphics; KMS drivers would not bind (nextbsd#429)" >&2; exit 1; }
    fi
    if [ -s "$_ovl" ]; then
        mkdir -p "$BOOTSTAGE/overlays"
        tar -C "$BOOTSTAGE/overlays" -xzf "$_ovl"
        # The .dts sources ship in the same directory; the firmware only reads
        # .dtbo, so drop them rather than putting sources on a boot partition.
        rm -f "$BOOTSTAGE/overlays"/*.dts
        for _o in "$BOOTSTAGE/overlays"/*.dtbo; do
            [ -e "$_o" ] || continue
            MAGIC=$(dd if="$_o" bs=1 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')
            if [ "$MAGIC" != "d00dfeed" ]; then
                echo "ERROR: $(basename "$_o") is not a flattened device tree (magic=$MAGIC)." >&2
                exit 1
            fi
        done
        echo "    $(ls "$BOOTSTAGE/overlays"/*.dtbo 2>/dev/null | wc -l | tr -d ' ') overlays staged, FDT magic ok"
    fi

    cat > "$BOOTSTAGE/config.txt" <<CFG
# NextBSD on the Raspberry Pi 500+ (BCM2712).
#
# The EEPROM bootloader reads this file, picks and patches a device tree, and
# starts kernel=.
#
# On this medium that is kernel8.img, the board kernel, which the firmware
# starts directly with cmdline.txt as its command line. The firmware reads SD,
# NVMe and USB itself, so the medium boots from any of them (nextbsd/nextbsd#757).
#
# An installed system boots differently: the installer sets its kernel= to
# u-boot.bin, which starts FreeBSD's loader (EFI/BOOT/BOOTAA64.EFI) from that
# partition, which boots /boot/kernel.RPI5/kernel from the root file system
# with /boot/loader.conf, so pkg upgrade updates the kernel and boot
# environments work (nextbsd/nextbsd#687). U-Boot can't drive USB on a Pi 5,
# which is why the medium doesn't boot through it.
kernel=kernel8.img
cmdline=cmdline.txt
arm_64bit=1

# USB boot on a supply under 5 A. Below 5 A the firmware refuses to boot from
# USB ("USB boot requires high current (5 volt 5 amp) power supply") and caps
# the USB ports at 600 mA in total; this lifts the cap to 1.6 A, which a USB
# stick needs and the Pi 500+'s own 3 A supplies otherwise rule out. The cost:
# a power-hungry USB device on such a supply can pull the 5 V rail down. The
# installer leaves this line on the installed disk's config.txt too, where it
# only raises the port limit.
usb_max_current_enable=1

# Deliberately NO device_tree= line. The firmware selects the right blob for
# the board it is running on, from the ones shipped alongside this file --
# which is what lets one image serve the whole Pi 5 family. Pinning it here
# would hand every board but one a device tree for hardware it is not.

# The kernel's console is UART10 inside the BCM2712 at 0x10_7d00_1000 -- the
# 3-pin JST-SH debug header on the board, not the 40-pin GPIO header. Which
# UART that is gets decided by a compiled-in hw.uart.console, not by this file.
# enable_uart=1 is still required: it pins the VPU core clock, and without it
# the divisor moves with clock scaling and the console degrades to line noise
# partway through boot.
enable_uart=1

# Video. Without these the firmware sets up no display and allocates no
# framebuffer, vt(4) comes up as "init without driver", and the machine boots
# to a black screen -- which on this board is indistinguishable from a kernel
# that never started.
#
# max_framebuffers is what makes the firmware allocate one at all.
# display_auto_detect lets it probe and configure whatever is attached.
#
# hdmi_force_hotplug is the interesting one, and it is here deliberately.
# Measured on a Pi 500+: the firmware reported "hotplug 0" with a monitor
# attached and its EDID perfectly readable -- DDC works (pins 15/16), hotplug
# detect (pin 19) does not, which is what a micro-HDMI adapter that skips that
# pin looks like. Raspberry Pi OS has the same workaround in its own
# cmdline.txt as the "D" in video=HDMI-A-1:1280x720@60D, so the fault is
# common enough that their default image carries a fix for it.
#
# The cost is a few MB of framebuffer allocated on a headless machine. The
# alternative failure is a black screen with no message, on hardware whose
# only other console is a cable inside the case. Worth the trade here; it is
# also the first thing to remove if a display misbehaves.
max_framebuffers=2
display_auto_detect=1
hdmi_force_hotplug=1

# framebuffer_depth=32: the console's firmware framebuffer must be 32 bpp.
#
# Left unset, the firmware allocates 16 bpp (bootargs show
# bcm2708_fb.fbdepth=16). bcm2835_fbd(4) then asks it for 24, and the console
# comes up with a blue cast and text so dim it is nearly unreadable (nextbsd#429):
#
#   changing fb bpp from 16 to 24
#   fb0: 1920x1080(1920x1080@0,0) 24bpp     <- wrong, unreadable
#   keeping existing fb bpp of 32
#   fb0: 1920x1080(1920x1080@0,0) 32bpp     <- correct
#
# 24 bpp is three bytes per pixel with no padding; a driver writing 32-bit
# pixels into it lands a byte out of alignment on every pixel. With KMS it
# matters too: the boot splash is drawn into this framebuffer until
# VideoCore6KMS takes the display over, and at 16 bpp its #BEBEBE grey showed
# a green tint (204/209/203 on an HDMI capture of a Pi 5) that jumped to
# neutral at the takeover. Measured on a Pi 5 with these two lines: fb0 runs
# at 32 bpp and the grey stays 208/208/208 from the splash to the desktop.
# framebuffer_ignore_alpha=1 keeps the firmware from treating the unused
# fourth byte as alpha.
framebuffer_depth=32
framebuffer_ignore_alpha=1

# Deliberately NO hardcoded resolution. Forcing hdmi_group/hdmi_mode or
# framebuffer_width/height WAS measured to be ignored -- the firmware read
# EDID and chose 1920x1080 over the 720p asked for, which is the better
# answer and the one that works on someone else's monitor. Note that depth
# above is the exception: do not generalise "the framebuffer_* settings are
# ignored" from width and height, which is a mistake already made once.

# No VENDOR dtoverlay= or dtparam= lines. Every overlay in the vendor tree is
# written against Linux driver bindings; NextBSD reads the same device tree
# with its own drivers, and an overlay that renames or reparents a node moves
# it out from under the FreeBSD driver's compatible string. Add them one at a
# time, each with a boot that proves it.
#
# nextbsd-fkms is deliberately NOT enabled. It brings up the firmware-KMS node,
# which VideoCoreKMS.kext binds -- and firmware KMS cannot program a plane on
# 2712, because the firmware does not service SET_PLANE
# (nextbsd-kernel-extensions-graphics#48, measured). No planes means no hardware cursor.
#
# VideoCore6KMS.kext drives the same display directly and does not need that
# node. The two must never both be loaded, since they drive the same hardware,
# so leaving the node disabled removes the way to get that wrong.
#
# Verified on a Pi 500+ with this overlay disabled: VideoCore6KMS binds, EDID
# reads over the firmware mailbox, the connector reports the attached panel by
# name, and a modeset at its native 2560x1440@60 puts an image on screen with
# no errors.
#
# The overlay file still ships, so re-enabling it is a one-line change for
# anyone who wants to compare the two drivers.

# nextbsd-v3d enables v3d@2000000, which also ships disabled. Measured on a Pi
# 500+: the node comes up with the "disabled" gone and IRQs 70/71 resolved, and
# enabling it disturbs neither the firmware framebuffer nor firmware KMS -- fb0
# still comes up and vc4_fkms0 still attaches with /dev/dri/card0.
#
# It does NOT by itself give you 3D. Nothing in tree binds "brcm,2712-v3d", so
# /dev/dri stays card0 with no renderD128. GL additionally needs a v3d DRM
# driver, the drm_gpu_scheduler it depends on, and mesa-libs built with vc4 and
# v3d in GALLIUM_DRIVERS (nextbsd#427). Enabled now because the node has to be
# up before any of that can be developed against it.
dtoverlay=nextbsd-v3d

# nextbsd-vc4-kms enables the seven nodes the full KMS port needs: the vc6
# master, hvs, both pixelvalves, both HDMI controllers and ddc0. Measured on a
# Pi 500+: all seven come up with their IRQs assigned -- HVS with exactly 3
# (ch0/1/2-eof) and each HDMI with exactly 5 -- and firmware KMS still attached
# alongside them.
#
# Enabled, deliberately, even though vc4_kms.ko is not packaged yet: the driver
# is under active development on this hardware
# (nextbsd-kernel-extensions-graphics#51) and the nodes have to be enabled for it to
# bind at all. Shipping it disabled would mean hand-editing this file on the
# FAT32 partition after every image rebuild.
#
# It is harmless while nothing binds those nodes. It becomes MUTUALLY EXCLUSIVE
# with nextbsd-fkms the moment vc4_kms.ko is installed, because both drive the
# same display -- at which point exactly one of vc4_fkms and vc4_kms may be
# loaded. That is a driver/packaging decision, not a device-tree one, and this
# comment is where to start when it has to be made.
dtoverlay=nextbsd-vc4-kms

# U-Boot reads an NVMe drive through the external PCIe connector, which the
# firmware only enables with this (nextbsd/nextbsd#687).
dtparam=pciex1
CFG

    # FreeBSD's FDT bootargs parser takes the "FreeBSD:" prefix and reads what
    # follows as boot flags. The file ships with -M (boot_mutemsgs), so a Pi
    # booted from this medium is as quiet as every other NextBSD machine.
    #
    # -M has to be here, because nothing else on this path can set it
    # (nextbsd/nextbsd#865): the firmware starts the kernel directly, so no
    # loader reads nextbsd-overlays' loader.conf.d, and its
    # boot_mutemsgs="YES" (nextbsd#363) never becomes RB_MUTEMSGS. The kernel's
    # own parser (subr_boot.c boot_parse_arg) only turns dash flags into
    # boothowto; a name=value such as boot_mutemsgs=YES just becomes a kenv
    # variable, and only the loader runs boot_env_to_howto(). Without the
    # flag, the console was never muted on this medium: a Pi 500+ booted
    # from the USB image showed the kernel's shutdown text at Restart and
    # Shut Down, while the same board installed (U-Boot and loader.efi,
    # which read loader.conf.d) was silent.
    #
    # It used to say "FreeBSD: -v", from when this board was being brought up
    # and its serial log was the only instrument there was. That is no longer
    # the right default, and leaving it was a trap rather than a nicety:
    #
    #   - RB_VERBOSE is exactly what the mute exempts, so a -v that arrived
    #     would turn the quiet console off again on this board alone.
    #   - It used to not arrive at all: the kernel only honoured "FreeBSD:"
    #     at the very start of the line, and the firmware prepends its own
    #     parameters (nextbsd-kernel#93). That is fixed, and the line now does
    #     reach the kernel: measured on a Pi 500+ booting this medium from
    #     USB, vfs.root.mountfrom from cmdline.txt chose the root
    #     (nextbsd/nextbsd#757).
    #
    # So keep this line to what the medium needs. Replacing -M with -v is one
    # edit away for anyone debugging.
    #
    # The root is named by this build's UFS id, not the ufs/ROOTFS label
    # compiled into the kernel (nextbsd/nextbsd#757). Every NextBSD Pi image
    # labels its root ROOTFS, so a stick booted on a Pi that also holds an
    # image on SD or NVMe saw two ufs/ROOTFS providers, and the kernel mounted
    # whichever came first (measured on a Pi 500+: the stick's kernel on the
    # SD card's root). glabel names the same file system ufsid/<fs_id[0]>
    # <fs_id[1]>, unique to this build; fs_id sits 0x90 into the UFS2
    # superblock, which starts 64 KiB into the partition. The installer
    # rewrites this line for the disk it installs (vfs.root.mountfrom and
    # vfs.mountroot.timeout are replaced, other flags kept). The timeout:
    # a USB stick can attach after the first mount attempt
    # (nextbsd-userland#658).
    UFSID=$(od -An -tx4 -j $((65536 + 144)) -N8 "$WORK/rootfs.ufs" | awk 'NF == 2 {printf "%s%s", $1, $2}')
    MAGIC=$(od -An -tx4 -j $((65536 + 1372)) -N4 "$WORK/rootfs.ufs" | tr -d ' ')
    if [ "$MAGIC" != 19540119 ] || [ -z "$UFSID" ] || [ "$UFSID" = 0000000000000000 ]; then
        echo "ERROR: no UFS2 superblock in rootfs.ufs (magic ${MAGIC:-<empty>}); can't name the root by ufsid" >&2
        exit 1
    fi
    # The boot splash is opt-in (nextbsd/nextbsd#1136): the loader shows it
    # only when a loader.conf.d file sets boot_splash="YES", which the
    # desktop packages ship (NextBSD-bootloader-splash). This medium has no
    # loader, so the same setting goes on the kernel's command line, where
    # it becomes the kenv the kernel reads instead: a Desktop medium shows
    # the splash, a Server medium boots to a muted text console.
    _splash=
    if grep -qsx 'boot_splash="YES"' "$WORK"/rootfs/boot/loader.conf.d/*.conf; then
        _splash=" boot_splash=YES"
    fi
    echo "FreeBSD: -M vfs.root.mountfrom=ufs:/dev/ufsid/$UFSID vfs.mountroot.timeout=30${_splash}" > "$BOOTSTAGE/cmdline.txt"
    echo "    cmdline.txt: root ufsid/$UFSID${_splash:+, boot splash}"

    # 100 MB FAT32. sectors_per_cluster=1 keeps makefs above the 65525-cluster
    # floor that makes it FAT32 rather than silently falling back to FAT16,
    # which this bootloader will not read.
    echo "==> makefs msdos: rpi500 boot partition"
    makefs -t msdos \
        -o fat_type=32 -o sectors_per_cluster=1 -o volume_label=NEXTBSD \
        -s 102400k \
        "$WORK/rpiboot.img" "$BOOTSTAGE"

    # MBR, not GPT: matching the vendor layout measured on the board's own
    # NVMe (dos label, p1 type 0x0c FAT32-LBA, p2 the OS). fat32lba is that
    # 0x0c; a plain fat32 (0x0b) is CHS-addressed and the wrong type here.
    echo "==> mkimg: MBR disk image (FAT32 boot + freebsd root)"
    # NextBSD-<Variant>-rpi5-<stamp>.img: rpi5 where the other images carry
    # the arch, and the name the release publishes. The workflow's globs for
    # the arm64 images are anchored on the stamp's leading digit
    # (NextBSD-<Variant>-arm64-[0-9]*), so this one never matches them.
    IMG_NAME="NextBSD-${VARIANT}-rpi5-${IMG_STAMP}.img"
    # The root goes in a BSD label inside the freebsd slice, as on FreeBSD's
    # own Pi images and as the installer lays it out: loader.efi looks for
    # UFS in a label's partitions (#687). The kernel still finds it by its
    # GEOM label, ufs/ROOTFS.
    #
    # Every partition starts on a 4 MiB boundary (nextbsd/nextbsd#921), as
    # Raspberry Pi OS puts its FAT at sector 8192. mkimg's defaults packed
    # them: the FAT at sector 1, the slice at sector 204801 and the root at
    # byte 104866304, not even 4 KiB aligned. Every 32 KiB UFS block and
    # 4 KiB fragment then straddled the card's flash page and erase-block
    # boundaries, so most writes cost the card a read-modify-write: an A1
    # card rated at 500 random writes/s managed 150-200, ~10 ms each.
    #
    # How mkimg places partitions (usr.bin/mkimg, FreeBSD 15.1):
    #   - bsd rounds each start up to the physical block size, so -P 4m
    #     moves freebsd-ufs from sector 16 (after the 8 KiB boot block) to
    #     4 MiB into the slice, and the label and the rest of the slice
    #     stay as they were.
    #   - mbr rounds starts only to the track (-T, 1 sector here) and
    #     ignores -P, so each start is given as an absolute byte offset
    #     (":=<file>:<offset>"). The slice starts at the end of the FAT
    #     rounded up to the next 4 MiB, which makefs's exact 100 MiB makes
    #     104 MiB, and still holds if the FAT's size ever changes.
    ALIGN=4194304
    FAT_START=$ALIGN
    FAT_BYTES=$(wc -c < "$WORK/rpiboot.img" | tr -d ' ')
    SLICE_START=$(( (FAT_START + FAT_BYTES + ALIGN - 1) / ALIGN * ALIGN ))
    mkimg -s bsd -f raw -P "$ALIGN" \
        -p freebsd-ufs:="$WORK/rootfs.ufs" \
        -o "$WORK/rootslice.img"
    mkimg -s mbr -f raw \
        -p fat32lba:="$WORK/rpiboot.img:$FAT_START" \
        -p freebsd:="$WORK/rootslice.img:$SLICE_START" \
        -o "$WORK/$IMG_NAME"
    # Check the result rather than trust the arithmetic: MBR entries at
    # 446 + 16 * n, starting LBA at +8 (little-endian); the BSD label at
    # sector 1 of the slice, partition a's offset at 148 + 4 into it.
    _lba() { od -An -tu4 -j "$2" -N4 "$1" | tr -d ' '; }
    _fat=$(_lba "$WORK/$IMG_NAME" $((446 + 8)))
    _slice=$(_lba "$WORK/$IMG_NAME" $((446 + 16 + 8)))
    _ufs=$(_lba "$WORK/rootslice.img" $((512 + 148 + 4)))
    for _s in "$_fat" "$_slice" "$_ufs"; do
        if [ -z "$_s" ] || [ $((_s % (ALIGN / 512))) -ne 0 ] || [ "$_s" -eq 0 ]; then
            echo "ERROR: partition not 4 MiB aligned (FAT $_fat, slice $_slice, UFS +$_ufs sectors)" >&2
            exit 1
        fi
    done
    echo "    FAT at sector $_fat, freebsd slice at $_slice, UFS $_ufs sectors into the slice"
    ls -lh "$WORK/$IMG_NAME"

    echo "==> zip disk image"
    (cd "$WORK" && zip -9 "$OUT/${IMG_NAME}.zip" "$IMG_NAME")
    ls -lh "$OUT/${IMG_NAME}.zip"
    sha256 "$OUT/${IMG_NAME}.zip" 2>/dev/null || sha256sum "$OUT/${IMG_NAME}.zip"

    rm -f "$WORK/$IMG_NAME" "$WORK/rootfs.ufs" "$WORK/rootslice.img" "$WORK/rpiboot.img"
    echo "==> done: $OUT/${IMG_NAME}.zip"
    echo "    No ISO in this lane, by design -- see the comment above."
    exit 0
fi

# 6b. EFI System Partition — FAT, FreeBSD's loader.efi at the UEFI
#     fallback path /EFI/BOOT/BOOTX64.EFI. 33 MB / FAT32, matching
#     FreeBSD's own release images (a smaller ESP drops makefs to
#     FAT12, which some UEFI firmware rejects).
echo "==> building EFI System Partition"
ESPDIR="$WORK/esp-stage"
rm -rf "$ESPDIR"
mkdir -p "$ESPDIR/EFI/BOOT"
# UEFI removable-media fallback name is arch-specific: amd64 -> BOOTX64.EFI,
# arm64 -> BOOTAA64.EFI.
case "$ARCH" in arm64|aarch64) EFIFILE=BOOTAA64.EFI ;; *) EFIFILE=BOOTX64.EFI ;; esac
if [ -f "$WORK/rootfs/boot/loader_lua.efi" ]; then
    cp "$WORK/rootfs/boot/loader_lua.efi" "$ESPDIR/EFI/BOOT/$EFIFILE"
elif [ -f "$WORK/rootfs/boot/loader.efi" ]; then
    cp "$WORK/rootfs/boot/loader.efi" "$ESPDIR/EFI/BOOT/$EFIFILE"
else
    echo "ERROR: no loader.efi found in rootfs/boot/" >&2
    exit 1
fi
makefs -t msdos \
    -o fat_type=32 -o sectors_per_cluster=1 -o volume_label=EFISYS \
    -s 33292k \
    "$WORK/esp.img" "$ESPDIR"

# 6c. assemble the GPT disk image. Boots BOTH legacy BIOS (protective
#     MBR bootstrap from pmbr, chaining the freebsd-boot/gptboot
#     partition) AND UEFI (the efi/ESP partition). freebsd-ufs is the
#     read-write root.
echo "==> mkimg: GPT disk image"
# -P 4m: every partition starts on a 4 MiB boundary (nextbsd/nextbsd#921).
# mkimg's gpt scheme rounds each start up to the physical block size, 512
# bytes by default, so the partitions used to follow each other at whatever
# sector the previous one ended on. A root written to a USB stick or SD card
# that is not aligned to the medium's pages and erase blocks makes every
# block write cost two. The same rounding pads the image's end to 4 MiB,
# which only adds a few unwritten (sparse) megabytes.
# NextBSD-<Variant>-<arch>-<stamp>.img (step 6: 27.0.0-<build>, or the
# datestamp). CI boot-tests it and keeps it as a workflow artifact; it isn't
# published. img-boot-test.sh discovers the member by its .img extension.
IMG_NAME="NextBSD-${VARIANT}-${ARCH}-${IMG_STAMP}.img"
# BIOS boot blocks (pmbr/gptboot) only exist on amd64; arm64 is UEFI-only, so
# fall back to an ESP-only GPT there (same arch split the installer uses).
if [ -f "$WORK/rootfs/boot/pmbr" ] && [ -f "$WORK/rootfs/boot/gptboot" ]; then
    echo "    (BIOS + UEFI)"
    mkimg -s gpt -f raw -P 4194304 \
        -b "$WORK/rootfs/boot/pmbr" \
        -p freebsd-boot/bootfs:="$WORK/rootfs/boot/gptboot" \
        -p efi/efiboot0:="$WORK/esp.img" \
        -p freebsd-ufs/ROOTFS:="$WORK/rootfs.ufs" \
        -o "$WORK/$IMG_NAME"
else
    echo "    (UEFI-only — no BIOS boot blocks present, e.g. arm64)"
    mkimg -s gpt -f raw -P 4194304 \
        -p efi/efiboot0:="$WORK/esp.img" \
        -p freebsd-ufs/ROOTFS:="$WORK/rootfs.ufs" \
        -o "$WORK/$IMG_NAME"
fi
ls -lh "$WORK/$IMG_NAME"

# 6d. compress for publishing — the sparse rw headroom compresses away.
#     Ship the .img.zip: unzip then dd to storage, or boot directly in
#     qemu / VirtualBox / any hypervisor. Zip (vs. gz) opens natively on
#     every platform (Windows Explorer, macOS Finder, Linux file
#     managers) without requiring a separate decompressor; size is
#     within ~0.1% of gz since both use DEFLATE under the hood.
echo "==> zip disk image"
(cd "$WORK" && zip -9 "$OUT/${IMG_NAME}.zip" "$IMG_NAME")
ls -lh "$OUT/${IMG_NAME}.zip"
sha256 "$OUT/${IMG_NAME}.zip" 2>/dev/null || sha256sum "$OUT/${IMG_NAME}.zip"

# trim the GPT image intermediates (the rw rootfs.ufs); $WORK/rootfs itself
# survives — the live ISO below re-uses it for the compressed read-only root.
rm -f "$WORK/$IMG_NAME" "$WORK/rootfs.ufs" "$WORK/esp.img"

#
# 7. live ISO (nextbsd #70 — on-demand compressed root + writable overlay).
#
#    Model (Linux squashfs+overlayfs analog, FreeBSD-native):
#      - rootfs.uzip   : a cd9660 FILE, geom_uzip block-random-access, decompressed
#                        ON READ (NO preload — the 2 GB-into-RAM model is rejected).
#      - a tiny mfsroot (initramfs analog) is the ONLY thing the loader preloads
#        (a few MB of rootfs tools + their lib closure). Its /init assembles:
#            mdconfig -t vnode rootfs.uzip  -> geom_uzip -> /dev/md1.uzip -> /rofs (RO lower)
#            mount -t tmpfs                 -> /cow  (writable upper, swap-backed)
#            mount_unionfs /cow /rofs       -> merged rw view at /rofs
#        then `sysctl vfs.pivot=/rofs` (nextbsd-kernel vfs_pivot.c) adopts the
#        union as the real / — repointing EVERY process's root via the kernel's
#        own mountcheckdirs() — and `exec /sbin/launchd` (PID 1 preserved).
#    The installed rw-UFS disk image (step 6) never unions; only the ISO does.
#
echo "==> live ISO: building on-demand compressed root + mfsroot"

# 7a. Do NOT bake /rofs + /cow mountpoints into the uzip root. The live init
#     mounts the components on the MFSROOT's own /rofs + /cow (created below),
#     and `sysctl vfs.pivot` only repoints rootvnode to the union -- it never
#     relocates those component mounts into the new root (see nextbsd-kernel
#     sys/kern/vfs_pivot.c). Baking them here would just leave empty, orphaned
#     /rofs + /cow dirs in the pivoted / (nextbsd#283); omit them so the live
#     root is clean.

# 7b. Compact UFS image of rootfs (no rw headroom — it is read-only), then
#     mkuzip (zlib; geom_uzip reads it on demand). Separate from the disk
#     image's padded rootfs.ufs.
echo "==> makefs ffs (compact) + mkuzip"
makefs -t ffs -B little -o version=2,label=NBROOT \
    "$WORK/rootfs.iso.ufs" "$WORK/rootfs"
mkuzip -o "$WORK/rootfs.uzip" "$WORK/rootfs.iso.ufs"
ls -lh "$WORK/rootfs.uzip"

# 7c. mfsroot (initramfs): the loader preloads ONLY this. The vmactions FreeBSD
#     VM ships an EMPTY /rescue, so we can't crib the static crunch toolset from
#     it. Instead build a minimal DYNAMIC root from the shipped rootfs's own
#     tools (so they link the rootfs libc we copy alongside): the exact binaries
#     /init needs plus their transitive shared-library closure (flattened into
#     /lib, which is on ld-elf.so.1's default search path). tmpfs/ufs mount via
#     nmount(2) (no helper); cd9660/unionfs use mount_<fs> helpers, which mount(8)
#     execs from _PATH_SYSPATH=/sbin:/bin — both real binaries here.
echo "==> staging mfsroot (rootfs tools + lib closure)"
MFS="$WORK/mfsroot"
RF="$WORK/rootfs"
rm -rf "$MFS"
mkdir -p "$MFS/dev" "$MFS/media" "$MFS/rofs" "$MFS/cow" \
         "$MFS/bin" "$MFS/sbin" "$MFS/lib" "$MFS/libexec" \
         "$MFS/usr/bin" "$MFS/etc" "$MFS/var" "$MFS/tmp" "$MFS/net" \
         "$MFS/boot/kernel"
cp -p "$RF/libexec/ld-elf.so.1" "$MFS/libexec/"
MFS_TOOLS="bin/sh bin/sleep bin/ls sbin/mount sbin/umount sbin/mount_cd9660 sbin/mount_unionfs sbin/mdconfig sbin/sysctl"
# Network boot (net_media in /init) also needs these.
MFS_TOOLS="$MFS_TOOLS bin/kenv sbin/ifconfig sbin/route sbin/dhclient bin/mkdir usr/bin/fetch"
for t in $MFS_TOOLS; do
    if [ -f "$RF/$t" ]; then cp -p "$RF/$t" "$MFS/$t"
    else echo "    WARN: mfsroot tool missing in rootfs: $t"; fi
done
# Transitive .so closure: BFS over readelf NEEDED, pulling each soname from the
# rootfs lib dirs into the flat mfsroot /lib.
needed() { readelf -d "$1" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p'; }
# Fallback search path for a soname the shipped rootfs doesn't provide. The build
# VM's own base is only a legitimate donor on the NATIVE lane: on the cross
# (aarch64-in-an-amd64-VM) lane those are x86-64 objects, and dropping one into
# the aarch64 mfsroot yields a tool that dies in ld-elf.so.1 with "unsupported
# file layout" at live-boot time — a much worse failure to read than the plain
# "shared object not found" the missing lib gives. So the cross lane searches
# only the target rootfs and WARNs if a soname is genuinely absent.
if [ "$ABIARCH" = "$(uname -p)" ]; then
    HOST_LIBDIRS="/lib /usr/lib"
else
    HOST_LIBDIRS=""
    echo "    (cross lane: NOT cribbing libs from the amd64 build VM)"
fi
seen=" "
work=$(for t in $MFS_TOOLS; do [ -f "$MFS/$t" ] && needed "$MFS/$t"; done | sort -u)
while [ -n "$work" ]; do
    nextwork=""
    for so in $work; do
        case "$seen" in *" $so "*) continue ;; esac
        seen="$seen$so "
        # Prefer the shipped rootfs libs; fall back to the build VM's base libs
        # (native lane only — see HOST_LIBDIRS above) for anything the curated
        # base omits (e.g. libkiconv.so.4, which mount_cd9660 hard-NEEDs but the
        # base srclist historically didn't build).
        src=$(find "$RF/lib" "$RF/usr/lib" $HOST_LIBDIRS -name "$so" 2>/dev/null | head -1)
        if [ -n "$src" ]; then
            cp -p "$src" "$MFS/lib/$so"
            nextwork="$nextwork $(needed "$src")"
        else
            echo "    WARN: mfsroot lib STILL not found (rootfs or VM): $so"
        fi
    done
    work=$(printf '%s\n' $nextwork | sort -u)
done
echo "    mfsroot: $(ls "$MFS"/bin "$MFS"/sbin 2>/dev/null | grep -vc :) tools, $(ls "$MFS"/lib 2>/dev/null | wc -l | tr -d ' ') libs"
# Network boot: wired drivers, the DHCP client's configuration, and the user it
# drops to. The PCI NIC drivers are kexts inside rootfs.uzip, which is what the
# network has to fetch, so the mfsroot carries its own copy. The name is the one
# ifconfig(8) loads a driver by: `ifconfig em0` loads if_em.ko. vtnet is in the
# kernel. Each entry is <if_name>:<kext>.
for e in em:IntelEM igc:Igc ix:IntelIX ixl:IntelIXL re:RealtekRE \
         bge:BroadcomBGE alc:AtherosALC vmx:IfVmx; do
    k="$RF/System/Library/Extensions/${e#*:}.kext/Contents/MacOS/${e#*:}"
    if [ -f "$k" ]; then cp -p "$k" "$MFS/boot/kernel/if_${e%%:*}.ko"
    else echo "    mfsroot: no ${e#*:}.kext for $ARCH, no network boot on ${e%%:*}"; fi
done
for f in passwd group pwd.db; do
    [ -f "$RF/etc/$f" ] && cp "$RF/etc/$f" "$MFS/etc/$f"
done
ln -s /tmp/resolv.conf "$MFS/etc/resolv.conf"
# Option 93 is the client architecture (RFC 4578), the same number the firmware
# and iPXE send, so one DHCP rule picks the ISO for all three.
case "$ARCH" in arm64) _arch93=00:0b ;; *) _arch93=00:07 ;; esac
cat > "$MFS/etc/dhclient.conf" <<DHEOF
timeout 20;
retry 5;
send option-93 $_arch93;
request subnet-mask, routers, domain-name-servers, root-path;
script "/etc/dhclient-script";
DHEOF
cat > "$MFS/etc/dhclient-script" <<'DHEOF'
#!/bin/sh
# Only what net_media in /init needs: an address, a route, DNS, and root-path.
PATH=/sbin:/bin
case "$reason" in
PREINIT) ifconfig "$interface" up ;;
BOUND|REBOOT)
	ifconfig "$interface" inet "$new_ip_address" netmask "$new_subnet_mask" || exit 1
	for r in $new_routers; do route -q add default "$r"; break; done
	if [ -n "$new_domain_name_servers" ]; then
		for d in $new_domain_name_servers; do echo "nameserver $d"; done > /tmp/resolv.conf
	fi
	echo "$new_root_path" > /tmp/root-path
	echo "$new_ip_address" > /tmp/address
	;;
RENEW|REBIND|ARPCHECK|ARPSEND) ;;
*) exit 1 ;;
esac
exit 0
DHEOF
chmod 0555 "$MFS/etc/dhclient-script"
cat > "$MFS/init" <<'INITEOF'
#!/bin/sh
#
# NextBSD live-ISO init (initramfs analog). Runs as PID 1 from the preloaded
# mfsroot (md0). Assembles a writable overlay over the on-demand compressed
# read-only root, then sysctl vfs.pivot adopts the union as / and execs
# launchd (PID 1 is preserved across exec).
#
# Export the standard default PATH (what the kernel normally hands init), not
# just the mfsroot's /sbin:/bin — launchd inherits this across the exec below and
# propagates it to every login/ssh session, so a truncated PATH here means the
# live shell can't find pkg, /usr tools, etc. The mfsroot's own tools still
# resolve (they're in /sbin:/bin, searched first; the /usr* dirs simply don't
# exist until the pivot, then they're the real union dirs).
# This matches /etc/login.conf's `default` path (minus the per-user ~/bin, which
# the shell expands itself) so the live session's PATH is what the installed
# system would give.
PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin:/usr/libexec
LD_LIBRARY_PATH=/lib
export PATH LD_LIBRARY_PATH

mount -t devfs devfs /dev 2>/dev/null
# PID 1 starts with no controlling terminal; wire stdout/stderr to the console
# so these progress lines + any command errors land on the (serial) console.
exec >/dev/console 2>&1
# Routine progress only on verbose boots (boot -v). start_init() never passes
# -v to init (only -s), so ask the kernel; -s (single-user) forces it on too.
# Errors and the single-user banner always print.
VERBOSE=; [ "$(sysctl -n debug.bootverbose 2>/dev/null)" != 0 ] && VERBOSE=1
case " $* " in *" -s "*) VERBOSE=1 ;; esac
vlog() { [ -n "$VERBOSE" ] && echo "[init] $*"; return 0; }
vlog "NextBSD live root: assembling overlay"

# Boot media: the cd9660 volume labelled NEXTBSD (mkisoimages.sh -b NEXTBSD),
# whatever it is on -- a burned disc (cd0, cd1, ...) or the image written to a
# USB stick (da0). GEOM_LABEL names it the same either way, so never try a
# bare cdN: an optical drive that attaches before the boot stick, empty or
# holding some other disc, is not the boot medium (#381). The mfsroot is the
# root file system, so mountroot never waited for USB or CAM to find disks:
# wait here, retrying until the label's volume mounts and holds rootfs.uzip.
MEDIA=/dev/iso9660/NEXTBSD
MEDIA_WAIT=60
# Booted over the network (iPXE `sanboot` of this ISO, #288) there is no such
# volume: the disc iPXE emulated is gone once the kernel runs. So if no local
# media shows up in NET_AFTER seconds, ask DHCP for the ISO's http:// URL, in the
# same root-path option iPXE got it from, and download it to memory. As a memory
# disk it carries the NEXTBSD label too, and the rest of the boot is unchanged.
# `set nextbsd.netroot=http://...` at the loader prompt names the URL by hand
# and skips the wait.
NET_AFTER=15
NETROOT=$(kenv -q nextbsd.netroot 2>/dev/null)
net_media() {
	mount -t tmpfs tmpfs /var 2>/dev/null && mkdir /var/empty /var/run /var/db
	mount -t tmpfs tmpfs /tmp 2>/dev/null
	echo "[init] no local NextBSD media yet; trying the network"
	for d in em igc ix ixl re bge alc vmx; do
		[ -e "/boot/kernel/if_$d.ko" ] && ifconfig "${d}0" >/dev/null 2>&1
	done
	for i in $(ifconfig -l ether); do
		ifconfig "$i" up
		w=0
		while :; do
			case "$(ifconfig "$i")" in *"status: active"*) break ;; esac
			w=$((w + 1)); [ "$w" -ge 8 ] && continue 2
			sleep 1
		done
		: > /tmp/root-path
		: > /tmp/address
		# Each run has its own pid file: dhclient's helper process keeps the
		# file locked a little longer than dhclient itself runs.
		dhclient -c /etc/dhclient.conf -l /var/db/lease -p "/var/run/$i.1.pid" "$i" >/tmp/dhclient.log 2>&1 ||
			while read -r l; do echo "[init] $i: $l"; done < /tmp/dhclient.log
		url=$NETROOT
		[ -n "$url" ] || read -r url < /tmp/root-path
		case "$url" in
		http://*) ;;
		*)	# The network's DHCP server knows nothing of this. A boot
			# server next to it (netbootd, Server.app's Network Boot)
			# may: iPXE hears it, but dhclient takes one server's lease.
			# So ask again, only for an answer with a root-path, and for
			# the address just leased, which is all that server gives back.
			if [ -s /tmp/address ]; then
				read -r a < /tmp/address
				dhcp_stop
				{
					while read -r l; do
						case "$l" in timeout*) l="timeout 10;" ;; esac
						echo "$l"
					done < /etc/dhclient.conf
					echo 'send user-class "NextBSD";'
					echo "send dhcp-requested-address $a;"
					echo 'require root-path;'
				} > /tmp/dhclient.conf
				dhclient -c /tmp/dhclient.conf -l /var/db/lease2 -p "/var/run/$i.2.pid" "$i" >/tmp/dhclient.log 2>&1 ||
					while read -r l; do echo "[init] $i: $l"; done < /tmp/dhclient.log
				read -r url < /tmp/root-path
			fi ;;
		esac
		net_fetch "$url"; rc=$?
		# Leave the interface as found: the system configures it itself.
		dhcp_stop
		route -q flush >/dev/null 2>&1
		for a in $(ifconfig "$i" inet 2>/dev/null); do
			[ "$prev" = inet ] && ifconfig "$i" inet "$a" delete
			prev=$a
		done
		ifconfig "$i" down
		[ "$rc" = 0 ] && return 0
	done
	return 1
}
# Stop dhclient on $i. Its pid files have no newline, so read reports failure.
dhcp_stop() {
	for f in "/var/run/$i.1.pid" "/var/run/$i.2.pid"; do
		p=
		[ -s "$f" ] && read -r p < "$f"
		[ -n "$p" ] && kill "$p" 2>/dev/null
	done
}
# net_fetch URL: the ISO at URL as a memory disk.
net_fetch() {
	case "$1" in
	http://*) ;;
	"") echo "[init] $i: DHCP gave no root-path"; return 1 ;;
	*) echo "[init] $i: root-path '$1' is not an http:// URL"; return 1 ;;
	esac
	size=$(fetch -T 30 -s "$1") || return 1
	case "$size" in ""|*[!0-9]*) echo "[init] $1: size unknown"; return 1 ;; esac
	mem=$(sysctl -n hw.physmem)
	if [ "$mem" -lt $((size + 805306368)) ]; then
		echo "[init] $1 needs $((size / 1048576 + 768)) MB of memory, this machine has $((mem / 1048576)) MB"
		return 1
	fi
	echo "[init] downloading $1 ($((size / 1048576)) MB) to memory"
	mount -t tmpfs tmpfs /net || return 1
	if fetch -T 30 -q -o /net/boot.iso "$1" && mdconfig -a -t vnode -o readonly -f /net/boot.iso -u 2; then
		return 0
	fi
	umount /net
	return 1
}
find_media() {
	if [ -n "$NETROOT" ]; then net_media; tried=1; fi
	n=0
	while :; do
		if [ -e "$MEDIA" ] && mount -t cd9660 -o ro "$MEDIA" /media 2>/dev/null; then
			[ -e /media/rootfs.uzip ] && return 0
			umount /media 2>/dev/null
		fi
		n=$((n + 1))
		[ "$n" -ge "$MEDIA_WAIT" ] && return 1
		if [ "$n" -ge "$NET_AFTER" ] && [ -z "$tried" ]; then
			tried=1
			net_media && n=0
		fi
		sleep 1
	done
}
# Without it there is no system to start: say so and hold a shell here, on
# the console, instead of going on into an empty root and panicking with
# "Going nowhere without my init!". Exiting the shell looks again.
tried=
until find_media; do
	tried=
	echo "[init] NextBSD install media not found: no cd9660 volume labelled NEXTBSD with rootfs.uzip on it."
	echo "[init] labels: $(ls /dev/iso9660 2>/dev/null) | disks: $(sysctl -n kern.disks 2>/dev/null)"
	echo "[init] Connect the NextBSD media, then exit this shell (^D) to look again."
	/bin/sh </dev/console >/dev/console 2>&1
done
vlog "media mounted from $MEDIA; disks: $(sysctl -n kern.disks 2>/dev/null)"

# On-demand compressed root: vnode-back the uzip FILE on the CD (no preload),
# geom_uzip auto-tastes md1 -> /dev/md1.uzip (decompressed on read).
mdconfig -a -t vnode -f /media/rootfs.uzip -u 1
# Wait for geom_uzip to taste md1 and publish the decompressing provider
# /dev/md1.uzip (the GEOM taste runs async on the event queue after mdconfig
# returns). Bounded ~20 s wait so a slow taste doesn't race the mount.
n=0
while [ ! -c /dev/md1.uzip ] && [ "$n" -lt 20 ]; do n=$((n + 1)); sleep 1; done
if [ -e /dev/md1.uzip ]; then vlog "uzip dev: $(ls -l /dev/md1.uzip)"; else echo "[init] uzip dev: md1.uzip-ABSENT"; fi
mount -o ro /dev/md1.uzip /rofs
if [ -e /rofs/sbin ]; then vlog "rofs lower: /rofs/sbin"; else echo "[init] rofs lower: /rofs-EMPTY"; fi

# Single-user (boot -s): the kernel passes "-s" to init (us). Stop HERE, in the
# miniroot, with the read-only compressed base mounted at /rofs so you can
# inspect its contents (the cd9660 is at /media; the uzip provider is
# /dev/md1.uzip). This is BEFORE the tmpfs upper, the unionfs, and the pivot --
# the base is pristine read-only. Exit the shell (^D) to continue the normal
# boot: assemble the writable union, vfs.pivot, and exec launchd.
case " $* " in
*" -s "*)
	echo "[init] ==== single-user (miniroot) ===="
	echo "[init] read-only base: /rofs   boot media: /media   provider: /dev/md1.uzip"
	echo "[init] ^D (exit) continues to multi-user boot."
	/bin/sh </dev/console >/dev/console 2>&1
	echo "[init] resuming boot to multi-user"
	;;
esac

# Writable upper (tmpfs: dynamic, swap-backed) then union lower=/rofs over it.
mount -t tmpfs tmpfs /cow
mount_unionfs /cow /rofs
if [ -e /rofs/sbin/launchd ]; then vlog "union assembled; launchd: /rofs/sbin/launchd"; else echo "[init] union assembled; launchd: launchd-MISSING"; fi

# launchd (the next PID 1) needs a populated /dev on the NEW root. The kernel's
# auto-devfs is on the mfsroot's /dev, which the pivot orphans, so mount a fresh
# devfs on the union's /dev (reachable as /rofs/dev before the pivot) here.
mount -t devfs devfs /rofs/dev

# Adopt the union as the real / (repoints every proc's root) and hand off.
# Its "vfs.pivot: ... -> ..." line is progress (verbose only); errors still print.
if [ -n "$VERBOSE" ]; then sysctl vfs.pivot=/rofs; else sysctl vfs.pivot=/rofs >/dev/null; fi
vlog "pivot complete; exec launchd"
# Drop the mfsroot-only LD_LIBRARY_PATH so launchd + every daemon it spawns use
# the union's normal ld-elf resolution (/lib + /usr/lib via hints), as on a
# regular boot. PATH stays exported (the full default set above).
unset LD_LIBRARY_PATH
# Hand launchd /dev/null for stdin/stdout/stderr, not the console (#599). Our
# own [init] lines above needed the console, but launchd only opens /dev/null
# for fds that are CLOSED (testfd_or_openfd), so an inherited console would
# put every PID 1 stderr line, and every job without StandardOutPath /
# StandardErrorPath, on the screen. A disk boot starts launchd with no fds
# open, so this makes the live ISO match it. Verbose boots are unaffected:
# launchd opens /dev/console itself for its LOG_CONSOLE output under -v.
exec /sbin/launchd </dev/null >/dev/null 2>&1
# If we get here, exec failed — keep PID 1 alive so the panic message is the
# exec error above, not "Going nowhere without my init!". stdio now points at
# /dev/null, so write this one straight to the console.
echo "[init] FATAL: exec /sbin/launchd failed ($?)" >/dev/console 2>&1
while : ; do sleep 60; done
INITEOF
chmod 0755 "$MFS/init"
# Same root:wheel normalization as the main rootfs: $MFS is assembled by the
# unprivileged build user (mkdir'd dirs + the cat-generated init), so force the
# miniroot tree to uid/gid 0 before makefs bakes it in.
chown -R 0:0 "$MFS"
makefs -t ffs -B little -o version=2,label=MFSROOT -b 3m \
    "$WORK/mfsroot.img" "$MFS"
ls -lh "$WORK/mfsroot.img"

# 7d. ISO bits dir: /boot (loader + kernel, copied from rootfs) + the mfsroot +
#     a live loader config + the uzip. mkisoimages.sh needs boot/cdboot (BIOS El
#     Torito) and boot/loader.efi (UEFI; it builds the El Torito ESP from it).
ISOROOT="$WORK/isoroot"
rm -rf "$ISOROOT"
mkdir -p "$ISOROOT/boot/loader.conf.d" "$ISOROOT/etc"
cp -R "$WORK/rootfs/boot/." "$ISOROOT/boot/"
# cdboot is the BIOS El Torito boot block — amd64 only; arm64 ISOs are UEFI-only
# (booted from loader.efi via the ESP El Torito image). Require cdboot only when
# it exists; loader.efi is required on both.
_isoreq="loader.efi"
[ -f "$ISOROOT/boot/cdboot" ] && _isoreq="cdboot loader.efi"
for f in $_isoreq; do
    [ -f "$ISOROOT/boot/$f" ] || { echo "ERROR: live ISO needs rootfs/boot/$f" >&2; exit 1; }
done
cp "$WORK/mfsroot.img" "$ISOROOT/boot/mfsroot.img"
# mkisoimages.sh runs `makefs -N $ISOROOT/etc` to map owner names -> uid/gid.
for f in passwd group master.passwd; do
    [ -f "$WORK/rootfs/etc/$f" ] && cp "$WORK/rootfs/etc/$f" "$ISOROOT/etc/$f"
done
# Live loader config (zz- => read last, wins). Preload ONLY the mfsroot as md0,
# boot it as the (temporary) root, and run /rescue/init instead of launchd.
# /rescue/init does the on-demand uzip + union + vfs.pivot, then execs launchd.
cat > "$ISOROOT/boot/loader.conf.d/zz-live.conf" <<'LIVEEOF'
# NextBSD live ISO: tiny mfsroot assembles an on-demand compressed root + overlay.
mfsroot_load="YES"
mfsroot_type="md_image"
mfsroot_name="/boot/mfsroot.img"
init_path="/init"
vfs.root.mountfrom="ufs:/dev/md0"
# Where the ISO file lies on a Ventoy stick; empty when not booted from one.
ventoy_map_load="YES"
ventoy_map_type="ventoy_map"
ventoy_map_name="/boot/kernel/geom_ventoy.ko"
LIVEEOF
# Ventoy boots this ISO as a file on a USB stick, where the kernel can't see
# it. For an ISO with a /boot/kernel/geom_ventoy.ko, Ventoy looks in that file
# for the 16 bytes below and writes the ISO's extents on the stick after them
# as the loader reads it. (Without the file it injects its own module, which is
# built for FreeBSD 15 and refused by our loader.) So this is not a module but
# an empty map, for the VENTOY GEOM class in the kernel (nextbsd-kernel
# src-overlay/sys/geom/ventoy/g_ventoy.c, which has the layout): the magic,
# then zeros up to Ventoy's sizeof(struct g_ventoy_map), 64 + 40960 * 16 + 16.
# The path and name are Ventoy's; don't change them.
VENTOY_MAP="$ISOROOT/boot/kernel/geom_ventoy.ko"
printf '\104\063\042\021\210\167\146\125\314\273\252\231\000\377\356\335' > "$VENTOY_MAP"
truncate -s 655440 "$VENTOY_MAP"
cp "$WORK/rootfs.uzip" "$ISOROOT/rootfs.uzip"

# 7e. Build the bootable cd9660 (BIOS cdboot + UEFI ESP) via the release script
#     (extracted from src.txz at step 3a; lands under usr/src/ — locate by glob).
ISO_NAME="NextBSD-${VARIANT}-${ARCH}-${IMG_STAMP}.iso"
# amd64 gets BIOS (El Torito cdboot) + UEFI; arm64 is UEFI-only, same split as
# the GPT disk image above.
echo "==> mkisoimages.sh: bootable cd9660 ($([ -f "$ISOROOT/boot/cdboot" ] && echo 'BIOS + UEFI' || echo 'UEFI-only'))"
MKISO=$(find "$WORK/freebsd-src" -path "*/release/${ARCH}/mkisoimages.sh" 2>/dev/null | head -1)
[ -n "$MKISO" ] || { echo "ERROR: mkisoimages.sh not found under $WORK/freebsd-src" >&2; exit 1; }
# TARGET=$ARCH is REQUIRED for the cross (arm64) lane. release/arm64/mkisoimages.sh
# builds the El Torito ESP with make_esp_file() and lets it derive the UEFI
# fallback loader name from tools/boot/install-boot.sh's get_uefi_bootname(),
# which resolves the target as ${TARGET:-$(uname -m)}. Unset, that is this amd64
# VM -> the aarch64 ISO ships /EFI/BOOT/bootx64.efi, arm64 firmware finds no
# BOOTAA64.EFI, and the ISO does not boot — the exact failure that got the arm64
# lane disabled in #360. (release/amd64/mkisoimages.sh passes `bootx64`
# explicitly, so this is a no-op on the native lane.)
env TARGET="$ARCH" sh "$MKISO" -b NEXTBSD "$WORK/$ISO_NAME" "$ISOROOT"
ls -lh "$WORK/$ISO_NAME"
echo "==> zip live ISO"
(cd "$WORK" && zip -9 "$OUT/${ISO_NAME}.zip" "$ISO_NAME")
ls -lh "$OUT/${ISO_NAME}.zip"
sha256 "$OUT/${ISO_NAME}.zip" 2>/dev/null || sha256sum "$OUT/${ISO_NAME}.zip"

# trim ISO intermediates.
rm -rf "$ISOROOT" "$MFS"
rm -f "$WORK/rootfs.iso.ufs" "$WORK/rootfs.uzip" "$WORK/mfsroot.img" "$WORK/$ISO_NAME"

echo
echo "==> disk image:    $(ls -lh "$OUT/${IMG_NAME}.zip" | awk '{print $5}')  (${IMG_NAME}.zip, DEFLATE-9)"
echo "==> live ISO:      $(ls -lh "$OUT/${ISO_NAME}.zip" | awk '{print $5}')  (${ISO_NAME}.zip, DEFLATE-9)"
echo "==> DONE"
