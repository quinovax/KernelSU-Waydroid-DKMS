# KernelSU-Waydroid-DKMS

把 [KernelSU](https://github.com/tiann/KernelSU) 做成 **DKMS 内核模块**，给 Waydroid（以及任何 Android-in-LXC）提供 root。

- 内核升级后 **自动重编**，不用每次重新找 ko
- 走 `modloader` 运行时符号解析，绕开 18+ 个非导出符号导致的 `Unknown symbol`
- 自动处理 DKMS 默认输出的 `.ko.zst`（modloader 只吃未压缩 ELF）
- systemd 单元保证容器启动前模块就绪

## 为什么需要这个

Waydroid 是 LXC 容器，共享宿主内核。想在容器里拿到 root，只有两条路：

| 方案 | 结果 | 原因 |
|---|---|---|
| Magisk | **不可行** | 依赖 `lsetxattr` 打 SELinux label（`magisk_file`/`system_file`）。宿主 Fedora 策略里没有这些类型 → `lsetxattr: Invalid argument` → `Magisk environment incomplete, abort` |
| KernelSU | **可行** | 走 `reboot(2)` syscall + `SCM_RIGHTS` 传 fd，完全不碰 SELinux xattr |

所以这里做的是 KSU。

## 安装

```bash
git clone https://github.com/quinovax/KernelSU-Waydroid-DKMS.git
cd KernelSU-Waydroid-DKMS
sudo ./install.sh
```

自定义版本：

```bash
sudo ./install.sh --ksu refs/tags/v3.3.1        # 指定 KernelSU tag
sudo ./install.sh --src /path/to/KernelSU        # 用本地源码树
sudo ./install.sh --version 3.3.1+custom         # 自定义 DKMS 版本号
sudo ./install.sh --uninstall                    # 卸载
```

### 前置条件

```bash
# Fedora
sudo dnf install -y dkms kernel-devel-$(uname -r) git curl

# Debian / Ubuntu
sudo apt install -y dkms linux-headers-$(uname -r) git curl
```

### 容器内还需要一步

`su_compat` 的触发路径 `SU_PATH` **硬编码在内核里**：

```c
// sucompat.c:31
#define SU_PATH "/system/bin/su"
```

而 `/system` 是只读的，所以要在 overlay 里建这个链接：

```bash
sudo mkdir -p /var/lib/waydroid/overlay/system/bin
sudo ln -sfn /data/adb/ksud /var/lib/waydroid/overlay/system/bin/su
sudo chmod -R 755 /var/lib/waydroid/overlay/system/bin
```

然后重启容器：

```bash
sudo systemctl restart waydroid-container
```

验证：

```bash
sudo lxc-attach -P /var/lib/waydroid/lxc -n waydroid -- \
  /system/bin/sh -c 'su -c id'
# 期望: uid=0(root) gid=0(root) groups=0(root)
```

## 兼容性 — 请读这一节再决定是否使用

「通用」需要拆成两个维度看，**这两个维度的答案不一样**。

### Android 版本：11+ 通用 ✅

KernelSU 的内核侧**完全不感知 Android 版本**。实测源码里没有任何 `ro.build.version` / SDK_INT 判断。

它依赖的三个挂载点在 Android 11 到 17 全部一致：

| 路径 | Android 11 | Android 13 | Android 17 |
|---|---|---|---|
| `/system/etc/init/hw/init.rc` | ✅ | ✅ | ✅ |
| `/data/adb/ksud` | ✅ | ✅ | ✅ |
| `/system/bin/su` (su_compat) | ✅ | ✅ | ✅ |

所以**同一个 `.ko` 可以配不同 Android 版本的镜像**。

### 内核版本：**不通用** ❌

这是硬限制，必须说清楚：

```
vermagic: 6.18.65-1.cachylts1.fc45.x86_64 SMP preempt mod_unload
```

`vermagic` 绑定到 **确切的内核版本 + 编译配置**。换内核就必须重编 —— 这正是用 DKMS 的原因。

另外 `kernelsu.ko` 有 18+ 个未导出符号依赖：

```
kallsyms_lookup_name    set_fs_pwd            __x64_sys_unshare
tasklist_lock           __x64_sys_close       seccomp_filter_release
ns_get_path             strncpy_from_user_nofault  ...
```

这些是 `modloader` 在运行时从 kallsyms 解析的。如果目标内核把这些符号也移除了，加载会失败。

**结论：DKMS 解决的是「同一个内核升级后不用手动折腾」，不是「一份 ko 走天下」。**

## 内核升级后会怎样

`dkms.service` 已经 `enabled`，内核升级时会发生：

1. 新内核 + `kernel-devel` 装好
2. `dkms autoinstall` 自动为新内核编译 `kernelsu.ko`
3. 模块落到 `/lib/modules/<新内核>/extra/kernelsu.ko.zst`
4. 重启后 `kernelsu-load.service` 自动加载

如果第 2 步因为新内核 API 变化而失败：

```bash
dkms status kernelsu          # 看状态
sudo dkms build -m kernelsu -v <version> -k $(uname -r)  # 看具体报错
sudo journalctl -u dkms -n 50
```

KSU 上游会跟内核 API 变化（源码里有大量 `#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 12, 0)` 分支），但**新内核刚出时可能需要等上游适配**。

## 设计要点

### 为什么必须 `export CONFIG_KSU := m`

KSU 的 `Makefile:6` 就是这行。缺了它，kbuild 不会把 `kernelsu` 当模块编，只会跑 MODPOST 就结束 —— **不产出 `.ko`**，但也不报错。这个坑很隐蔽。

### 为什么必须走 modloader

```bash
insmod kernelsu.ko
# insmod: ERROR: could not insert module: Unknown symbol dentry_open_nonotify
# Unknown symbol change_pid / set_cred_ucounts / find_task_by_vpid ...
```

直接 `insmod` 一定失败。`modloader` 从 `/proc/kallsyms` 读地址，重定位后加载。所以需要：

```bash
sysctl -w kernel.kptr_restrict=0
```

### 为什么必须解压 .ko.zst

Fedora / openSUSE 的 DKMS 默认压缩模块。modloader 只读 ELF：

```
modloader: ERROR: -: Could not read ELF header of file.
```

`load-kernelsu-mod` 会自动判断后缀并解压到临时目录。

### Waydroid 的 seccomp 需要放行 supercall

KSU 靠 `reboot(0xDEADBEEF, ...)` 传 fd，Waydroid 默认 seccomp 把 `reboot` 全拦了，表现为 `Bad system call (core dumped)`。

要改成条件放行：

```
reboot kill [0,3735928559,SCMP_CMP_NE]
```

**注意**：`lxc.py` 每次 `waydroid upgrade -o` 都会用模板覆盖 seccomp，所以要连模板一起改：

```bash
# 现用文件
sudo sed -i 's/^reboot$/reboot kill [0,3735928559,SCMP_CMP_NE]/' \
  /var/lib/waydroid/lxc/waydroid/waydroid.seccomp

# 模板（防 upgrade -o 覆盖）
sudo sed -i 's/^reboot$/reboot kill [0,3735928559,SCMP_CMP_NE]/' \
  /path/to/waydroid/build/waydroid/data/configs/waydroid.seccomp
```

## 目录结构

```
.
├── install.sh                       # 安装/卸载
├── dkms.conf.in                     # DKMS 配置模板
├── scripts/
│   └── load-kernelsu-mod            # 加载器（处理 zst + modloader）
├── systemd/
│   └── kernelsu-load.service        # 开机自动加载
└── docs/
    └── COMPATIBILITY.md             # 兼容性详解
```

## 故障排查

| 现象 | 原因 | 处理 |
|---|---|---|
| `Unknown symbol` | 没用 modloader | 用 `load-kernelsu-mod`，别 `insmod` |
| `Could not read ELF header` | 喂了 `.ko.zst` | 加载器会自动解压；确认走的是加载器 |
| `Module init failed` | 模块已加载 | `rmmod kernelsu` 再试 |
| 容器内 `su: not found` | 缺 `/system/bin/su` 链接 | 见「容器内还需要一步」 |
| `Bad system call` | seccomp 拦了 supercall | 改 seccomp（现用 + 模板） |
| `dkms build` 失败 | 新内核 API 变化 | 看 `dkms build` 输出，等上游或改源码 |

## 验证清单

```bash
# 1. 模块加载
lsmod | grep kernelsu

# 2. KSU 版本
sudo dmesg | grep -i kernelsu | tail -5
# 期望: welcome to KernelSU version 32713
#       feature: registered handler for su_compat (id=0)

# 3. DKMS 状态
dkms status kernelsu

# 4. 容器内 root
sudo lxc-attach -P /var/lib/waydroid/lxc -n waydroid -- \
  /system/bin/sh -c 'su -c id; /data/adb/ksud -V'
```

## License

GPL-2.0 — 与 KernelSU 上游一致（内核模块必须 GPL 才能用 `kallsyms_lookup_name` 等符号）。
