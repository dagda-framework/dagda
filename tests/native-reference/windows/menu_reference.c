/* Native menu reference for #171 (Windows): the stock Win32 menu bar
 * that matches examples/menu-bar's host menus — File (Stamp, Locked
 * disabled, Mark), View (Flip), Edit (Trim) — with the File menu opened
 * so CI can capture what a native menu looks like on this platform.
 *
 *   cl /W3 menu_reference.c user32.lib gdi32.lib
 *   menu-reference.exe <menu-out.bmp> <bar-out.bmp>
 *
 * Prints menu metrics (bar height, menu font, the theme setting the run
 * was made under) as JSON. The whole-window capture (menu bar included)
 * and the open-popup capture are reported separately as capture_ok_bar
 * and capture_ok_menu; the exit code is non-zero if either failed.
 */
#include <windows.h>
#include <stdio.h>

static HWND g_win;
static char g_menu_path[MAX_PATH];
static int g_menu_captured;

/* The BMP writer is shared in spirit with counter_reference.c; kept
 * separate so each fixture stays one self-contained file. */
static int write_bmp(HDC dc, HBITMAP bmp, int w, int h, const char *path) {
    BITMAPINFOHEADER bi;
    ZeroMemory(&bi, sizeof(bi));
    bi.biSize = sizeof(bi);
    bi.biWidth = w;
    bi.biHeight = -h;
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
    fh.bfType = 0x4D42;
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

static int capture_window(HWND win, const char *path, int client_only) {
    RECT r;
    if (client_only) {
        GetClientRect(win, &r);
    } else {
        GetWindowRect(win, &r);
    }
    int w = r.right - r.left, h = r.bottom - r.top;
    if (w <= 0 || h <= 0) return 0;
    HDC win_dc = GetDC(win);
    HDC mem = CreateCompatibleDC(win_dc);
    HBITMAP bmp = CreateCompatibleBitmap(win_dc, w, h);
    HGDIOBJ old = SelectObject(mem, bmp);
    int ok = 0;
    if (PrintWindow(win, mem, client_only ? PW_CLIENTONLY : PW_RENDERFULLCONTENT)) {
        ok = write_bmp(mem, bmp, w, h, path);
    }
    SelectObject(mem, old);
    DeleteObject(bmp);
    DeleteDC(mem);
    ReleaseDC(win, win_dc);
    return ok;
}

static BOOL CALLBACK find_popup(HWND hwnd, LPARAM unused) {
    (void)unused;
    char cls[16];
    if (!GetClassNameA(hwnd, cls, sizeof(cls))) return TRUE;
    if (lstrcmpA(cls, "#32768") != 0 || !IsWindowVisible(hwnd)) return TRUE;
    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd, &pid);
    if (pid != GetCurrentProcessId()) return TRUE;
    g_menu_captured = capture_window(hwnd, g_menu_path, 0);
    return FALSE;
}

/* Waits for the popup menu window (bounded: ~5 s), captures it, then
 * dismisses the menu. The popup is owned by the UI thread running
 * TrackPopupMenu, so dismissal is posted to the owner window as
 * WM_CANCELMODE — calling EndMenu from this worker would target the
 * wrong thread. */
