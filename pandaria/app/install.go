package main

import (
	"fmt"
	"os"
	"path/filepath"
	"syscall"
	"unsafe"
)

func installArchive(dir string) error {
	if err := os.MkdirAll(dir, 0755); err != nil {
		return err
	}

	path, err := syscall.UTF16PtrFromString(dir)
	if err != nil {
		return err
	}

	var free uint64

	proc := syscall.NewLazyDLL("kernel32.dll").
		NewProc("GetDiskFreeSpaceExW")

	result, _, callErr := proc.Call(
		uintptr(unsafe.Pointer(path)),
		uintptr(unsafe.Pointer(&free)),
		0, 0,
	)

	if result == 0 {
		return callErr
	}

	archive := filepath.Join(dir, ".pandaria-client.zip")

	var required uint64 = 50 * 1024 * 1024 * 1024

	if st, err := os.Stat(archive); err == nil &&
		st.Size() == 23963441085 {
		required = 25 * 1024 * 1024 * 1024
	} else {
		parts, _ := filepath.Glob(filepath.Join(dir, ".pandaria-*.part?"))
		for _, part := range parts {
			if st, err := os.Stat(part); err == nil {
				size := uint64(st.Size())
				if required > size+25*1024*1024*1024 {
					required -= size
				}
			}
		}
	}

	if free < required {
		return fmt.Errorf("Not enough disk space. Required: %.1f GiB", float64(required)/(1<<30))
	}

	if err := downloadArchive(dir); err != nil {
		return err
	}

	if err := extractArchive(dir); err != nil {
		return err
	}

	if err := os.Remove(archive); err != nil {
		return err
	}

	return nil
}
