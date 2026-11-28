#!/usr/bin/env bash
# install.sh — 把 KernelSU 装成 DKMS 模块，供 Waydroid（及任何 Android 容器）使用
#
# 做了什么：
#   1. 拉 KernelSU 源码（或复用 --src）
#   2. 部署到 /usr/src/kernelsu-<ver>，渲染 dkms.conf
#   3. dkms add / build / install  — 从此内核升级会自动重编
#   4. 装 modloader（运行时符号解析）
#   5. 装 systemd 单元（开机自动加载）
#
# 用法：
#   sudo ./install.sh                 # 默认拉 KernelSU v3.3.1
#   sudo ./install.sh --ksu refs/tags/v3.3.1
#   sudo ./install.sh --src /path/to/kernelsu   # 用本地源码树
#   sudo ./install.sh --uninstall
set -euo pipefail

KSU_REPO=${KSU_REPO:-https://github.com/tiann/KernelSU.git}
KSU_REF=${KSU_REF:-v3.3.1}
KSU_VERSION_DEFAULT=3.3.1+33+g4e752f94
KSU_GIT_VERSION=${KSU_GIT_VERSION:-2713}
KSU_EXPECTED_SIZE=${KSU_EXPECTED_SIZE:-0x02ec}
KSU_EXPECTED_HASH=${KSU_EXPECTED_HASH:-d77ee93d9af4c1dbf8b89cf50fd9953db3a61b9142e009a9effeeedb5693eb4f}
MODLOADER_URL=${MODLOADER_URL:-https://github.com/shadichy/modloader/releases/download/v2.0.0/modloader-x86_64-glibc}

SRC_DIR=""
UNINSTALL=0
NO_LOAD=0
NO_SYSTEMD=0
KSU_VER="$KSU_VERSION_DEFAULT"

red()  { printf '\033[31m%s\033[0m\n' "$*"; }
grn()  { printf '\033[32m%s\033[0m\n' "$*"; }
ylw()  { printf '\033[33m%s\033[0m\n' "$*"; }
die()  { red "ERROR: $*"; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --ksu)       KSU_REF="$2"; shift 2 ;;
    --src)       SRC_DIR="$2"; shift 2 ;;
    --version)   KSU_VER="$2"; shift 2 ;;
    --no-load)    NO_LOAD=1; shift ;;
    --no-systemd) NO_SYSTEMD=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    -h|--help)   sed -n '2,24p' "$0"; exit 0 ;;
    *)           die "unknown argument: $1" ;;
  esac
done

[ "$(id -u)" = 0 ] || die 'must run as root (sudo)'

# ---------- 卸载 ----------
if [ "$UNINSTALL" = 1 ]; then
  echo '=== uninstalling ==='
  modprobe -r kernelsu 2>/dev/null || true
  systemctl disable --now kernelsu-load.service 2>/dev/null || true
  rm -f /etc/systemd/system/kernelsu-load.service
  systemctl daemon-reload
  for v in $(dkms status kernelsu 2>/dev/null | sed -n 's|^kernelsu/\([^,]*\),.*|\1|p' | sort -u); do
    dkms remove -m kernelsu -v "$v" --all 2>/dev/null || true
  done
  rm -rf /usr/src/kernelsu-*
  rm -f /usr/local/bin/load-kernelsu-mod
  grn 'uninstalled (modloader kept; remove manually if unwanted)'
  exit 0
fi

echo '=== 1. prerequisites ==='
command -v dkms >/dev/null || die 'dkms not installed'
KVERSION=$(uname -r)
[ -d "/usr/src/kernels/$KVERSION" ] || die "kernel headers missing: /usr/src/kernels/$KVERSION"
grn "kernel: $KVERSION"

echo '=== 2. obtain KernelSU source ==='
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
if [ -n "$SRC_DIR" ]; then
  [ -d "$SRC_DIR" ] || die "--src not a directory: $SRC_DIR"
  SRC="$SRC_DIR"
  grn "using local source: $SRC"
else
  command -v git >/dev/null || die 'git required'
  git clone --depth 1 --branch "$KSU_REF" "$KSU_REPO" "$WORK/KernelSU" 2>&1 | tail -3
  SRC="$WORK/KernelSU"
fi

[ -f "$SRC/Makefile" ] || die "$SRC/Makefile missing — not a KernelSU tree?"
grep -q 'export CONFIG_KSU' "$SRC/Makefile" || ylw 'WARNING: Makefile lacks export CONFIG_KSU — build may fail'

