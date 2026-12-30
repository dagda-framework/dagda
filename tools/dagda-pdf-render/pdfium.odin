// Dynamic PDFium loader and C ABI bindings for dagda-pdf-render (#521).
//
// PDFium is loaded exclusively at runtime from the helper's own executable
// directory (libpdfium.so on Linux, libpdfium.dylib on macOS, pdfium.dll on
// Windows) via core:dynlib, so compiling dagda-pdf-render has zero link-time
// dependency on PDFium on any platform.
package main

import "core:c"
import "core:dynlib"
import "core:os"

when ODIN_OS == .Windows {
	PDFIUM_LIB_NAME :: "pdfium.dll"
} else when ODIN_OS == .Darwin {
	PDFIUM_LIB_NAME :: "libpdfium.dylib"
} else {
	PDFIUM_LIB_NAME :: "libpdfium.so"
}

FPDF_DOCUMENT :: distinct rawptr
FPDF_PAGE     :: distinct rawptr
FPDF_BITMAP   :: distinct rawptr
FPDF_BOOL     :: c.int
FPDF_DWORD    :: c.ulong

FS_SIZEF :: struct {
	width:  c.float,
	height: c.float,
}

FPDF_LIBRARY_CONFIG :: struct {
	version:              c.int,
	m_pUserFontPaths:     ^cstring,
	m_pIsolate:           rawptr,
	m_v8EmbedderSlot:     c.uint,
	m_pPlatform:          rawptr,
	m_RendererType:       c.int,
	m_FontLibraryType:    c.int,
	m_BrotliEnabled:      FPDF_BOOL,
	m_IsolatePerDocument: FPDF_BOOL,
}

FPDF_GetBlock_Proc :: #type proc "c" (
	param:    rawptr,
	position: c.ulong,
	pBuf:     [^]u8,
	size:     c.ulong,
) -> c.int

FPDF_FILEACCESS :: struct {
	m_FileLen:  c.ulong,
	m_GetBlock: FPDF_GetBlock_Proc,
	m_Param:    rawptr,
}

// PDFium error codes from include/fpdfview.h.
FPDF_ERR_SUCCESS  :: c.ulong(0)
FPDF_ERR_UNKNOWN  :: c.ulong(1)
FPDF_ERR_FILE     :: c.ulong(2)
FPDF_ERR_FORMAT   :: c.ulong(3)
FPDF_ERR_PASSWORD :: c.ulong(4)
FPDF_ERR_SECURITY :: c.ulong(5)
FPDF_ERR_PAGE     :: c.ulong(6)

// PDFium DIB formats and rendering flags from include/fpdfview.h.
FPDFBitmap_BGRA         :: c.int(4)
FPDF_ANNOT              :: c.int(0x01)
FPDF_REVERSE_BYTE_ORDER :: c.int(0x10)

Pdfium_API :: struct {
	lib: dynlib.Library,

	FPDF_InitLibraryWithConfig: proc "c" (config: ^FPDF_LIBRARY_CONFIG),
	FPDF_DestroyLibrary:        proc "c" (),
	FPDF_LoadDocument:          proc "c" (file_path: cstring, password: cstring) -> FPDF_DOCUMENT,
	FPDF_LoadCustomDocument:    proc "c" (pFileAccess: ^FPDF_FILEACCESS, password: cstring) -> FPDF_DOCUMENT,
	FPDF_GetLastError:          proc "c" () -> c.ulong,
	FPDF_CloseDocument:         proc "c" (document: FPDF_DOCUMENT),
	FPDF_GetPageCount:          proc "c" (document: FPDF_DOCUMENT) -> c.int,
	FPDF_GetPageSizeByIndexF:   proc "c" (document: FPDF_DOCUMENT, page_index: c.int, size: ^FS_SIZEF) -> FPDF_BOOL,
	FPDF_LoadPage:              proc "c" (document: FPDF_DOCUMENT, page_index: c.int) -> FPDF_PAGE,
	FPDF_ClosePage:             proc "c" (page: FPDF_PAGE),
	FPDFBitmap_CreateEx:        proc "c" (width: c.int, height: c.int, format: c.int, first_scan: rawptr, stride: c.int) -> FPDF_BITMAP,
	FPDFBitmap_FillRect:        proc "c" (bitmap: FPDF_BITMAP, left: c.int, top: c.int, width: c.int, height: c.int, color: FPDF_DWORD) -> FPDF_BOOL,
	FPDFBitmap_GetBuffer:       proc "c" (bitmap: FPDF_BITMAP) -> rawptr,
	FPDFBitmap_GetStride:       proc "c" (bitmap: FPDF_BITMAP) -> c.int,
	FPDFBitmap_Destroy:         proc "c" (bitmap: FPDF_BITMAP),
	FPDF_RenderPageBitmap:      proc "c" (bitmap: FPDF_BITMAP, page: FPDF_PAGE, start_x: c.int, start_y: c.int, size_x: c.int, size_y: c.int, rotate: c.int, flags: c.int),
}

