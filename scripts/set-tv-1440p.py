#!/usr/bin/env python3
"""Atomically configure the external TV as Main Display with MacBook mirroring enabled.

Usage:
  scripts/set-tv-1440p.py                 # TV = Main, 2560x1440@120Hz (fallback 60Hz), MacBook mirrors TV
  scripts/set-tv-1440p.py 1920 1080 60 hidpi  # Revert TV to 4K HiDPI (1920x1080 logical @ 60Hz), mirrored
"""
import ctypes
import sys
import time


def main():
    w_req = int(sys.argv[1]) if len(sys.argv) > 1 else 2560
    h_req = int(sys.argv[2]) if len(sys.argv) > 2 else 1440
    hz_list = [int(sys.argv[3])] if len(sys.argv) > 3 else [120, 60]
    hi_req = (sys.argv[4] == "hidpi") if len(sys.argv) > 4 else False

    cg = ctypes.cdll.LoadLibrary("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    cf = ctypes.cdll.LoadLibrary("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")

    cg.CGGetOnlineDisplayList.argtypes = [ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(ctypes.c_uint32)]
    cg.CGDisplayIsBuiltin.argtypes = [ctypes.c_uint32]; cg.CGDisplayIsBuiltin.restype = ctypes.c_uint32
    cg.CGDisplayMirrorsDisplay.argtypes = [ctypes.c_uint32]; cg.CGDisplayMirrorsDisplay.restype = ctypes.c_uint32
    cg.CGMainDisplayID.restype = ctypes.c_uint32

    cg.CGDisplayCopyAllDisplayModes.argtypes = [ctypes.c_uint32, ctypes.c_void_p]; cg.CGDisplayCopyAllDisplayModes.restype = ctypes.c_void_p
    cg.CGDisplayCopyDisplayMode.argtypes = [ctypes.c_uint32]; cg.CGDisplayCopyDisplayMode.restype = ctypes.c_void_p
    cg.CGDisplayModeGetWidth.argtypes = [ctypes.c_void_p]; cg.CGDisplayModeGetWidth.restype = ctypes.c_size_t
    cg.CGDisplayModeGetHeight.argtypes = [ctypes.c_void_p]; cg.CGDisplayModeGetHeight.restype = ctypes.c_size_t
    cg.CGDisplayModeGetPixelWidth.argtypes = [ctypes.c_void_p]; cg.CGDisplayModeGetPixelWidth.restype = ctypes.c_size_t
    cg.CGDisplayModeGetPixelHeight.argtypes = [ctypes.c_void_p]; cg.CGDisplayModeGetPixelHeight.restype = ctypes.c_size_t
    cg.CGDisplayModeGetRefreshRate.argtypes = [ctypes.c_void_p]; cg.CGDisplayModeGetRefreshRate.restype = ctypes.c_double

    cg.CGBeginDisplayConfiguration.argtypes = [ctypes.POINTER(ctypes.c_void_p)]; cg.CGBeginDisplayConfiguration.restype = ctypes.c_int32
    cg.CGConfigureDisplayMirrorOfDisplay.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32]; cg.CGConfigureDisplayMirrorOfDisplay.restype = ctypes.c_int32
    cg.CGConfigureDisplayWithDisplayMode.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_void_p, ctypes.c_void_p]; cg.CGConfigureDisplayWithDisplayMode.restype = ctypes.c_int32
    cg.CGConfigureDisplayOrigin.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int32, ctypes.c_int32]; cg.CGConfigureDisplayOrigin.restype = ctypes.c_int32
    cg.CGCompleteDisplayConfiguration.argtypes = [ctypes.c_void_p, ctypes.c_uint32]; cg.CGCompleteDisplayConfiguration.restype = ctypes.c_int32

    cf.CFArrayGetCount.argtypes = [ctypes.c_void_p]; cf.CFArrayGetCount.restype = ctypes.c_long
    cf.CFArrayGetValueAtIndex.argtypes = [ctypes.c_void_p, ctypes.c_long]; cf.CFArrayGetValueAtIndex.restype = ctypes.c_void_p
    cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]; cf.CFStringCreateWithCString.restype = ctypes.c_void_p
    cf.CFDictionaryCreate.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_void_p), ctypes.c_long, ctypes.c_void_p, ctypes.c_void_p]; cf.CFDictionaryCreate.restype = ctypes.c_void_p

    arr = (ctypes.c_uint32 * 8)()
    cnt = ctypes.c_uint32(0)
    cg.CGGetOnlineDisplayList(8, arr, ctypes.byref(cnt))
    builtins = [arr[i] for i in range(cnt.value) if cg.CGDisplayIsBuiltin(arr[i])]
    externals = [arr[i] for i in range(cnt.value) if not cg.CGDisplayIsBuiltin(arr[i])]
    if not externals:
        sys.exit("No external TV/display detected.")
    tv = externals[0]
    builtin = builtins[0] if builtins else None

    k = cf.CFStringCreateWithCString(None, b"kCGDisplayShowDuplicateLowResolutionModes", 0x08000100)
    kCFBooleanTrue = ctypes.c_void_p.in_dll(cf, "kCFBooleanTrue")
    kKeyCB = ctypes.c_void_p.in_dll(cf, "kCFTypeDictionaryKeyCallBacks")
    kValCB = ctypes.c_void_p.in_dll(cf, "kCFTypeDictionaryValueCallBacks")
    opts = cf.CFDictionaryCreate(None, (ctypes.c_void_p * 1)(k), (ctypes.c_void_p * 1)(kCFBooleanTrue), 1, ctypes.byref(kKeyCB), ctypes.byref(kValCB))

    modes = cg.CGDisplayCopyAllDisplayModes(tv, opts)
    def find_mode(hz_target):
        for i in range(cf.CFArrayGetCount(modes)):
            m = cf.CFArrayGetValueAtIndex(modes, i)
            w, h = cg.CGDisplayModeGetWidth(m), cg.CGDisplayModeGetHeight(m)
            pw, ph = cg.CGDisplayModeGetPixelWidth(m), cg.CGDisplayModeGetPixelHeight(m)
            if w == w_req and h == h_req and round(cg.CGDisplayModeGetRefreshRate(m)) == hz_target and ((pw > w) == hi_req):
                return m
        return None

    kCGConfigurePermanently = 2
    for hz in hz_list:
        m = find_mode(hz)
        if not m:
            continue
        cfg = ctypes.c_void_p()
        cg.CGBeginDisplayConfiguration(ctypes.byref(cfg))
        cg.CGConfigureDisplayOrigin(cfg, tv, 0, 0)
        if builtin is not None:
            cg.CGConfigureDisplayMirrorOfDisplay(cfg, builtin, tv)
        cg.CGConfigureDisplayWithDisplayMode(cfg, tv, m, None)
        err = cg.CGCompleteDisplayConfiguration(cfg, kCGConfigurePermanently)
        time.sleep(1.5)
        cur = cg.CGDisplayCopyDisplayMode(tv)
        cw, ch = cg.CGDisplayModeGetWidth(cur), cg.CGDisplayModeGetHeight(cur)
        cpw, cph = cg.CGDisplayModeGetPixelWidth(cur), cg.CGDisplayModeGetPixelHeight(cur)
        chz = cg.CGDisplayModeGetRefreshRate(cur)
        mir = cg.CGDisplayMirrorsDisplay(builtin) if builtin is not None else 0
        print(f"main={cg.CGMainDisplayID()} tv={tv} mode={cw}x{ch} (px={cpw}x{cph}) @{chz:.1f}Hz builtin_mirrors={mir} err={err}")
        if cw == w_req and ch == h_req and (builtin is None or mir == tv):
            return
    sys.exit(f"Failed to set TV {tv} to {w_req}x{h_req}@{hz_list}Hz (hidpi={hi_req})")


if __name__ == "__main__":
    main()