echo '=== 3. deploy to /usr/src ==='
DEST="/usr/src/kernelsu-$KSU_VER"
rm -rf "$DEST"
mkdir -p "$DEST"
# 完整拷贝源码树 —— KSU 的源文件互相 include，漏任何目录都会编译失败。
# 实测：漏掉 manager/ 会导致 core/init.c 找不到 manager/manager_observer.h。
# 只排除 .git 和上次的编译产物。
command -v rsync >/dev/null || die "rsync required"
rsync -a \
  --exclude=".git" \
  --exclude="*.ko" --exclude="*.ko.*" \
  --exclude="*.o" --exclude="*.o.cmd" --exclude="*.mod" --exclude="*.mod.c" \
  --exclude=".tmp_versions" --exclude="Module.symvers" --exclude="modules.order" \
  --exclude=".cache" \
  "$SRC"/ "$DEST"/
# rsync 不保留 dkms.conf.in 的占位符位置问题——它只是文件，下面会覆盖
rm -f "$DEST/dkms.conf"
grn "deployed to $DEST"

echo '=== 4. render dkms.conf ==='
TPL="$(dirname "$(readlink -f "$0")")/dkms.conf.in"
[ -f "$TPL" ] || die "dkms.conf.in not found next to install.sh"
sed -e "s|@KSU_VERSION@|$KSU_VER|g" \
    -e "s|@KSU_GIT_VERSION@|$KSU_GIT_VERSION|g" \
    -e "s|@KSU_EXPECTED_SIZE@|$KSU_EXPECTED_SIZE|g" \
    -e "s|@KSU_EXPECTED_HASH@|$KSU_EXPECTED_HASH|g" \
    "$TPL" > "$DEST/dkms.conf"
grn 'dkms.conf written'

echo '=== 5. dkms add/build/install ==='
dkms remove -m kernelsu -v "$KSU_VER" --all 2>/dev/null || true
dkms add -m kernelsu -v "$KSU_VER"
dkms build -m kernelsu -v "$KSU_VER" -k "$KVERSION"
dkms install -m kernelsu -v "$KSU_VER" -k "$KVERSION" --force
dkms status kernelsu | tail -3

echo '=== 6. install modloader ==='
if [ -x /usr/local/bin/modloader ]; then
  grn 'modloader already present'
else
  curl -fsSL -o /usr/local/bin/modloader "$MODLOADER_URL" || die 'modloader download failed'
  chmod 755 /usr/local/bin/modloader
  grn 'modloader installed'
fi

echo '=== 7. install loader script ==='
HERE="$(dirname "$(readlink -f "$0")")"
install -m 755 "$HERE/scripts/load-kernelsu-mod" /usr/local/bin/load-kernelsu-mod
grn '/usr/local/bin/load-kernelsu-mod'

echo '=== 8. install systemd unit ==='
if [ "$NO_SYSTEMD" = 1 ]; then
  ylw 'skipped (--no-systemd)'
else
  install -m 644 "$HERE/systemd/kernelsu-load.service" /etc/systemd/system/kernelsu-load.service
  systemctl daemon-reload
  systemctl enable kernelsu-load.service
  grn 'kernelsu-load.service enabled'
fi

echo '=== 9. load now ==='
if [ "$NO_LOAD" = 1 ]; then
  ylw 'skipped (--no-load)'
else
  /usr/local/bin/load-kernelsu-mod || ylw 'load did not succeed; check dmesg'
fi

echo
grn '==================================================='
grn ' KernelSU installed as DKMS module'
grn '==================================================='
cat <<EOF

  Kernel module : $DEST/kernelsu.ko
  DKMS status   : $(dkms status kernelsu | tail -1)
  Kernel        : $KVERSION

  内核升级后会自动重编（dkms autoinstall 由 dkms.service 触发）。
  若升级后模块未加载，手动执行: sudo /usr/local/bin/load-kernelsu-mod

  容器内还需（一次性）：
    ln -sfn /data/adb/ksud /system/bin/su     # su_compat 触发点
    或写入 overlay: /var/lib/waydroid/overlay/system/bin/su

  验证: sudo lxc-attach -P /var/lib/waydroid/lxc -n waydroid -- /system/bin/sh -c 'su -c id'
EOF