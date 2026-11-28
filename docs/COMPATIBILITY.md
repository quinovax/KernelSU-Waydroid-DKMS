# Compatibility

Answers one question precisely: **what does one built module actually cover?**

| Dimension | Portable? | Why |
|---|---|---|
| Android 11 / 13 / 17 | yes | kernel side has no SDK checks |
| Waydroid version | yes | depends only on LXC + seccomp |
| CPU architecture | no | `CONFIG_KSU_X86_PATCH_SYSCALL_DISPATCHER` is x86-only; arm64 needs its own build |
| Kernel version | **no** | `vermagic` pins one exact build |
| Kernel config | **no** | SMP / preempt changes also change `vermagic` |

## Android version is portable

The kernel-side sources contain no Android version checks:

```
ro.build.version   android_version   SDK_INT   sdk_version
```

grep finds none of them in `core/`, `runtime/`, `hook/`. The only version
conditionals are Linux-kernel API branches:

```c
core/init.c:259    #if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 13, 0)
hook/lsm_hook.c    #if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 12, 0)
```

Three hooked paths are stable from Android 11 to 17:

```
/system/etc/init/hw/init.rc   init.rc hook, injects ksud at boot
/data/adb/ksud                userspace CLI (KSUD_PATH)
/system/bin/su                su_compat trigger (SU_PATH)
```

`ksud` is a native ELF, not an APK or JVM artifact:

```
$ file /data/adb/ksud
ELF 64-bit LSB pie executable, x86-64, dynamically linked
```

So one `.ko` plus one `ksud` serves an A11, A13 and A17 image alike.

## Kernel version is not portable

```bash
$ modinfo kernelsu.ko | grep vermagic
vermagic: 6.18.65-1.cachylts1.fc45.x86_64 SMP preempt mod_unload
```

A real sequence from this machine:

```
6.18.60-1.cachylts1.fc45   module worked
6.18.65-1.cachylts1.fc45   old module refused, rebuilt via DKMS
```

DKMS automates the rebuild; it cannot avoid it.

## Unresolved symbols

The module carries ~28 undefined symbols by design, resolved by modloader from
`/proc/kallsyms` at load time:

```
kallsyms_lookup_name        kallsyms_lookup_size_offset
set_fs_pwd                  tasklist_lock
__x64_sys_unshare           __x64_sys_close
ns_get_path                 seccomp_filter_release
strncpy_from_user_nofault   __tracepoint_sched_process_exec
change_pid                  set_cred_ucounts
dentry_open_nonotify        find_task_by_vpid
...
```

`KBUILD_MODPOST_WARN=1` downgrades modpost's complaints so `.ko` is emitted at
all. If a target kernel removes one of these symbols from kallsyms, loading
fails and needs a newer KSU or a patch.

## Why stock `tiann/KernelSU` does not work here

`kernel/infra/file_wrapper.c` includes `objsec.h` unconditionally. That header
only exists inside a full kernel source tree; `/usr/src/kernels/<ver>/security/`
on Fedora contains `apparmor/`, `bpf/`, `integrity/`, `ipe/` and **no**
`selinux/objsec.h`. `find /usr/src -name objsec.h` returns nothing.

Waydroid branches guard it:

```c
#ifdef CONFIG_KSU_SELINUX
#include "objsec.h"
#include "selinux/selinux.h"
#endif
```

Three files use it this way: `infra/file_wrapper.c`, `selinux/selinux.c`,
`feature/selinux_hide.c`. With `CONFIG_KSU_SELINUX` off they compile without
the header, which is what makes a stock-header build possible.

Cost of disabling it: KSU's own SELinux integration. On Waydroid that is
already inert —

```
$ getenforce
Disabled
$ ls -A /sys/fs/selinux | wc -l
0
```

— and `ksud feature list` reports `selinux_hide` as `NOT_SUPPORTED` either way.

## Waydroid-specific requirements

### seccomp must let the supercall through

KSU passes the fd via `reboot(0xDEADBEEF, ...)`. Waydroid's profile blocks
`reboot` entirely, which surfaces as `Bad system call (core dumped)`.

```
reboot kill [0,3735928559,SCMP_CMP_NE]
```

Patch the live file **and** the template:

```bash
LIVE=/var/lib/waydroid/lxc/waydroid/waydroid.seccomp
TPL=<waydroid-source>/data/configs/waydroid.seccomp
for f in "$LIVE" "$TPL"; do
  sudo sed -i 's/^reboot$/reboot kill [0,3735928559,SCMP_CMP_NE]/' "$f"
done
```

`lxc.py` does `cp -fpr <template> <live>` on every `waydroid upgrade -o`, so a
live-only edit is lost on the next upgrade.

### `/system/bin/su` trigger

`SU_PATH` is hardcoded in `sucompat.c` and `/system` is read-only:

```bash
sudo mkdir -p /var/lib/waydroid/overlay/system/bin
sudo ln -sfn /data/adb/ksud /var/lib/waydroid/overlay/system/bin/su
```

### Do not run `ksud install`

```
Error: Failed to change SELinux context for /data/adb/ksud
Caused by: Invalid argument
```

Container SELinux is Disabled, so it cannot set contexts. `su` does not need
it — `su_compat` plus the overlay link is sufficient.

## What does not work here

| Item | Status | Why |
|---|---|---|
| Magisk | no | SELinux xattr types absent on a distro kernel |
| `ksud install` | no | cannot set SELinux context |
| `selinux_hide` feature | `NOT_SUPPORTED` | host SELinux already Disabled |
| one `.ko` across kernels | no | `vermagic` |
| upstream `tiann` on stock headers | no | unconditional `objsec.h` |

## Verified on this machine

Fedora 45, kernel `6.18.65-1.cachylts1.fc45.x86_64`, Waydroid A13 (SDK 33):

| Check | Result |
|---|---|
| clone + deploy from git | `supechicken/KernelSU@waydroid-experimental` |
| DKMS build | `kernelsu.ko` produced |
| vermagic | matches `6.18.65-1.cachylts1.fc45.x86_64` |
| build for a second kernel | also succeeds (`6.18.60`) |
| `.ko.zst` decompress + modloader | `KernelSU Version: 32713` |
| su_compat registered | `registered handler for su_compat (id=0)` |
| container `su -c id` | `uid=0(root)` |
| features | `su_compat` ENABLED, `kernel_umount` ENABLED |
