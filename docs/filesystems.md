# 文件系统与默认 EXT4 根盘

## 启动介质与根目录

参考平台使用两块 VirtIO PCI 磁盘。第一块是 FAT32 ESP，存放架构对应的
`EFI/BOOT/*.EFI`、`kernel.elf` 和 `initrd.tar`。UEFI 加载器通过固件文件协议
读取这些文件，显示 GOP 菜单，然后调用 `ExitBootServices()` 进入内核。

第二块是 GPT 磁盘。内核通过原生 VirtIO 块驱动读取主备 GPT，从 Linux 文件系统
分区挂载已校验的干净 EXT4 卷作为 `/`，再加载该卷上的静态 D 引导程序。
内核导入 USTAR 后回收 initrd 的物理页，切换根目录时丢弃临时 VFS 节点。根盘文件按请求直接从磁盘读取，每个文件
不再受内存 VFS 的 2048 字节容量限制。挂载失败保留前一个根目录。当前挂载验证超级块、
格式特性和几何范围；文件与目录元数据在访问时进一步检查。没有实现固件直接从 EXT
加载 EFI 程序。

`tools/rootfs.py` 使用标准 `mkfs.ext4` 创建 128 MiB、4 KiB 块的根盘，并以
`e2fsck -f -n` 检查。保留 extent、64bit 和 metadata_csum 等默认特性。
目录树位于 `build/<arch>/root/`，根盘位于 `build/<arch>/rootfs.ext4`，包含：

- `/etc/motd`：用于确认实际访问 EXT4 根目录的启动信息。
- `/boot/init.elf`：架构对应的静态 D 引导程序。
- `/etc/fstab`：声明参考平台第二块 VirtIO 盘的第一分区为只读 EXT4 根目录。
- `/etc/console.conf`：记录 Sarasa Mono SC 和保留大小写的设置。
- `/usr/share/fonts/`：四套字体、许可证和 SHA-256 清单。

这些配置文件目前记录镜像约定，尚无通用 fstab 或控制台配置加载服务。
QEMU 工具生成 `data.img`，包含根分区、独立的 1 MiB 测试分区和备份 GPT；块设备
写入测试只访问带测试类型与签名的分区，完成后恢复原数据。根文件系统以只读方式使用。

## 格式支持范围

所有标准磁盘格式提供挂载、按路径查找、逻辑字节数查询和按偏移读取，默认只读。
FAT16/32 可显式选择 `DiskAccess.overwrite`，用于覆盖已有文件的部分或全部内容。
NTFS 和 EXT2/3/4 仍只读，EXT4 根目录也拒绝创建和删除。

`/data` 位于专用 GPT 分区，使用项目自有格式，支持创建、覆盖和删除普通文件。
上限为 16 个平铺文件，每个文件 2 KiB。更新按先刷新数据、再刷新记录头的顺序
提交到交替副本。挂载检查记录头和数据校验和，并在新副本损坏时尝试恢复旧副本。

- FAT16：512 字节扇区，根目录中的 ASCII 8.3 短名称；校验文件簇链和边界。
  尚无子目录或 VFAT 长文件名。
- FAT32：512 字节扇区、active FAT、嵌套目录、ASCII 8.3 短名称；文件簇链须与
  文件长度吻合，目录遍历有簇数量上限。尚无 VFAT 长文件名。
- NTFS：3.0/3.1、512 字节扇区、512–4096 字节 FILE 记录；验证 update-sequence，
  支持 resident/nonresident、带符号 runlist、稀疏与未初始化区域。
  通过扫描 MFT 的 FILE_NAME 父引用查找路径，上限 1048576 个记录。
  仅支持 ASCII 名称精确匹配；不支持 attribute list、多段属性、压缩、加密、
  reparse point 和索引加速。非零卷标志的卷拒绝挂载，尚无日志回放。
- EXT2/3：1/2/4 KiB 块、直接块和一至三级间接块、嵌套目录与稀疏文件。
  EXT3 日志必须已恢复且卷状态干净。
- EXT4：另支持有界深度 extent 树、64 位块地址和未写入 extent 的零填充。
  启用 metadata_csum 时验证超级块及 inode 的 CRC32C。目录块、组描述符和外部
  extent 节点的完整 checksum 验证尚未实现，不能将当前校验视为全面的元数据完整性检查。
  拒绝需要日志恢复、加密、压缩、inline data、bigalloc 和未知布局。

EXT 路径保留大小写，`Case.txt` 与 `case.txt` 可分别访问；FAT 使用其短名称匹配语义。
EXT 符号链接尚不跟随，目录查找为线性扫描，单目录最多遍历 65536 个块。
所有格式要求规范绝对路径，拒绝 `.`、`..`、重复分隔符和越界请求。
当前没有完整 POSIX 文件描述符、目录枚举、权限模型或通用 mount 服务。

### FAT 原位覆盖

内核调用 `Vfs.mountDisk` 或 `Vfs.mountPartition` 时可显式传入 `DiskAccess.overwrite`。
调用者须独占底层分区，并提供扇区写入和刷新操作。覆盖前检查 FAT 干净和无硬错误标志、
有效 FAT 项的镜像一致性以及待写簇链前缀的目录和 FAT 引用。只读文件、交叉簇链、
越过 EOF、超过 1048576 簇的卷和禁用 FAT 镜像的 FAT32 卷会被拒绝。每次覆盖仅可触及文件的
前 256 簇，目录检查的最大深度为 32。开启写权限的文件句柄不触发写盘。

