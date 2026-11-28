# 兼容性详解

> 这份文档回答一个具体问题：**同一个 `.ko` 能用在哪些组合上？**

## 结论速查

| 维度 | 是否通用 | 说明 |
|---|---|---|
| Android 版本（11 / 13 / 17） | ✅ 通用 | 内核侧零 Android 版本感知 |
| Waydroid 版本 | ✅ 通用 | 只依赖 LXC + seccomp |
| CPU 架构（x86_64） | ⚠️ 需对应架构编译 | arm64 需各自编译 |
| **内核版本** | ❌ **不通用** | vermagic 强绑定，必须重编 |
| **内核配置** | ❌ **不通用** | SMP/preempt 等选项变化也会导致 vermagic 不匹配 |

## Android 版本为什么能通用

### 内核侧无版本判断

实测 KSU v3.3.1 源码，内核侧（`runtime/`、`core/`、`hook/`）**没有**任何：

```
ro.build.version    android_version    SDK_INT    sdk_version
```

唯一与「版本」相关的是 Linux 内核版本：

```c
core/init.c:259   #if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 13, 0)
hook/lsm_hook.c   #if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 12, 0)
```

这是内核 API 适配，不是 Android 版本适配。

### 依赖的挂载点在 11→17 稳定

KSU 需要挂接三个位置，实测三者为 Android 长期稳定路径：

```
/system/etc/init/hw/init.rc      ← init.rc hook（注入 ksud 启动）
/data/adb/ksud                   ← 用户态 CLI（KSUD_PATH）
/system/bin/su                   ← su_compat 触发路径（SU_PATH）
```

### 用户态二进制与 Android 版本无关

`ksud` 是 **x86-64 glibc/bionic ELF**，不是 Java/APK：

```
$ file /data/adb/ksud
ELF 64-bit LSB pie executable, x86-64, dynamically linked
```

所以它不关心 Android SDK 版本 —— 只关心 CPU 架构。

**这意味着：同一个 `kernelsu.ko` + 同一个 `ksud`，可以在 A11、A13、A17 的 Waydroid 镜像里复用。**

## 内核版本为什么不通用

### vermagic 强绑定

```bash
$ modinfo kernelsu.ko | grep vermagic
vermagic: 6.18.65-1.cachylts1.fc45.x86_64 SMP preempt mod_unload
```

`vermagic` 由编译时的内核版本 + 关键配置生成。任何一个变化都会拒绝加载。

对于我们这台机器，实测经历：

```
6.18.60-1.cachylts1.fc45  →  .ko 可用
6.18.65-1.cachylts1.fc45  →  旧 .ko 失效，需重编
```

这就是为什么必须用 DKMS：**把重编自动化，而不是消除重编**。

### 非导出符号依赖

`kernelsu.ko` 有 18+ 个未定义符号，靠 modloader 从 kallsyms 运行时解析：

```
kallsyms_lookup_name          kallsyms_lookup_size_offset
set_fs_pwd                    tasklist_lock
__x64_sys_unshare             __x64_sys_close
ns_get_path                   seccomp_filter_release
strncpy_from_user_nofault     __tracepoint_sched_process_exec
change_pid                    set_cred_ucounts
dentry_open_nonotify          find_task_by_vpid
...
```

如果目标内核**移除**了其中某个符号（上游内核确实在逐步收紧），加载就会失败。此时需要：

1. 用目标内核的 kallsyms 核对符号是否存在
2. 或换 KSU 版本 / 打补丁绕过该符号

## 架构支持

本项目默认 x86_64（Waydroid 主流架构）。arm64 需要：

```bash
# 在 arm64 主机上
sudo ./install.sh
# modloader 会自动选 modloader-aarch64-glibc（需确认 release 有对应资产）
```

注意：`CONFIG_KSU_X86_PATCH_SYSCALL_DISPATCHER=y` 是 x86 专用。arm64 上应移除该选项（KSU 对 arm64 有另一套 syscall 挂钩路径）。

## Waydroid 特定要求

### 1. seccomp 必须放行 supercall

KSU 通过 `reboot(0xDEADBEEF, 0xCAFEBABE, ...)` 把 fd 传进内核。Waydroid 默认：

```
reboot            ← 全部拦截
```

表现：`Bad system call (core dumped)`。

需要：

```
reboot kill [0,3735928559,SCMP_CMP_NE]
```

含义：当 `arg0 != 0xDEADBEEF` 时 kill，即**只放行 KSU 的那一次调用**。

两个文件都要改：

```bash
LIVE=/var/lib/waydroid/lxc/waydroid/waydroid.seccomp
TPL=<waydroid源码>/data/configs/waydroid.seccomp

sudo sed -i 's/^reboot$/reboot kill [0,3735928559,SCMP_CMP_NE]/' "$LIVE"
sudo sed -i 's/^reboot$/reboot kill [0,3735928559,SCMP_CMP_NE]/' "$TPL"
```

**为什么必须改模板**：`lxc.py:296` 在每次 `waydroid upgrade -o` 时执行：

```python
command = ["cp", "-fpr", seccomp_profile, lxc_path + "/waydroid.seccomp"]
```

会覆盖现用文件。只改一处，下次 upgrade 就丢。

### 2. `/system/bin/su` 触发点

`SU_PATH` 硬编码在 `sucompat.c:31`，且 `/system` 只读。需要 overlay：

```bash
sudo mkdir -p /var/lib/waydroid/overlay/system/bin
sudo ln -sfn /data/adb/ksud /var/lib/waydroid/overlay/system/bin/su
```

### 3. 不要用 `ksud install`

它会失败：

```
Error: Failed to change SELinux context for /data/adb/ksud
Caused by: Invalid argument
```

因为容器 SELinux 是 Disabled。`su` 不需要它 —— 靠 `su_compat` + overlay 链接即可。

## 已知不可行项

| 项 | 状态 | 原因 |
|---|---|---|
| Magisk | ❌ | SELinux xattr 类型缺失 |
| `ksud install` | ❌ | SELinux context 设置失败 |
| `selinux_hide` feature | ❌ `NOT_SUPPORTED` | 宿主 SELinux 已 Disabled，无东西可隐藏 |
| 一份 ko 跨内核 | ❌ | vermagic |

## 验证矩阵

在本机（Fedora 45 / 6.18.65 / GTX 1080 / Waydroid A13）实测：

| 检查项 | 结果 |
|---|---|
| DKMS build | ✅ `kernelsu.ko` 7219576 bytes |
| vermagic 匹配 | ✅ `6.18.65-1.cachylts1.fc45.x86_64` |
| modloader 加载 | ✅ `KernelSU Version: 32713` |
| su_compat 注册 | ✅ `registered handler for su_compat (id=0)` |
| DKMS install | ✅ `installed (Original modules exist)` |
| .ko.zst 解压加载 | ✅ |
| 容器内 su | ✅ `uid=0(root)` |