// pdfium_lib_path_for_dir constructs the absolute path to the pinned PDFium
// shared library sitting next to the helper executable.
pdfium_lib_path_for_dir :: proc(exe_dir: string, allocator := context.allocator) -> (path: string, ok: bool) {
	if len(exe_dir) == 0 {
		return "", false
	}
	joined, err := os.join_path({exe_dir, PDFIUM_LIB_NAME}, allocator)
	if err != nil {
		return "", false
	}
	return joined, true
}

@(private = "file")
load_symbol :: proc(lib: dynlib.Library, name: string, dst: ^$T) -> bool {
	ptr, found := dynlib.symbol_address(lib, name)
	if !found || ptr == nil {
		return false
	}
	dst^ = cast(T)ptr
	return true
}

// pdfium_load_from_path dynamically loads PDFium from an explicit path and
// resolves all required C ABI symbols.
pdfium_load_from_path :: proc(lib_path: string) -> (api: Pdfium_API, err_msg: string, ok: bool) {
	lib, loaded := dynlib.load_library(lib_path)
	if !loaded {
		return {}, dynlib.last_error(), false
	}
	api.lib = lib

	ok = load_symbol(lib, "FPDF_InitLibraryWithConfig", &api.FPDF_InitLibraryWithConfig) &&
		load_symbol(lib, "FPDF_DestroyLibrary", &api.FPDF_DestroyLibrary) &&
		load_symbol(lib, "FPDF_LoadDocument", &api.FPDF_LoadDocument) &&
		load_symbol(lib, "FPDF_LoadCustomDocument", &api.FPDF_LoadCustomDocument) &&
		load_symbol(lib, "FPDF_GetLastError", &api.FPDF_GetLastError) &&
		load_symbol(lib, "FPDF_CloseDocument", &api.FPDF_CloseDocument) &&
		load_symbol(lib, "FPDF_GetPageCount", &api.FPDF_GetPageCount) &&
		load_symbol(lib, "FPDF_GetPageSizeByIndexF", &api.FPDF_GetPageSizeByIndexF) &&
		load_symbol(lib, "FPDF_LoadPage", &api.FPDF_LoadPage) &&
		load_symbol(lib, "FPDF_ClosePage", &api.FPDF_ClosePage) &&
		load_symbol(lib, "FPDFBitmap_CreateEx", &api.FPDFBitmap_CreateEx) &&
		load_symbol(lib, "FPDFBitmap_FillRect", &api.FPDFBitmap_FillRect) &&
		load_symbol(lib, "FPDFBitmap_GetBuffer", &api.FPDFBitmap_GetBuffer) &&
		load_symbol(lib, "FPDFBitmap_GetStride", &api.FPDFBitmap_GetStride) &&
		load_symbol(lib, "FPDFBitmap_Destroy", &api.FPDFBitmap_Destroy) &&
		load_symbol(lib, "FPDF_RenderPageBitmap", &api.FPDF_RenderPageBitmap)
	if !ok {
		dynlib.unload_library(lib)
		return {}, "missing required PDFium symbol", false
	}
	return api, "", true
}

// pdfium_load_from_exe_dir resolves the helper executable's directory and
// loads PDFium from that directory only.
pdfium_load_from_exe_dir :: proc(allocator := context.allocator) -> (api: Pdfium_API, lib_path: string, err_msg: string, ok: bool) {
	exe_path, perr := os.get_executable_path(allocator)
	if perr != nil {
		return {}, "", "could not resolve executable path", false
	}
	defer delete(exe_path, allocator)

	exe_dir, _ := os.split_path(exe_path)
	resolved, jok := pdfium_lib_path_for_dir(exe_dir, allocator)
	if !jok {
		return {}, "", "could not build PDFium library path", false
	}
	api, err_msg, ok = pdfium_load_from_path(resolved)
	if !ok {
		return {}, resolved, err_msg, false
	}
	return api, resolved, "", true
}

pdfium_unload :: proc(api: ^Pdfium_API) {
	if api == nil || api.lib == nil {
		return
	}
	dynlib.unload_library(api.lib)
	api^ = {}
}
