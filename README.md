# KernelSU for Waydroid, as a DKMS module

Builds [KernelSU](https://github.com/KernelSU) as a DKMS kernel module so
Waydroid (or any Android-in-LXC) gets `su` inside the container, and so a
kernel upgrade rebuilds it instead of silently breaking root.

```bash
git clone https://github.com/quinovax/KernelSU-Waydroid-DKMS.git
cd KernelSU-Waydroid-DKMS
sudo ./install.sh
```

## Why not Magisk

Magisk labels files with `lsetxattr` using the `magisk_file` and `system_file`
SELinux types. A distro kernel has neither, so it stops at

```
lsetxattr: Invalid argument
* Magisk environment incomplete, abort
```

KernelSU passes a file descriptor over `reboot(2)` with `SCM_RIGHTS` and never
touches SELinux xattrs. On a container sharing the host kernel, that is the
difference between possible and not.

## Why not `tiann/KernelSU` directly

Upstream `kernel/infra/file_wrapper.c` includes `objsec.h` unconditionally:

```c
#include "objsec.h"
```

That header lives in the kernel's own `security/selinux/` tree. `kernel-devel`
and `linux-headers` do not ship it, and no distro package provides it, so the
build dies with `fatal error: objsec.h: No such file or directory`.

The waydroid branches guard it:

```c
#ifdef CONFIG_KSU_SELINUX
#include "objsec.h"
#include "selinux/selinux.h"
#endif
```

So this defaults to `supechicken/KernelSU@waydroid-experimental`, which is
buildable against stock headers. Waydroid runs `SELinux: Disabled` anyway, so
turning the integration off costs nothing.

## What has to be set, and why

Each of these was found by watching a build fail in a specific way.

| Setting | Failure without it |
|---|---|
| `CONFIG_KSU := m` | build reports success, emits no `.ko` |
| `CONFIG_KSU_X86_PATCH_SYSCALL_DISPATCHER := y` | `#error "FATAL: Your kernel is missing the indirect syscall bypass patches!"` |
| `CONFIG_KSU_SELINUX := n` | `fatal error: objsec.h: No such file or directory` |
| `KBUILD_MODPOST_WARN := 1` | modpost treats the 28 modloader-resolved symbols as fatal, no `.ko` |
| `KSU_GIT_VERSION_VALID := 1` + `KSU_GIT_VERSION` | versionCode falls back to 16, Manager rejects the module |

About that last one: Kbuild computes `versionCode = 30000 + $(KSU_GIT_VERSION)`,
but only when `KSU_GIT_VERSION_VALID` is set, and it only sets that after
detecting a git checkout and counting commits from its root. This installer
deploys just `kernel/` and `uapi/` so `.git` is not dragged into `/usr/src`,
which makes the count fall back to a hardcoded 16. Both variables are passed
explicitly instead.

## Also required: modloader

`kernelsu.ko` leaves ~28 symbols unresolved on purpose:

```
kallsyms_lookup_name    set_fs_pwd        __x64_sys_unshare
tasklist_lock           __x64_sys_close   seccomp_filter_release
ns_get_path             strnlen_user_nofault    ...
```

`insmod` refuses them (`Unknown symbol dentry_open_nonotify`, and 17 more).
[modloader](https://github.com/shadichy/modloader) resolves them from
`/proc/kallsyms` at load time, which needs `kernel.kptr_restrict=0`.
`install.sh` fetches it and `load-kernelsu-mod` uses it.

Fedora and openSUSE DKMS compress modules to `.ko.zst`, and modloader only
reads ELF (`Could not read ELF header of file`). The loader decompresses first.

## Container side

KernelSU's `su_compat` triggers on `SU_PATH`, hardcoded in `sucompat.c`:

```c
#define SU_PATH "/system/bin/su"
```

`/system` is read-only, so the trigger goes in the overlay:

```bash
sudo mkdir -p /var/lib/waydroid/overlay/system/bin
sudo ln -sfn /data/adb/ksud /var/lib/waydroid/overlay/system/bin/su
sudo systemctl restart waydroid-container
```

Waydroid also needs its seccomp profile to let the supercall through, since it
blocks `reboot` outright and that is the channel KSU uses:

```
reboot kill [0,3735928559,SCMP_CMP_NE]
```

Patch both the live profile and the template — `lxc.py` copies the template
over the live file on every `waydroid upgrade -o`, so patching only the live
one loses the change. Without it the container shows `Bad system call (core dumped)`.

## Verify

```bash
lsmod | grep kernelsu
sudo dmesg | grep -i kernelsu | tail -3
#   welcome to KernelSU version 32713, package name me.weishu.kernelsu
#   feature: registered handler for su_compat (id=0)

dkms status kernelsu

sudo lxc-attach -P /var/lib/waydroid/lxc -n waydroid -- \
  /system/bin/sh -c 'su -c id'
#   uid=0(root) gid=0(root) groups=0(root)
```

## Options

```bash
sudo ./install.sh --ksu-ref waydroid              # another branch
sudo ./install.sh --repo <git-url>                # another fork
sudo ./install.sh --src /path/to/KernelSU         # already-cloned tree
sudo ./install.sh --git-version 2713              # pin versionCode
sudo ./install.sh --no-load --no-systemd          # build only (CI)
sudo ./install.sh --uninstall
```

## Compatibility, stated plainly

**Android 11+ shares one module.** The kernel side has no SDK checks; the only
version-dependent code is Linux-kernel API adaptation. It hooks three paths
that have been stable across Android 11 → 17: `/system/etc/init/hw/init.rc`,
`/data/adb/ksud`, `/system/bin/su`.

**A different kernel is always a rebuild.** `vermagic` pins the module to one
exact kernel build. That is the problem DKMS solves: it automates the rebuild,
it does not remove it. `dkms.service` runs `dkms autoinstall` on kernel
installation, and `kernelsu-load.service` loads the result at boot.

If a new kernel changes APIs KSU has not adapted to yet, `dkms build` fails and
`dkms status` says so. Check with:

```bash
sudo dkms build -m kernelsu -v <version> -k $(uname -r)
```

See [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md) for the detail behind both claims.

## Files

```
install.sh                    clone, deploy, dkms add/build/install
Makefile.dkms                 build shim; carries the config exports
dkms.conf.in                  rendered by install.sh
scripts/load-kernelsu-mod     decompress + modloader, then verify
systemd/kernelsu-load.service loads before waydroid-container starts
docs/COMPATIBILITY.md         what is and is not portable
```

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `Unknown symbol ...` | loaded with `insmod` | use `load-kernelsu-mod` (modloader) |
| `Could not read ELF header` | fed a `.ko.zst` | the loader handles it; do not call modloader directly |
| `Module init failed` | already loaded | `sudo rmmod kernelsu` first |
| no `.ko` but build "succeeded" | `CONFIG_KSU` not `m` | check `Makefile.dkms` was deployed as `Makefile` |
| Manager says module version mismatch | versionCode fell back to 16 | pass `--git-version 2713` |
| `su: inaccessible or not found` in container | overlay link missing | see Container side |
| `Bad system call (core dumped)` | seccomp blocks `reboot` | patch seccomp, live **and** template |

## License

GPL-2.0-only, matching KernelSU. The module must be GPL to resolve kernel
symbols such as `kallsyms_lookup_name`.
