# Astra Branch (`astra`)

Built on top of `ci-build` while keeping **`main`** 100% untouched for easy GitHub web-UI syncing from `kusti420/galaxy-a52s-kernel`.

`astra/apply-astra.sh` supports both kernel targets: **6.12** (One UI 9 `6.12.97` and the Qualcomm BSP) and **6.18** (`6.18-ack`, ACK `android17-6.18`). The script reads the kernel version from the source tree's `Makefile` and picks the matching SUSFS patch.

## What's Added on `astra`

| Feature | Version / Source | Notes |
|---|---|---|
| **BakaSU** | **`v1.0.0`** (`5a0e8dd6cbfe62690d8060a3c3e98d35fe686eac`) | Built-in (`CONFIG_KSU=y`), full history cloned for version code calculation |
| **SUSFS** | **`v2.4.0`** | 6.12: `simonpunk/susfs4ksu`, `gki-android16-6.12` @ `645cbae074d0c2d13490af771ec35326e399e816`. 6.18: `LingLuo17/susfs4ksu`, `gki-android17-6.18` @ `7d7ca876edd9e11990f739fb72ad0789bc784932`. Matches BakaSU `v1.0.0` inline hooks including `CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER=y` |
| **NoMount** | **`v2.4.0`** (`maxsteeel/nomount` @ `950d2ca6193d26fcd460e39397c31758e04d06ae`) | Built-in (`CONFIG_NOMOUNT=y`) linked at `fs/nomount` |
| **Mountify** | `CONFIG_TMPFS_XATTR=y` | Also enables `CONFIG_TMPFS_POSIX_ACL=y` |
| **Droidspaces** | `001.GKI-6.12-or-above-fix_sysvipc_kabi.patch` + full config fragment | See audit below |
| **Kernel naming** | **`6.12.97-Astra-4k-g11eb79be566c`** / **`6.18.33-Astra-4k-g00c8666046c2`** (configurable via `ASTRA_KREL` / `ASTRA_KREL618`) | Inserts `Astra` after the kernel version |

## 6.18 Support (`6.18-dev`)

On the `astra` branch with `build_618_ack` selected, `ci/build-variant.sh` now applies `astra/apply-astra.sh` to the ACK `android17-6.18` tree before building the GKI kernel and vendor modules. It uses the same BakaSU/SUSFS/NoMount/Mountify/Droidspaces config fragment as 6.12 and sets the 6.18 kernel release to `6.18.33-Astra-4k-g00c8666046c2`. Building `6.18-ack` with `source_ref=main` stays clean upstream.

## Droidspaces Config Audit (vs. `patches/oneui-612/release97/base/susfs.config`)

### Newly enabled in `astra/configs/droidspaces-mountify.fragment`
- `CONFIG_SYSVIPC=y` *(paired with `001.GKI-6.12-or-above-fix_sysvipc_kabi.patch`)*
- `CONFIG_POSIX_MQUEUE=y`
- `CONFIG_IPC_NS=y` *(becomes visible once `SYSVIPC` or `POSIX_MQUEUE` is `=y`)*
- `CONFIG_PID_NS=y`
- `CONFIG_USER_NS=y`
- `CONFIG_DEVTMPFS=y`
- `CONFIG_NETFILTER_XT_MATCH_ADDRTYPE=y`
- `CONFIG_IP6_NF_NAT=y`
- `CONFIG_IP6_NF_TARGET_MASQUERADE=y` *(becomes visible once `IP6_NF_NAT` is `=y`)*
- `CONFIG_MACVLAN=y`
- `CONFIG_NETFILTER_XT_MATCH_RECENT=y`
- `CONFIG_IP_SET=y`
- `CONFIG_IP_SET_HASH_IP=y` *(becomes visible once `IP_SET` is `=y`)*
- `CONFIG_IP_SET_HASH_NET=y` *(becomes visible once `IP_SET` is `=y`)*
- `CONFIG_NETFILTER_XT_SET=y` *(becomes visible once `IP_SET` is `=y`)*
- `CONFIG_TMPFS_POSIX_ACL=y`
- `CONFIG_TMPFS_XATTR=y`
- `CONFIG_CGROUP_PIDS=y` *(**kABI warning:** no kABI patch covers this; only use together with matching rebuilt modules from the same build!)*

### Already `=y` in base `6.12.97` config
- `CONFIG_NAMESPACES`, `CONFIG_UTS_NS`, `CONFIG_NET_NS`
- `CONFIG_SECCOMP`, `CONFIG_SECCOMP_FILTER`
- `CONFIG_CGROUPS`, `CONFIG_MEMCG`, `CONFIG_MEMCG_V1`, `CONFIG_CFS_BANDWIDTH`, `CONFIG_CGROUP_CPUACCT`, `CONFIG_CPUSETS`, `CONFIG_CPUSETS_V1`
- `CONFIG_BLK_DEV_LOOP`, `CONFIG_EXT4_FS`, `CONFIG_VETH`, `CONFIG_BRIDGE`, `CONFIG_OVERLAY_FS`, `CONFIG_FUSE_FS`, `CONFIG_TUN`, `CONFIG_SWAP`
- `CONFIG_IP_NF_TARGET_REJECT`, `CONFIG_IP6_NF_TARGET_REJECT`, `CONFIG_NETFILTER_XT_TARGET_LOG`, `CONFIG_NF_NAT_MASQUERADE`, `CONFIG_NETFILTER_XT_TARGET_MASQUERADE`, `CONFIG_IP_NF_TARGET_MASQUERADE`

### Intentionally NOT added / Removed in Linux 6.12
- `CONFIG_MEMCG_SWAP` — **removed in Linux 6.1** (swap accounting is built in automatically when `CONFIG_MEMCG=y` and `CONFIG_SWAP=y`; both are enabled).
- `CONFIG_DEVTMPFS_MOUNT` — **not enabled** (not requested; auto-mounting devtmpfs on `/` can interfere with Android `init`/`ueventd`).
- New mount API (`fsopen()`), cgroup v2, cgroup namespace, PTY/devpts/epoll/signalfd, `pivot_root`/procfs/sysfs — built into Linux 6.12 automatically (no Kconfig toggle).

> **kABI Warning:** Because `CONFIG_CGROUP_PIDS=y` changes `task_struct`/cgroup layout without a kABI workaround patch, **always flash the matching kernel modules built alongside this kernel Image**. Mixing an Astra `Image` with modules built from stock `main` can bootloop.
