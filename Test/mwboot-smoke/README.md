# mwboot-smoke：三体系脚本沙箱冒烟

不起 QEMU、不真机：用**命令替身**（mount/blkid/modprobe/qemu-nbd/… 记录调用参数）+
**伪造 efivarfs**（仓库真实样本 `vdinfo.txt` 与一个合成 vhd 样本）执行三体系脚本，断言
挂接/搬移/清理链路（DESIGN.md §7.2）。

## 运行

```sh
Test/mwboot-smoke/run-smoke.sh
```

依赖：`dash`、`busybox`（ash -n）、`bash`（构建期脚本语法门禁）。

## 覆盖点

- 静态语法门禁：`dash -n`（POSIX 运行期脚本）、`busybox ash -n`（mkinitcpio 钩子）、
  `bash -n`（dracut module-setup / mkinitcpio install / mkinitcpio.conf）；
- 解析链路：4 字节属性头剥离（真实样本含 `\x07\x00\x00\x00` + CRLF；合成样本仅 LF）、
  partguid 小写化、vdisk 反斜杠转斜杠；
- 挂接链路：efivarfs 幂等挂载 → blkid PARTUUID 定位 → ntfs 走 `ntfs3 失败 → ntfs-3g`
  回退链 / exfat 直挂 → `modprobe nbd max_part=16` → `qemu-nbd --connect --format=`
  → 设备与分区有界等待；
- 格式映射：`vdtype=vhd` → `--format=vpc`（真实样本 `vdtype=raw` → `--format=raw`）；
- 搬移与清理：宿主分区 `mount --move` 到 `<root>/host`；dracut shutdown 钩子与
  mkinitcpio run_cleanuphook 的 `--disconnect` + 卸载；
- dracut parse 钩子门控：有契约变量时 stdout 恰好 `need_shutdown`，无变量时零输出。

未覆盖（需真机/QEMU）：真实内核模块行为、udev 时序、root= 解析、systemd-shutdown 收尾。