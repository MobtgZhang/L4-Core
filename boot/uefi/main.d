module boot.uefi.main;
import boot.uefi.protocol;
import boot.common.elf;
import abi.bootinfo;
import abi.native;
import arch.efi : prepareHandoff;
import boot.uefi.graphics : GopMenu;
import arch.uefi_input : readFirmwareKey;

@nogc nothrow:
__gshared SystemTable* system;
__gshared void* imageHandle;
__gshared bool verbose;
__gshared GopMenu graphicsMenu;
// Some firmware exposes thousands of descriptors after USB initialization.
// Keep this bounded scratch area outside the small firmware application stack.
align(8) __gshared ubyte[128 * 1024] menuMemoryMap;
extern (C) void kernel_jump(ulong entry, BootInfo* info, ulong stack) @nogc nothrow;
extern (C) void boot_halt() @nogc nothrow;

void print(scope const(char)[] text)
{
    if (system.output is null)
        return;
    wchar[128] buf;
    size_t used;
    foreach (c; text)
    {
        if (c == '\n')
        {
            buf[used++] = '\r';
            if (used == 126)
            {
                buf[used] = 0;
                call(system.output.print, cast(ulong) system.output, cast(ulong) buf.ptr);
                used = 0;
            }
        }
        buf[used++] = cast(wchar) c;
        if (used >= 126)
        {
            buf[used] = 0;
            call(system.output.print, cast(ulong) system.output, cast(ulong) buf.ptr);
            used = 0;
        }
    }
    buf[used] = 0;
    call(system.output.print, cast(ulong) system.output, cast(ulong) buf.ptr);
}

void hex(ulong value)
{
    char[16] digits;
    foreach (i; 0 .. 16)
        digits[15 - i] = "0123456789abcdef"[(value >> (i * 4)) & 15];
    print(digits[]);
}

Status pages(ulong number, out ulong address)
{
    return call(system.boot.f[BootService.allocatePages], 0, MemoryKind.loaderData, number, cast(ulong)&address);
}

private void freePages(ulong address, ulong number)
{
    if (number)
        call(system.boot.f[BootService.freePages], address, number);
}

Status readFile(File* root, const(wchar)* path, out ubyte[] contents)
{
    contents = null;
    File* f;
    auto status = call(root.open, cast(ulong) root, cast(ulong)&f, cast(ulong) path, 1, 0);
    if (status)
        return status;
    scope (exit)
        call(f.close, cast(ulong) f);
    auto file = cast(ulong) f;
    ulong size;
    status = call(f.setPosition, file, ulong.max);
    if (!status)
        status = call(f.getPosition, file, cast(ulong)&size);
    if (!status)
        status = call(f.setPosition, file, 0);
    if (status)
        return status;
    if (!size || size > maxInitrdBytes)
        return invalidParameter;
    ulong address, pageCount = (size + 4095) / 4096;
    status = pages(pageCount, address);
    if (status)
        return status;
    ulong read = size;
    status = call(f.read, file, cast(ulong)&read, address);
    if (status || read != size)
    {
        freePages(address, pageCount);
        return status ? status : deviceError;
    }
    contents = (cast(ubyte*) address)[0 .. cast(size_t) size];
    return success;
}