static DWORD WINAPI capture_thread(LPVOID unused) {
    (void)unused;
    for (int i = 0; i < 50 && !g_menu_captured; i++) {
        EnumWindows(find_popup, 0);
        if (!g_menu_captured) Sleep(100);
    }
    PostMessageA(g_win, WM_CANCELMODE, 0, 0);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: menu-reference.exe <menu-out.bmp> <bar-out.bmp>\n");
        return 2;
    }
    snprintf(g_menu_path, sizeof(g_menu_path), "%s", argv[1]);
    HINSTANCE inst = GetModuleHandleA(NULL);
    WNDCLASSA wc;
    ZeroMemory(&wc, sizeof(wc));
    wc.lpfnWndProc = DefWindowProcA;
    wc.hInstance = inst;
    wc.lpszClassName = "DagdaNativeMenuReference";
    wc.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1);
    RegisterClassA(&wc);

    HMENU file_menu = CreatePopupMenu();
    AppendMenuA(file_menu, MF_STRING, 101, "Stamp\tCtrl+P");
    AppendMenuA(file_menu, MF_STRING | MF_GRAYED, 102, "Locked");
    AppendMenuA(file_menu, MF_STRING, 103, "Mark\tCtrl+S");
    HMENU view_menu = CreatePopupMenu();
    AppendMenuA(view_menu, MF_STRING, 104, "Flip\tCtrl+F");
    HMENU edit_menu = CreatePopupMenu();
    AppendMenuA(edit_menu, MF_STRING, 105, "Trim");
    HMENU bar = CreateMenu();
    AppendMenuA(bar, MF_POPUP, (UINT_PTR)file_menu, "File");
    AppendMenuA(bar, MF_POPUP, (UINT_PTR)view_menu, "View");
    AppendMenuA(bar, MF_POPUP, (UINT_PTR)edit_menu, "Edit");

    RECT want = {0, 0, 360, 180};
    AdjustWindowRect(&want, WS_OVERLAPPEDWINDOW, FALSE);
    g_win = CreateWindowExA(0, wc.lpszClassName, "Menu bar", WS_OVERLAPPEDWINDOW,
                            CW_USEDEFAULT, CW_USEDEFAULT,
                            want.right - want.left, want.bottom - want.top,
                            NULL, bar, inst, NULL);
    if (!g_win) return 3;
    ShowWindow(g_win, SW_SHOW);
    UpdateWindow(g_win);

    int bar_ok = capture_window(g_win, argv[2], 0);

    /* Open the File popup under its bar item and capture the popup. */
    RECT item;
    int popup_ok = 0;
    if (GetMenuItemRect(g_win, bar, 0, &item)) {
        HANDLE thread = CreateThread(NULL, 0, capture_thread, NULL, 0, NULL);
        TrackPopupMenu(file_menu, TPM_LEFTALIGN | TPM_TOPALIGN | TPM_RETURNCMD,
                       item.left, item.bottom, 0, g_win, NULL);
        if (thread) {
            WaitForSingleObject(thread, 6000);
            CloseHandle(thread);
        }
        popup_ok = g_menu_captured;
    }

    NONCLIENTMETRICSW nc;
    nc.cbSize = sizeof(nc);
    SystemParametersInfoW(SPI_GETNONCLIENTMETRICS, sizeof(nc), &nc, 0);
    HDC screen = GetDC(NULL);
    int dpi = GetDeviceCaps(screen, LOGPIXELSY);
    ReleaseDC(NULL, screen);
    double points = nc.lfMenuFont.lfHeight != 0
                        ? (nc.lfMenuFont.lfHeight < 0 ? -nc.lfMenuFont.lfHeight
                                                      : nc.lfMenuFont.lfHeight) * 72.0 / dpi
                        : 0.0;
    char face[LF_FACESIZE];
    WideCharToMultiByte(CP_UTF8, 0, nc.lfMenuFont.lfFaceName, -1, face, sizeof(face), NULL, NULL);

    DWORD light = 1, size = sizeof(light);
    const char *scheme = "unknown";
    if (RegGetValueA(HKEY_CURRENT_USER,
                     "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                     "AppsUseLightTheme", RRF_RT_REG_DWORD, NULL, &light, &size) == ERROR_SUCCESS) {
        scheme = light ? "light" : "dark";
    }

    printf("{\n");
    printf("  \"platform\": \"windows\",\n");
    printf("  \"kind\": \"menu\",\n");
    printf("  \"appearance\": \"%s\",\n", scheme);
    printf("  \"menu_font\": {\"name\": \"%s\", \"size\": %.1f},\n", face, points);
    printf("  \"menu_bar_height\": %d,\n", GetSystemMetrics(SM_CYMENU));
    printf("  \"capture_ok_bar\": %s,\n", bar_ok ? "true" : "false");
    printf("  \"capture_ok_menu\": %s\n", popup_ok ? "true" : "false");
    printf("}\n");
    DestroyWindow(g_win);
    return (bar_ok && popup_ok) ? 0 : 3;
}
