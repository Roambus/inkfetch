"""截取运行中的 InkFetch 窗口。

为什么不用无头浏览器那套：这是 Flutter 桌面应用，只能屏幕抓取。
PrintWindow 对 GPU 合成的内容经常返回黑图，所以用 CopyFromScreen。

用法：
    python tool/shot_app.py [输出文件名]
"""

from __future__ import annotations

import ctypes
import ctypes.wintypes as wt
import sys
import time
from pathlib import Path

from PIL import ImageGrab

u32 = ctypes.windll.user32


class RECT(ctypes.Structure):
    _fields_ = [("L", ctypes.c_long), ("T", ctypes.c_long),
                ("R", ctypes.c_long), ("B", ctypes.c_long)]


class POINT(ctypes.Structure):
    _fields_ = [("X", ctypes.c_long), ("Y", ctypes.c_long)]


def find_inkfetch() -> tuple[int, str]:
    """找墨取的窗口。返回 (句柄, 标题)。"""
    found: list[tuple[int, str]] = []

    @ctypes.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM)
    def cb(hwnd, _):
        if not u32.IsWindowVisible(hwnd):
            return True
        n = u32.GetWindowTextLengthW(hwnd)
        if n <= 0:
            return True
        buf = ctypes.create_unicode_buffer(n + 1)
        u32.GetWindowTextW(hwnd, buf, n + 1)
        if "墨取" in buf.value:
            found.append((hwnd, buf.value))
        return True

    u32.EnumWindows(cb, 0)
    return found[0] if found else (0, "")


def main() -> int:
    out_name = sys.argv[1] if len(sys.argv) > 1 else "_app.png"
    root = Path(__file__).resolve().parent.parent
    hwnd, title = find_inkfetch()
    if not hwnd:
        print("找不到墨取窗口，先启动应用", file=sys.stderr)
        return 1

    u32.ShowWindow(hwnd, 9)          # SW_RESTORE
    u32.SetForegroundWindow(hwnd)
    time.sleep(1.8)

    rect = RECT()
    u32.GetClientRect(hwnd, ctypes.byref(rect))
    pt = POINT()
    u32.ClientToScreen(hwnd, ctypes.byref(pt))
    w = rect.R - rect.L
    h = rect.B - rect.T

    # 优先用 PrintWindow：它直接渲染窗口内容，不受其它窗口遮挡。
    # 但 Chrome/Edge 这类 GPU 合成的窗口会返回黑图，所以拿不到有效内容时
    # 退回屏幕抓取（那要求窗口在最前面）。
    from PIL import Image
    import io

    gdi32 = ctypes.windll.gdi32
    user32 = ctypes.windll.user32
    hdc_screen = user32.GetDC(0)
    hdc_mem = gdi32.CreateCompatibleDC(hdc_screen)
    hbmp = gdi32.CreateCompatibleBitmap(hdc_screen, w, h)
    gdi32.SelectObject(hdc_mem, hbmp)

    ok = user32.PrintWindow(hwnd, hdc_mem, 2)  # PW_RENDERFULLCONTENT

    class BITMAPINFOHEADER(ctypes.Structure):
        _fields_ = [
            ("biSize", ctypes.c_uint32), ("biWidth", ctypes.c_int32),
            ("biHeight", ctypes.c_int32), ("biPlanes", ctypes.c_uint16),
            ("biBitCount", ctypes.c_uint16), ("biCompression", ctypes.c_uint32),
            ("biSizeImage", ctypes.c_uint32),
            ("biXPelsPerMeter", ctypes.c_int32),
            ("biYPelsPerMeter", ctypes.c_int32),
            ("biClrUsed", ctypes.c_uint32),
            ("biClrImportant", ctypes.c_uint32),
        ]

    bi = BITMAPINFOHEADER()
    bi.biSize = ctypes.sizeof(BITMAPINFOHEADER)
    bi.biWidth = w
    bi.biHeight = -h            # 负数 = 自上而下
    bi.biPlanes = 1
    bi.biBitCount = 32
    bi.biCompression = 0

    buf = ctypes.create_string_buffer(w * h * 4)
    gdi32.GetDIBits(hdc_mem, hbmp, 0, h, buf, ctypes.byref(bi), 0)
    gdi32.DeleteObject(hbmp)
    gdi32.DeleteDC(hdc_mem)
    user32.ReleaseDC(0, hdc_screen)

    img = Image.frombuffer("RGBA", (w, h), buf, "raw", "BGRA", 0, 1).convert("RGB")

    # 判断 PrintWindow 是否真的画出了东西（全黑/全白都算失败）
    extrema = img.convert("L").getextrema()
    if not ok or extrema[1] - extrema[0] < 8:
        img = ImageGrab.grab(bbox=(pt.X, pt.Y, pt.X + w, pt.Y + h))
        how = "屏幕抓取（PrintWindow 无内容）"
    else:
        how = "PrintWindow"

    out = root / out_name
    img.save(out)
    print(f"{out.name}  {w}x{h}  via {how}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