覆盖操作保留文件长度、目录项和分配表。对非整扇区写执行读改写，成功返回已刷新的
字节数。设备错误后若可刷新已写前缀，则返回短写，VFS 句柄只前移该前缀的字节数。
刷新失败返回设备错误，数据持久性不确定。部分写入和断电不具备原子性。
默认启动镜像不自动启用 FAT 覆盖，创建、扩展、截断、删除及日志恢复尚待实现。

## 代码边界

`drivers/block/device.d` 定义按 512 字节扇区访问的设备契约；具体硬件由 VirtIO
驱动负责，CPU 的 MMIO 和 PCI 配置访问由 `arch/` 提供。
`servers/vfs/volume.d` 提供有界的分区字节视图和显式小端解码，文件系统解析不依赖
主机结构体对齐。`disk.d` 探测格式并派发至 `fat16.d`、`fat32.d`、`ntfs.d` 和 `ext.d`。

`servers/storage/partition.d` 提供有界 MBR/GPT 分区发现，校验扇区范围、重叠和
表几何。GPT 路径同时校验保护性 MBR、主备头和分区表各自的 CRC，以及主备表一致性。
发现与格式探测分离，
`DiskFilesystem.mount(device, firstSector, sectorCount)` 读取显式选择的分区；
`Vfs.mountPartition(path, device, partition)` 将发现结果交给同一挂载路径。
`Vfs.mountRoot(device)` 接受整盘 EXT2/3/4 作为根盘。
`Vfs.mountRootPartition(device, partition)` 接受显式选择的 EXT2/3/4 分区。
`Vfs.mountPartition(path, device, partition)` 可把 FAT16/FAT32/NTFS/EXT2/3/4
分区挂载到目录。存储服务按 PCI 枚举顺序探测最多 16 个 VirtIO 块设备，在每个磁盘上
验证分区表、EXT 卷以及目标架构的 `/boot/init.elf`，并选择首个通过验证的设备。
有分区表的候选磁盘须具有唯一的 Linux 文件系统分区。探测失败的设备在确认重置并关闭 PCI 总线主控后
释放 DMA 页。
参考镜像使用 EXT4，包含架构对应的 `/boot/init.elf` 和独立的 `/boot/child.elf`。
驱动 MMIO 和 DMA 缓冲在切换任务页表后仍可供内核使用。存储服务在内核内运行，
独立用户态存储服务与 IOMMU 隔离仍待实现。

## 验证与结果

```sh
python3 tools/test.py
python3 tools/test_filesystems.py
python3 tools/build.py all
python3 tools/qemu.py all --screenshots --exercise-menu
python3 tools/qemu.py all --no-video --cpus 1 --extra-block-device
```

主机测试使用真实 mkfs 工具生成六种镜像，通过 D 读取器验证小文件、空文件、
400123 字节跨块读取、EOF、文件字节数、路径校验和只读契约。运行时契约测试同时验证 MBR
和 GPT 分区范围、重叠和越界拒绝。EXT 镜像另验证嵌套目录、大小写和
稀疏边界，FAT32 验证嵌套目录，EXT4 验证 VFS 流式读取与失败挂载保留旧根。
损坏镜像测试覆盖 FAT32 簇链与根目录范围、NTFS FILE/update-sequence、
EXT 目录记录、inode 表范围、日志恢复标志和 CRC32C。文件系统测试产物位于
`build/filesystem-tests/`；它们是可丢弃的普通文件，不挂载主机设备。

QEMU 回归在四架构上验证实际 VirtIO 根盘挂载、`/etc/motd` 和四套字体的
跨偏移读取。测试磁盘另含独立的 FAT16 GPT 分区。来宾核验专用分区类型、原始
内容和默认只读行为后，显式启用覆盖，跨簇写入并刷新，重新挂载后核对整份文件，
最后恢复原始内容。串口必须包含以下标记，并同时通过其它内核测试：

```text
PASS default EXT4 root mounted from hardware block device
PASS EXT4 root selected from validated primary and backup GPT
PASS bootstrap user ELF validated and loaded from EXT4
PASS four system font families streamed from EXT4 root
PASS managed VirtIO block flush
PASS FAT16 overwrite flushed remounted and restored through managed VirtIO
BOOT TEST PASS
```

块设备写入和刷新测试只使用带专用标记的 GPT 测试分区，校验写入内容并恢复原扇区。
当运行在带此测试分区的镜像上时，另一个用例通过 VFS 写入 `/data` 的临时文件，
通过同一 VirtIO 磁盘重新挂载数据卷验证内容，随后删除测试文件。

结果、完整命令与日志路径记录在 `build/<arch>/qemu-result.json`。
NTFS 嵌套目录、EXT 三级间接和外部 extent 树虽有读取实现，目前测试镜像尚未覆盖
全部组合。FAT 覆盖测试包括跨扇区和跨簇写入、非零分区偏移、短写、刷新失败、重挂载，
以及脏卷、只读属性、FAT 镜像不一致和交叉引用拒写。测试以 `mtype` 读取整文件，
用 `fsck.fat -n` 校验镜像。该覆盖路径在主机镜像上验证，来宾 VirtIO 使用 `/data`
和专用测试分区验证写入。
