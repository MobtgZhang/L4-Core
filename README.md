# L4-Core

使用 D / LDC BetterC 实现的多架构微内核开发项目，设计依据见
[L4-system.md](reports/L4-system.md)。原生内核 ABI 独立于 L4Re；当前尚未实现
完整 L4Re 兼容层，也不等同于上游 l4re-core 的完整 D 移植。

当前 QEMU 参考平台覆盖 x86-64、AArch64、RISC-V64、LoongArch64，包含：

- UEFI PE/COFF 加载器、GOP 图形启动菜单、ELF 校验和 BootInfo 交接。
- `ExitBootServices()` 后独立编程 QEMU Standard VGA，使用内核字体绘制启动界面。
- 物理页分配、架构页表、两个隔离的 D 用户任务、系统调用和定时器抢占。
- Capability、同步 IPC call/reply、超时和撤销的基础实现及测试。
- 固件 CPU 拓扑解析、辅助 CPU 启动及共享锁压力测试。
- Initrd / 内存 VFS、VirtIO PCI 块设备，以及 FAT16、FAT32、NTFS、EXT2/3/4 只读文件读取。
- 默认 EXT4 根文件系统，安装 Sarasa、Iosevka、IBM Plex、Recursive 四套字体；早期控制台
  使用 Sarasa Mono SC 字模，保留大小写。

这些功能属于开发原型。VFS 和设备管理目前在内核初始化期间运行，尚未完成独立
用户态服务部署；当前没有完整 Pager、Root Server、通用驱动生态或 L4Re API。

## 构建与验证

依赖 LDC、四架构 GNU binutils、QEMU、EDK2 固件、Python 3、dosfstools 和
mtools；EXT4 镜像需要 e2fsprogs，字体下载/解包需要 curl 和 7z，字模生成需要
Python Pillow/FreeType。字模和截图参考数据自动生成到 `build/generated/`，不提交生成文件。
完整文件系统测试还需要 ntfs-3g 的 `mkfs.ntfs`、`ntfscp`。
平台设置及固件路径统一放在 [arch/targets.json](arch/targets.json)。
当前验证环境使用 LDC 1.43.0、GNU binutils 2.46、QEMU 10.2.1；每次构建将
编译器版本和产物 SHA-256 保存到 `build/<arch>/manifest.json`。

在仓库根目录直接打开 UEFI 图形启动菜单：

```sh
make run
```

该命令先构建 x86-64，再以 GTK 窗口启动 QEMU，串口输出保留在终端。
关闭窗口即可退出；内核测试结束后窗口仍保留，方便查看最终画面。
首次构建会下载固定版本的字体。可选择其它架构、CPU 数量或显示后端：

```sh
make run ARCH=aarch64
make run ARCH=riscv64
make run ARCH=loongarch64
make run CPUS=4 QEMU_DISPLAY=sdl
make help
```

`QEMU_DISPLAY` 与桌面会话的 `DISPLAY` 环境变量分开设置。
运行时临时文件默认存放在 `build/tmp/`，可通过 `QEMU_TMPDIR` 调整。
`make` / `make build` 构建默认架构，`make build-all` 构建四架构；
`make test`、`make test-fs` 和 `make check ARCH=all` 分别执行下面的对应验证：

```sh
python3 tools/test.py
python3 tools/test_filesystems.py
python3 tools/build.py all
python3 tools/qemu.py all --screenshots --exercise-menu
```

四架构测试均使用真实 UEFI 固件和 FAT ESP，要求串口出现 `BOOT TEST PASS`，
同时验证 GOP 菜单、内核 VGA 画面中的颜色与字形像素。超时视为失败。
结果保存在 `build/<arch>/qemu-result.json`、`qemu.log`、`gop-menu.png`
和 `kernel-vga.png`。菜单交互测试另保存 `firmware-memory-map.png`。
启动介质是 FAT32 `build/<arch>/esp.img`，EFI 和内核位于对应 `esp/`；
系统根盘为 `build/<arch>/rootfs.ext4`，测试运行时复制成可丢弃的 `data.img`。
固件先读取 ESP；内核退出 Boot Services 后通过 VirtIO 驱动挂载 EXT4 根目录。
这里的默认 EXT4 指系统根文件系统。

单独运行某架构并显示窗口：

```sh
python3 tools/qemu.py x86_64 --interactive --display gtk
```

启动菜单按 `1` 或回车启动，按 `2` 设置诊断标志后启动，按 `3` 查看内存映射，
按 `4` 或 Escape 返回固件；默认三秒启动。内存映射页按任意键返回。
这是测试内核，完成测试后停机或退出 QEMU。

## 代码组织

CPU 指令、特权级、页表、中断、SMP 启动、平台地址和固件差异放在 `arch/`；
架构选择接口也位于此目录。`boot/` 负责加载协议，`abi/` 负责公共布局，
`kernel/` 负责内核机制，`drivers/` 放设备协议与驱动，`servers/` 放服务逻辑。
设备寄存器布局归设备驱动所有，例如 PCI Standard VGA 的 BAR2 MMIO 布局可以
跨架构共享；CPU 的 PCI 配置访问机制由 `arch/io.d` 提供。

显示接管的具体约束、故障修复及测试方法见
[boot-display.md](docs/boot-display.md)。文件系统格式、只读范围和根盘布局见
[filesystems.md](docs/filesystems.md)，字体来源和字模生成方法见
[字体说明](assets/fonts/README.md)。
