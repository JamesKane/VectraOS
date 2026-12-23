import CEFI
import CHandoff
import CLoader
import Fmt

private var archName: StaticString {
    #if arch(x86_64)
    "amd64"
    #elseif arch(arm64)
    "arm64"
    #else
    #error("unsupported architecture")
    #endif
}

/// Loader body, declared in loader.h and called from `efi_main` (entry.c).
/// Only returns if loading fails; the firmware then moves on.
@c @implementation
func croi_loader_main(
    _ image: EFI_HANDLE?,
    _ systemTable: UnsafeMutablePointer<EFI_SYSTEM_TABLE>
) -> EFI_STATUS {
    let console = unsafe Console(systemTable.pointee.ConOut)
    console.write("croi loader (")
    console.write(archName)
    console.write(")\n")
    do {
        try unsafe athanorBoot(image: image, systemTable: systemTable, console: console)
    } catch {
        error.report(to: console)
    }
    return EFI_LOAD_ERROR
}

/// The GOP's current mode as a croi framebuffer; format CROI_PIXEL_NONE if
/// there's no GOP or it has no linear framebuffer (Blt only).
@unsafe func findFramebuffer(_ boot: BootServices) -> croi_framebuffer_t {
    var framebuffer = croi_framebuffer_t()
    guard let gop = try? unsafe boot.locateProtocol(.graphicsOutput, as: EFI_GRAPHICS_OUTPUT_PROTOCOL.self),
          let mode = unsafe gop.pointee.Mode, let info = unsafe mode.pointee.Info
    else { return framebuffer }
    let format: UInt32 = switch unsafe info.pointee.PixelFormat {
    case PixelRedGreenBlueReserved8BitPerColor: CROI_PIXEL_RGBX8888
    case PixelBlueGreenRedReserved8BitPerColor: CROI_PIXEL_BGRX8888
    case PixelBitMask: CROI_PIXEL_BITMASK
    default: CROI_PIXEL_NONE
    }
    guard format != CROI_PIXEL_NONE, unsafe mode.pointee.FrameBufferBase != 0 else { return framebuffer }
    unsafe framebuffer.base = mode.pointee.FrameBufferBase
    unsafe framebuffer.size = UInt64(mode.pointee.FrameBufferSize)
    unsafe framebuffer.width = info.pointee.HorizontalResolution
    unsafe framebuffer.height = info.pointee.VerticalResolution
    unsafe framebuffer.stride = info.pointee.PixelsPerScanLine
    framebuffer.format = format
    let masks = unsafe info.pointee.PixelInformation
    framebuffer.red_mask = masks.RedMask
    framebuffer.green_mask = masks.GreenMask
    framebuffer.blue_mask = masks.BlueMask
    framebuffer.reserved_mask = masks.ReservedMask
    return framebuffer
}
