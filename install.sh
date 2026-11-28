#!/usr/bin/env bash
# install.sh — install KernelSU as a DKMS module for Waydroid / Android-in-LXC
#
# The module source is checked out from a git branch at install time; no
# prebuilt bundle or signing key is involved. Defaults target
# supechicken/KernelSU@waydroid-experimental, because upstream tiann/KernelSU
# includes a kernel-internal header (objsec.h) unconditionally and therefore
# cannot build against distro kernel headers at all.
#
#   sudo ./install.sh
#   sudo ./install.sh --ksu-ref <branch-or-tag>   # another waydroid branch
#   sudo ./install.sh --repo <git url>            # another fork
#   sudo ./install.sh --src /path/to/KernelSU     # already-cloned tree
#   sudo ./install.sh --git-version 2713           # pin Manager-compatible code
#   sudo ./install.sh --no-load --no-systemd       # build only (used by CI)
#   sudo ./install.sh --uninstall
set -euo pipefail

KSU_REPO=${KSU_REPO:-https://github.com/supechicken/KernelSU.git}
KSU_REF=${KSU_REF:-waydroid-experimental}
# 30000 + KSU_GIT_VERSION is the module's versionCode, and the Manager only
# accepts the one its own build produced. 2713 => 32713.
KSU_GIT_VERSION=${KSU_GIT_VERSION:-2713}
KSU_EXPECTED_SIZE=${KSU_EXPECTED_SIZE:-0x02ec}
KSU_EXPECTED_HASH=${KSU_EXPECTED_HASH:-d77ee93d9af4c1dbf8b89cf50fd9953db3a61b9142e009a9effeeedb5693eb4f}
MODLOADER_URL=${MODLOADER_URL:-https://github.com/shadichy/modloader/releases/download/v2.0.0/modloader-x86_64-glibc}

SRC_DIR=""
UNINSTALL=0
NO_LOAD=0
NO_SYSTEMD=0
KSU_VER=""

red() { printf '\033[31m%s\033[0m\n' "$*"; }
grn() { printf '\033[32m%s\033[0m\n' "$*"; }
ylw() { printf '\033[33m%s\033[0m\n' "$*"; }
die() { red "ERROR: $*"; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --repo)        KSU_REPO="$2"; shift 2 ;;
    --ksu-ref)     KSU_REF="$2"; shift 2 ;;
    --ksu)         KSU_REF="$2"; shift 2 ;;
    --src)         SRC_DIR="$2"; shift 2 ;;
    --git-version) KSU_GIT_VERSION="$2"; shift 2 ;;
    --version)     KSU_VER="$2"; shift 2 ;;
    --no-load)     NO_LOAD=1; shift ;;
    --no-systemd)  NO_SYSTEMD=1; shift ;;
    --uninstall)   UNINSTALL=1; shift ;;
    -h|--help)     sed -n '2,18p' "$0"; exit 0 ;;
    *)             die "unknown argument: $1" ;;
  esac
done

[ "$(id -u)" = 0 ] || die 'must run as root (sudo)'
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"

if [ "$UNINSTALL" = 1 ]; then
  echo '=== uninstalling ==='
  modprobe -r kernelsu 2>/dev/null || true
  systemctl disable --now kernelsu-load.service 2>/dev/null || true
  rm -f /etc/systemd/system/kernelsu-load.service
  systemctl daemon-reload
  for v in $(dkms status kernelsu 2>/dev/null | sed -n 's|^kernelsu/\([^,]*\),.*|\1|p' | sort -u); do
    dkms remove -m kernelsu -v "$v" --all 2>/dev/null || true
  done
  rm -rf /usr/src/kernelsu-* /usr/local/bin/load-kernelsu-mod
  grn 'uninstalled'
  exit 0
fi

echo '=== 1. prerequisites ==='
command -v dkms >/dev/null || die 'dkms not installed'
command -v rsync >/dev/null || die 'rsync not installed'
KVERSION=$(uname -r)

# Headers are not always under /usr/src/kernels (Debian keeps them under
# /lib/modules/<ver>/build). Accept either, and let KDIR follow.
if [ -d "/usr/src/kernels/$KVERSION" ]; then
  KDIR="/usr/src/kernels/$KVERSION"
elif [ -d "/lib/modules/$KVERSION/build" ]; then
  KDIR="/lib/modules/$KVERSION/build"
else
  die "kernel headers missing for $KVERSION (install linux-headers / kernel-devel)"
fi
grn "kernel $KVERSION, KDIR=$KDIR"

echo '=== 2. obtain KernelSU source ==='
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
if [ -n "$SRC_DIR" ]; then
  [ -d "$SRC_DIR" ] || die "--src not a directory: $SRC_DIR"
  SRC=$(cd "$SRC_DIR" && pwd)
  grn "using local source: $SRC"
else
  command -v git >/dev/null || die 'git required'
  git clone --depth 1 --branch "$KSU_REF" "$KSU_REPO" "$WORK/KernelSU" 2>&1 | tail -2
  SRC="$WORK/KernelSU"
  grn "cloned $KSU_REPO@$KSU_REF"
fi

