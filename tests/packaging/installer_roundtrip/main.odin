package main

import "core:fmt"
import "core:os"
import "dagda:dagda/installer"

// Cross-language round-trip verifier invoked by tests/packaging/test_dagda_package.py:
// reads a setup.exe produced by Python's windows.build_archive + assemble_setup_exe,
// verifies the footer, SHA-256, manifest, and every archive entry.

main :: proc() {
	if len(os.args) != 2 {
		fmt.eprintln("usage: installer_roundtrip <setup.exe>")
		os.exit(2)
	}
	path := os.args[1]
	f, ferr := os.open(path)
	if ferr != nil {
		fmt.eprintln("open failed:", ferr)
		os.exit(1)
	}
	defer os.close(f)

	ft, perr := installer.find_footer_in_file(f)
	if perr != .None {
		fmt.eprintln("footer error:", perr)
		os.exit(1)
	}
	if herr := installer.verify_archive_hash(f, ft); herr != .None {
		fmt.eprintln("hash error:", herr)
		os.exit(1)
	}

	m, _, ierr := installer.inspect_payload(path)
	if ierr != .None {
		fmt.eprintln("inspect_payload error:", ierr)
		os.exit(1)
	}
	defer installer.install_manifest_destroy(&m)

	ar: installer.Archive_Reader
	if aerr := installer.archive_reader_init_file(&ar, f, ft.archive_offset, ft.archive_length); aerr != .None {
		fmt.eprintln("archive_reader_init_file error:", aerr)
		os.exit(1)
	}
	defer installer.archive_reader_destroy(&ar)

	count := 0
	for {
		e, more, nerr := installer.archive_next(&ar)
		if nerr != .None {
			fmt.eprintln("archive_next error:", nerr)
			os.exit(1)
		}
		if !more {
			break
		}
		data, rerr := installer.archive_read_all(&ar)
		if rerr != .None {
			fmt.eprintln("archive_read_all error:", rerr)
			os.exit(1)
		}
		fmt.printf("ENTRY kind=%d path=%s size=%d\n", int(e.kind), e.path, len(data))
		delete(data)
		delete(e.path)
		count += 1
	}
	for d in m.document_types {
		for ext in d.extensions {
			fmt.printf("DOC ext=%s mime=%s open_with_only=%v\n", ext, d.mime, d.open_with_only)
		}
	}
	fmt.printf("OK id=%s version=%s signed=%v entries=%d\n", m.id, m.version, ft.signed_pe, count)
}