bool menu()
{
    bool memoryMapVisible;
    print("\nD-L4 Native Microkernel -- UEFI\n");
    print("1. Boot system\n2. Boot with diagnostics\n3. Firmware memory map\n"
            ~ "4. Return to firmware\nBooting in 3 seconds; press 1-4.\n");
    if (graphicsMenu.initialize(system) == Result.ok)
    {
        print("PASS UEFI GOP graphics menu initialized\n");
        graphicsMenu.draw();
    }
    else
        print("GOP unavailable: using firmware text console.\n");
    if (system.input is null)
        return true;
    // Use an EFI timer event so WaitForEvent can dispatch console callbacks.
    // Stall alone does not drive every firmware's asynchronous input stack.
    void* timer;
    auto timerStatus = call(system.boot.f[BootService.createEvent],
            0x80000000, 0, 0, 0, cast(ulong)&timer); // EVT_TIMER, no notify callback.
    if (timerStatus == success)
        timerStatus = call(system.boot.f[BootService.setTimer],
                cast(ulong) timer, 1, 100_000); // Periodic, 10 ms in 100 ns units.
    scope (exit)
    {
        if (timer !is null)
            call(system.boot.f[BootService.closeEvent], cast(ulong) timer);
    }
    for (uint ticks; ticks < 300; ++ticks)
    {
        Key key;
        // Some firmware console drivers poll hardware from WaitForKey's
        // EVT_NOTIFY_WAIT callback. CheckEvent dispatches it even when the
        // menu uses a polling countdown rather than blocking in WaitForEvent.
        if (system.input.waitEvent !is null)
            call(system.boot.f[BootService.checkEvent], cast(ulong) system.input.waitEvent);
        auto status = readFirmwareKey(system, key);
        if (status == success)
        {
            if (memoryMapVisible)
            {
                memoryMapVisible = false;
                graphicsMenu.draw();
                ticks = 0;
                continue;
            }
            if (key.unicode == '1' || key.unicode == '\r')
                return true;
            if (key.unicode == '2')
            {
                verbose = true;
                return true;
            }
            if (key.unicode == '4' || key.scan == 23)
            {
                print("Returning to UEFI firmware\n");
                return false;
            }
            if (key.unicode == '3')
            {
                auto map = menuMemoryMap[];
                ulong bytes = map.length, key_, stride;
                uint version_;
                status = call(system.boot.f[BootService.getMemoryMap],
                        cast(ulong)&bytes, cast(ulong) map.ptr,
                        cast(ulong)&key_, cast(ulong)&stride, cast(ulong)&version_);
                if (!status && stride >= Descriptor.sizeof && bytes <= map.length
                        && bytes % stride == 0)
                {
                    print("Memory descriptors: ");
                    hex(bytes / stride);
                    print("\n");
                    for (ulong offset; offset + 40 <= bytes; offset += stride)
                    {
                        auto d = cast(Descriptor*)(cast(ubyte*) map.ptr + offset);
                        hex(d.physical);
                        print(" pages=");
                        hex(d.pages);
                        print(" type=");
                        hex(d.type);
                        print("\n");
                    }
                    print("Press any key to return to the boot menu.\n");
                    if (graphicsMenu.screen.ready())
                        print("PASS UEFI GOP memory map initialized\n");
                    graphicsMenu.showMemoryMap(
                            (cast(const(ubyte)*) map.ptr)[0 .. cast(size_t) bytes], stride);
                    memoryMapVisible = true;
                }
                else
                    print("Map exceeds menu buffer; final map uses larger allocation.\n");
                ticks = 0;
            }
        }
        // Pause automatic boot while the user is reading the memory map.
        if (memoryMapVisible)
            ticks = 0;
        if (timerStatus == success && system.input.waitEvent !is null)
        {
            void*[2] events = [system.input.waitEvent, timer];
            ulong ready;
            auto waitStatus = call(system.boot.f[BootService.waitForEvent],
                    events.length, cast(ulong) events.ptr, cast(ulong)&ready);
            if (waitStatus != success)
                return false;
        }
        else
            call(system.boot.f[BootService.stall], 10000);
    }
    return true;
}