# Upstream keeps the module sources under kernel/ and the ABI headers under
# uapi/ at the repo root; sources include them as "uapi/x.h", resolved
# relative to the module root, so both must sit at the same level.
MODROOT="$SRC/kernel"
UAPI="$SRC/uapi"
[ -d "$MODROOT" ] || die "$MODROOT missing — is this a KernelSU tree?"
[ -d "$UAPI" ] || die "$UAPI missing — KernelSU moved its ABI headers?"

if ! grep -q 'ifdef CONFIG_KSU_SELINUX' "$MODROOT/infra/file_wrapper.c" 2>/dev/null; then
  ylw 'WARNING: infra/file_wrapper.c does not guard objsec.h behind CONFIG_KSU_SELINUX.'
  ylw '         That header ships only with kernel sources, so this branch likely'
         ylw '         fails on distro kernel headers. supechicken/KernelSU@waydroid-*'
  ylw '         and cagedbird043 forks do guard it.'
fi

if [ -z "$KSU_VER" ]; then
  if [ -d "$SRC/.git" ]; then
    COUNT=$(git -C "$SRC" rev-list --count HEAD 2>/dev/null || echo 0)
    DESC=$(git -C "$SRC" describe --tags --always 2>/dev/null || echo "g$COUNT")
    # shallow clones count wrong, so prefer the pinned value when they disagree
    [ "$COUNT" -lt 100 ] 2>/dev/null && COUNT="$KSU_GIT_VERSION"
    KSU_VER="${DESC#v}+$COUNT"
  else
    KSU_VER="g$KSU_GIT_VERSION"
  fi
fi
grn "DKMS package version: $KSU_VER (versionCode $((30000 + KSU_GIT_VERSION)))"

echo '=== 3. deploy module sources ==='
DEST="/usr/src/kernelsu-$KSU_VER"
rm -rf "$DEST"
mkdir -p "$DEST"
rsync -a \
  --exclude='.git' \
  --exclude='*.ko' --exclude='*.ko.*' \
  --exclude='*.o' --exclude='*.o.cmd' --exclude='*.mod' --exclude='*.mod.c' \
  --exclude='.tmp_versions' --exclude='Module.symvers' --exclude='modules.order' \
  --exclude='.cache' --exclude='compile_commands.json' \
  "$MODROOT"/ "$DEST"/
rsync -a "$UAPI"/ "$DEST/uapi"/
install -m 644 "$HERE/Makefile.dkms" "$DEST/Makefile"
grn "deployed to $DEST"

echo '=== 4. render dkms.conf ==='
[ -f "$HERE/dkms.conf.in" ] || die 'dkms.conf.in missing next to install.sh'
sed -e "s|@KSU_VERSION@|$KSU_VER|g" \
    -e "s|@KSU_GIT_VERSION@|$KSU_GIT_VERSION|g" \
    "$HERE/dkms.conf.in" > "$DEST/dkms.conf"
grn 'dkms.conf written'

echo '=== 5. dkms add/build/install ==='
dkms remove -m kernelsu -v "$KSU_VER" --all >/dev/null 2>&1 || true
dkms add -m kernelsu -v "$KSU_VER"
dkms build -m kernelsu -v "$KSU_VER" -k "$KVERSION"
dkms install -m kernelsu -v "$KSU_VER" -k "$KVERSION" --force
dkms status kernelsu | tail -2

echo '=== 6. install modloader ==='
if [ -x /usr/local/bin/modloader ]; then
  grn 'modloader already present'
else
  curl -fsSL -o /usr/local/bin/modloader "$MODLOADER_URL" || die 'modloader download failed'
  chmod 755 /usr/local/bin/modloader
  grn 'modloader installed'
fi

echo '=== 7. install loader ==='
install -m 755 "$HERE/scripts/load-kernelsu-mod" /usr/local/bin/load-kernelsu-mod
grn '/usr/local/bin/load-kernelsu-mod'

echo '=== 8. systemd unit ==='
if [ "$NO_SYSTEMD" = 1 ]; then
  ylw 'skipped (--no-systemd)'
else
  install -m 644 "$HERE/systemd/kernelsu-load.service" /etc/systemd/system/kernelsu-load.service
  systemctl daemon-reload
  systemctl enable kernelsu-load.service >/dev/null
  grn 'kernelsu-load.service enabled'
fi

echo '=== 9. load ==='
if [ "$NO_LOAD" = 1 ]; then
  ylw 'skipped (--no-load)'
else
  /usr/local/bin/load-kernelsu-mod || ylw 'load failed; check dmesg'
fi

echo
grn '=========================================='
grn ' KernelSU installed as a DKMS module'
grn '=========================================='
cat <<EOF

  sources   : $DEST
  dkms      : $(dkms status kernelsu | tail -1)
  kernel    : $KVERSION
  headers   : $KDIR

  A new kernel triggers dkms autoinstall; the module is rebuilt for it.
  If it is not loaded afterwards: sudo /usr/local/bin/load-kernelsu-mod

  Container side, once per image (SU_PATH is hardcoded in sucompat.c and
  /system is read-only, so the trigger goes in the overlay):

    sudo mkdir -p /var/lib/waydroid/overlay/system/bin
    sudo ln -sfn /data/adb/ksud /var/lib/waydroid/overlay/system/bin/su
    sudo systemctl restart waydroid-container

  Verify: sudo lxc-attach -P /var/lib/waydroid/lxc -n waydroid -- \
            /system/bin/sh -c 'su -c id'
EOF
