/* Native reference fixture for #171 (Windows): the stock Win32 version of
 * examples/counter's layout — a static label over a wide push button in a
 * 360x180 client area — created with no owner-draw and no custom font, so
 * CI can capture what "unspecified" looks like on this platform.
 *
 *   cl /W3 counter_reference.c user32.lib gdi32.lib
 *   counter-reference.exe reference.bmp metrics.json
 *
 * The button keeps its stock height (the size Windows gives a push button
 * with the default GUI font) inside the same content box Dagda's layout
 * gives it (x=16, width=328, top at y=98 in a 360x180 client area).
 * Metrics go to stdout even if the pixel capture fails; the exit code is
 * non-zero then, so CI shows the failure instead of an empty artifact.
 */
#include <windows.h>
#include <commctrl.h>
#include <stdio.h>

static int write_bmp(HDC dc, HBITMAP bmp, int w, int h, const char *path) {
    BITMAPINFOHEADER bi;
    ZeroMemory(&bi, sizeof(bi));
    bi.biSize = sizeof(bi);
    bi.biWidth = w;
    bi.biHeight = -h; /* top-down */
    bi.biPlanes = 1;
    bi.biBitCount = 24;
    bi.biCompression = BI_RGB;
    int stride = ((w * 3 + 3) / 4) * 4;
    char *bits = (char *)HeapAlloc(GetProcessHeap(), 0, (SIZE_T)stride * h);
    if (!bits) return 0;
    BITMAPINFO info;
    ZeroMemory(&info, sizeof(info));
    info.bmiHeader = bi;
    if (!GetDIBits(dc, bmp, 0, h, bits, &info, DIB_RGB_COLORS)) {
        HeapFree(GetProcessHeap(), 0, bits);
        return 0;
    }
    BITMAPFILEHEADER fh;
    fh.bfType = 0x4D42; /* BM */
    fh.bfOffBits = sizeof(fh) + sizeof(bi);
    fh.bfSize = fh.bfOffBits + stride * h;
    fh.bfReserved1 = fh.bfReserved2 = 0;
    FILE *f = fopen(path, "wb");
    if (!f) {
        HeapFree(GetProcessHeap(), 0, bits);
        return 0;
    }
    fwrite(&fh, sizeof(fh), 1, f);
    fwrite(&bi, sizeof(bi), 1, f);
    fwrite(bits, 1, (size_t)stride * h, f);
    fclose(f);
    HeapFree(GetProcessHeap(), 0, bits);
    return 1;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: counter-reference.exe <out.bmp>\n");
        return 2;
    }
    HINSTANCE inst = GetModuleHandleA(NULL);
    WNDCLASSA wc;
    ZeroMemory(&wc, sizeof(wc));
    wc.lpfnWndProc = DefWindowProcA;
    wc.hInstance = inst;
    wc.lpszClassName = "DagdaNativeReference";
    wc.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1);
    RegisterClassA(&wc);

    RECT want = {0, 0, 360, 180};
    AdjustWindowRect(&want, WS_OVERLAPPEDWINDOW, FALSE);
    HWND win = CreateWindowExA(0, wc.lpszClassName, "Counter", WS_OVERLAPPEDWINDOW,
                               CW_USEDEFAULT, CW_USEDEFAULT,
                               want.right - want.left, want.bottom - want.top,
                               NULL, NULL, inst, NULL);
    if (!win) return 3;

    HFONT gui = (HFONT)GetStockObject(DEFAULT_GUI_FONT);
    HWND label = CreateWindowExA(0, "STATIC", "0", WS_CHILD | WS_VISIBLE | SS_CENTER,
                                 16, 42, 328, 48, win, NULL, inst, NULL);
    HWND button = CreateWindowExA(0, "BUTTON", "Increment",
                                  WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON,
                                  16, 98, 328, 40, win, NULL, inst, NULL);
    SendMessageA(label, WM_SETFONT, (WPARAM)gui, TRUE);
    SendMessageA(button, WM_SETFONT, (WPARAM)gui, TRUE);

    /* Stock button height: ask the button to size itself, keep width and
     * top edge, then put it back for the capture. */
    SIZE ideal;
    int captured = 0;
    int ideal_ok = 0;
    if (SendMessageA(button, BCM_GETIDEALSIZE, 0, (LPARAM)&ideal) && ideal.cy > 0) {
        ideal_ok = 1;
        SetWindowPos(button, NULL, 16, 98, 328, ideal.cy, SWP_NOZORDER);
    }
    RECT br;
    GetWindowRect(button, &br);
    MapWindowPoints(NULL, win, (POINT *)&br, 2);

    ShowWindow(win, SW_SHOW);
    UpdateWindow(win);

    HDC win_dc = GetDC(win);
    HDC mem = CreateCompatibleDC(win_dc);
    HBITMAP bmp = CreateCompatibleBitmap(win_dc, 360, 180);
    HGDIOBJ old = SelectObject(mem, bmp);
    if (PrintWindow(win, mem, PW_CLIENTONLY | PW_RENDERFULLCONTENT)) {
        captured = write_bmp(mem, bmp, 360, 180, argv[1]);
    }
    SelectObject(mem, old);
    DeleteObject(bmp);
    DeleteDC(mem);
    ReleaseDC(win, win_dc);

    LOGFONTA lf;
    GetObjectA(gui, sizeof(lf), &lf);
    HDC screen = GetDC(NULL);
    int dpi = GetDeviceCaps(screen, LOGPIXELSY);
    ReleaseDC(NULL, screen);
    double points = lf.lfHeight < 0 ? (-lf.lfHeight) * 72.0 / dpi : 0.0;
    DWORD light = 1, size = sizeof(light);
    const char *scheme = "unknown";
    if (RegGetValueA(HKEY_CURRENT_USER,
                     "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                     "AppsUseLightTheme", RRF_RT_REG_DWORD, NULL, &light, &size) == ERROR_SUCCESS) {
        scheme = light ? "light" : "dark";
    }
    printf("{\n");
    printf("  \"platform\": \"windows\",\n");
    printf("  \"appearance\": \"%s\",\n", scheme);
    /* "height" is the captured height; ideal_size_ok says whether it
     * came from BCM_GETIDEALSIZE or is the created height (40). */
    printf("  \"button\": {\"width\": %ld, \"height\": %ld, \"ideal_size_ok\": %s, \"font_name\": \"%s\", \"font_size\": %.1f},\n",
           br.right - br.left, br.bottom - br.top, ideal_ok ? "true" : "false", lf.lfFaceName, points);
    printf("  \"capture_ok\": %s\n", captured ? "true" : "false");
    printf("}\n");
    DestroyWindow(win);
    return captured ? 0 : 3;
}
