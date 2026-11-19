# UEFI GOP 到内核 VGA 的显示接管

## 实现与所有权

`boot/uefi/graphics.d` 在 Boot Services 有效期间获取 GOP、枚举并释放 QueryMode
返回的池内存，选择 1024×768 优先的 RGBX/BGRX 线性模式，调用 SetMode，绘制菜单。
如果 GOP 不可用，加载器仍可使用固件文本控制台；四架构参考平台回归要求 GOP 成功。
BitMask 和 BltOnly 模式目前不支持。

BootInfo v1 保持 152 字节，只交接经过校验的显存物理地址、长度、宽高、像素步长和
格式值，不保留固件协议指针。`drivers/video/framebuffer.d` 负责格式转换、裁剪、
步长和 MMIO 像素访问，字体位图由构建生成到 `build/generated/drivers/video/font.d`。
GOP 和 VGA 均使用 Sarasa Mono SC 生成的 8×18 ASCII 字模，保留大小写。
完整字体安装与重生成方法见 [字体说明](../assets/fonts/README.md)。

加载器在最终 GetMemoryMap 之前完成文件读取、分配和显示相关固件调用。第一次尝试
ExitBootServices 后，只允许重新 GetMemoryMap 和 ExitBootServices。地图键失效时最多
重试八次；此后遇到错误由各架构 `boot_halt` 本地停机，避免返回可能已部分关闭的固件。
这一路径不通过固件打印错误。

退出成功后经 `arch/<target>/boot.S` 跳转内核，`kernel/main.d` 调用
`drivers/video/vga.d` 独立接管显示。驱动查找 PCI `1234:1111`，通过 BAR0 获得
显存，通过 BAR2 的 Bochs DISPI MMIO 窗口关闭、配置并重新启用 1024×768×32 模式，
随后读取寄存器和显存验证结果。驱动自身不导入 UEFI 模块，也不调用 GOP。

Standard VGA 的 BAR2 还映射 VGA 属性控制器。初始化需要重置其索引/数据翻转位，
并设置 Palette Address Source 位以启用显示输出。只设置 DISPI 分辨率时，在没有
固件 VGA 初始化的 AArch64 上，显存读写会成功但屏幕仍保持空白；截图回归覆盖此问题。
这些 MMIO 寄存器属于设备布局，可供四架构共享，不要求 x86 端口指令。
寄存器行为对照 QEMU v10.2.1 的
[Standard VGA 实现](https://github.com/qemu/qemu/blob/v10.2.1/hw/display/vga.c)
及 [PCI MMIO 实现](https://github.com/qemu/qemu/blob/v10.2.1/hw/display/vga-pci.c)。

## 架构边界

- `arch/io.d`：x86 PCI 配置端口访问，其他参考板的 PCI ECAM 地址和访问方式。
- `arch/efi.d`：x86 UEFI Microsoft x64 调用桥和其他架构的 C ABI 调用。
- `arch/<target>/boot.S`：固件入口、内核跳转、启动失败本地停机。
- `arch/aarch64/uefi_video.d`：AAVMF 缺少 Standard VGA GOP 驱动时，在退出固件前
  安装一个仅支持当前 VGA 模式的 GOP 实现；已有 GOP 时保留固件实现。
- `arch/targets.json`：QEMU 机器、固件与输入设备配置；LoongArch64 菜单自动化使用
  xHCI USB 键盘经固件输入协议传递按键。
- `drivers/video/`：设备协议、显存绘图及字体，不包含 CPU 条件分支。

没有将通用 VGA 驱动放进 x86 目录：当前用到的 Standard VGA PCI MMIO 设备在四个
参考平台均可使用。未来若增加 x86 的传统 VGA 端口访问，其指令封装应放在
`arch/x86_64/`，与公共设备驱动分离。

## 验证

```sh
python3 tools/test.py
python3 tools/build.py all
python3 tools/qemu.py all --screenshots --exercise-menu
```

主机及内核契约测试覆盖 RGB/BGR 编码、越界裁剪、行尾 padding、映射长度、地址溢出、
大小写字形和无效映射。QEMU 回归还要求内核 VGA 寄存器及显存读取成功。
`tools/qmp.py` 使用 QMP 暂停来宾并获取显示截图，验证背景、横条、标题字形和菜单选择
区域，保存 PNG；与来宾自行报告的成功标志独立。`--exercise-menu` 发送按键进入
内存映射页、返回菜单并选择诊断启动，同时验证内存映射截图和内核收到的诊断标志。
菜单内存映射使用加载器静态区中的有界 128 KiB 缓冲，避免大型固件映射超过旧的
256 描述符容量，也避免占用固件应用栈。RISC-V 测试关机时使用 `-no-shutdown`
保留最终画面，截图后由测试进程结束 QEMU。

2026-11-19 四架构、512 MiB 内存、2 CPU 配置均已通过上述测试。完整测试同时检查物理
内存、SMP、VirtIO 块设备、默认 EXT4 根目录、系统字体读取、用户态特权隔离、IPC
及抢占调度；六种磁盘格式另由真实 mkfs 镜像的主机测试覆盖。

## 当前限制

原生显示驱动面向 QEMU Standard VGA，不覆盖真实 GPU、VirtIO GPU、显示热插拔或多屏。
PCI 枚举目前只扫描根总线。显示操作发生在启动阶段、沿用固件映射期间；进入每任务页表
后尚未建立长期显示 MMIO 映射或用户态显示服务，因此后续终端日志仍使用串口。
GOP 的 AArch64 补充实现只支持该 QEMU 设备和单一模式，不是通用固件显示驱动。
当前图形自动化覆盖默认启动、内存映射页及诊断启动；返回固件分支尚未自动化。
未在真机或其他固件/设备组合上验证，不据此宣称普遍硬件支持。

这次显示接管实现不代表设计文档中 M0–M11 和完整 L4Re 兼容目标已全部完成。