extern (C) ulong efi_main(void* handle, SystemTable* table)
{
    imageHandle = handle;
    system = table;
    if (table is null || table.boot is null)
        return invalidParameter;
    verbose = false;
    call(system.boot.f[BootService.setWatchdogTimer], 0, 0, 0, 0); // Disable watchdog.
    if (!menu())
        return success;
    LoadedImage* loaded;
    auto lg = loadedImageGuid;
    auto status = call(system.boot.f[BootService.handleProtocol],
            cast(ulong) handle, cast(ulong)&lg, cast(ulong)&loaded);
    if (status)
        return fail("LoadedImage protocol", status);
    FileSystem* fs;
    auto fg = fileSystemGuid;
    status = call(system.boot.f[BootService.handleProtocol], cast(ulong) loaded.device, cast(ulong)&fg, cast(ulong)&fs);
    if (status)
        return fail("SimpleFileSystem protocol", status);
    File* root;
    status = call(fs.openVolume, cast(ulong) fs, cast(ulong)&root);
    if (status)
        return fail("OpenVolume", status);
    scope (exit)
        if (root !is null)
            call(root.close, cast(ulong) root);
    ubyte[] kernel;
    status = readFile(root, "\\kernel.elf"w.ptr, kernel);
    if (status)
        return fail("Read kernel.elf", status);
    scope (exit)
        freePages(cast(ulong) kernel.ptr, (kernel.length + 4095) / 4096);
    ElfPlan plan;
    if (inspectElf(kernel, plan) != Result.ok)
        return fail("Invalid/unsupported kernel ELF", invalidParameter);
    ulong kernelBase = plan.base;
    // Preserve the requested address: AllocateAddress must never silently relocate ELF.
    ulong kernelPages = (plan.end - plan.base) / 4096;
    status = call(system.boot.f[BootService.allocatePages], 2, MemoryKind.loaderCode, kernelPages, cast(ulong)&kernelBase);
    if (status)
        return fail("Allocate kernel physical address", status);
    scope (exit)
        freePages(kernelBase, kernelPages);
    if (kernelBase != plan.base)
        return fail("Allocate kernel physical address", invalidParameter);
    (cast(ubyte*) kernelBase)[0 .. cast(size_t)(plan.end - plan.base)] = 0;
    foreach (ref p; plan.segments[0 .. plan.count])
        (cast(ubyte*) p.physical)[0 .. cast(size_t) p.fileSize] = kernel[cast(
                size_t) p.offset .. cast(size_t)(p.offset + p.fileSize)];
    freePages(cast(ulong) kernel.ptr, (kernel.length + 4095) / 4096);
    kernel = null;
    ulong arena;
    status = pages(256, arena); // 1 MiB: BootInfo, final map, normalized map, private kernel stack.
    if (status)
        return fail("Allocate handoff arena", status);
    scope (exit)
        freePages(arena, 256);
    (cast(ubyte*) arena)[0 .. 1024 * 1024] = 0;
    auto info = cast(BootInfo*) arena;
    info.magic = bootMagic;
    info.version_ = bootVersion;
    info.size = BootInfo.sizeof;
    info.arch = architecture;
    info.flags = verbose ? 1 : 0;
    info.kernelBase = plan.base;
    info.kernelSize = plan.end - plan.base;
    info.reservedBase = arena;
    info.reservedSize = 1024 * 1024;
    status = prepareHandoff(system.boot.f[BootService.allocatePages], info,
            system.boot.f[BootService.locateProtocol]);
    scope (exit)
        freePages(info.apTrampoline, cast(ulong)(info.apTrampoline != 0));
    if (status)
        return fail("Architecture handoff resources", status);
    info.memoryMap = arena + 256 * 1024;
    info.memoryStride = MemoryRegion.sizeof;
    for (ulong i; i < system.tableCount; ++i)
    {
        if (system.tables[i].guid == acpiGuid)
            info.acpi = cast(ulong) system.tables[i].table;
        if (system.tables[i].guid == dtbGuid)
            info.deviceTree = cast(ulong) system.tables[i].table;
    }
    graphicsMenu.handoff(info);
    ubyte[] initrd;
    status = readFile(root, "\\initrd.tar"w.ptr, initrd);
    if (status)
        return fail("Read initrd.tar", status);
    scope (exit)
        freePages(cast(ulong) initrd.ptr, (initrd.length + 4095) / 4096);
    info.initrdBase = cast(ulong) initrd.ptr;
    info.initrdSize = initrd.length;
    call(root.close, cast(ulong) root);
    root = null;
    if (verbose)
    {
        print("DIAGNOSTICS kernel entry=");
        hex(plan.entry);
        print(" framebuffer=");
        hex(info.framebuffer);
        print(" memory map buffer=");
        hex(info.memoryMap);
        print("\n");
    }
    print("ELF validated; leaving firmware.\n");
    // A failed first attempt may already have partially shut down firmware.
    // From that point use only GetMemoryMap/ExitBootServices, or halt locally.
    // In particular, do not print through ConOut or return to the EFI caller.
    bool exitAttempted;
    for (uint attempt; attempt < 8; ++attempt)
    {
        ulong bytes = 128 * 1024, key, stride;
        uint descriptorVersion;
        status = call(system.boot.f[BootService.getMemoryMap],
                cast(ulong)&bytes, arena + 4096, cast(ulong)&key,
                cast(ulong)&stride, cast(ulong)&descriptorVersion);
        if (status || stride < Descriptor.sizeof || stride % 8 || bytes > 128 * 1024 || bytes % stride || bytes == 0
                || bytes / stride > 1024)
        {
            if (exitAttempted)
                boot_halt();
            return status ? status : invalidParameter;
        }
        auto normalized = cast(MemoryRegion*) info.memoryMap;
        info.memoryCount = cast(uint)(bytes / stride);
        for (uint i; i < info.memoryCount; ++i)
        {
            auto d = cast(Descriptor*)(arena + 4096 + i * stride);
            if (d.pages > ulong.max / 4096 || d.physical > ulong.max - d.pages * 4096)
            {
                if (exitAttempted)
                    boot_halt();
                return invalidParameter;
            }
            normalized[i] = MemoryRegion(d.physical, d.pages * 4096, d.type, 0, d.attributes);
        }
        exitAttempted = true;
        status = call(system.boot.f[BootService.exitBootServices], cast(ulong) handle, key);
        if (!status)
        {
            kernel_jump(plan.entry, info, arena + 1024 * 1024);
            boot_halt(); // Kernel entry must never return into firmware.
        }
        if (status != invalidParameter)
            boot_halt();
    }
    boot_halt();
    return status;
}

ulong fail(scope const(char)[] stage, ulong status)
{
    print("BOOT ERROR: ");
    print(stage);
    print(" status=");
    hex(status);
    print("\n");
    return status;
}
