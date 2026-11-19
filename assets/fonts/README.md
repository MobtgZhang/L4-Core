# 系统字体与早期终端字模

系统默认终端字体选择 [Sarasa Gothic](https://github.com/be5invis/Sarasa-Gothic)
中的 Sarasa Mono SC Regular 1.0.43，保留字母大小写。构建根盘时安装四套常规字体：

- Sarasa Mono SC 1.0.43：`SarasaMonoSC-Regular.ttf`。
- [Iosevka Term](https://github.com/be5invis/Iosevka) 34.9.1：`IosevkaTerm-Regular.ttf`。
- [IBM Plex Mono](https://github.com/IBM/plex) 2.005：`IBMPlexMono-Regular.ttf`，
  来自 `@ibm/plex-mono@1.1.0` release。
- [Recursive Mono Linear](https://github.com/arrowtype/recursive) 1.085：
  `RecursiveMonoLnrSt-Regular.ttf`。

完整 TTF、各自的 SIL Open Font License 和清单位于来宾的 `/usr/share/fonts/`。
这里安装各系列的一个 Regular 字重，未打包每个系列的所有字重和变体。
上游 URL、版本、归档成员、下载及解包后的 SHA-256 固定在 `fonts.lock.json`；
`tools/fonts.py` 验证后才安装。二进制字体缓存在 `build/font-downloads/`，
不纳入源码；首次构建需要网络、curl 和 7z。缓存完整后可离线构建。

早期 GOP 菜单和内核 VGA 共用从 Sarasa TTF 生成的 8×18 位图，覆盖可打印 ASCII
U+0020–U+007E。字模保留大小写；其它输入字节显示问号。完整 TTF 已在根盘中，
但目前没有内核运行时 TTF 渲染器、UTF-8 解码或中文排版，不能据此声称已实现中文终端。
`/etc/console.conf` 记录字体选择；早期渲染使用编译进程序的字模。

字模自动生成到 `build/generated/drivers/video/font.d`，测试参考像素位于
`build/generated/sarasa-ascii.json`，许可证保留在 `LICENSE-Sarasa.txt`。
源码只保留生成工具和字体锁文件；构建与主机契约测试会下载或复用校验过的 TTF，
通过 Pillow/FreeType 生成这些文件。无需先完成一次构建，也不提交生成文件。
手动重生成与验证可运行：

```sh
python3 tools/font_bitmap.py
python3 tools/test.py
python3 tools/build.py all
python3 tools/qemu.py all --screenshots --exercise-menu
```

生成命令拒绝与锁文件不符的输入字体。主机测试检查大小写字形不同、像素、裁剪与 fallback；
QMP 截图测试验证 GOP 标题、内核标题以及 `Aa Bb Cc Xx Yy Zz` 的每个像素。
来宾还通过 EXT4 读取四个 TTF 的文件头和偏移 8191 后的内容，验证字体确实安装在根盘。
