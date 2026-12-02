//go:build windows

package main

import (
	"crypto/sha256"
	"embed"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"syscall"
	"unsafe"
)

//go:embed launcher.ps1 launcher.xaml operations.ps1 artwork.png pandaria.ico
var assets embed.FS

func main() {
	if len(os.Args) == 3 && os.Args[1] == "--install-archive" {
		dir := os.Args[2]
		if err := installArchive(dir); err != nil {
			_ = os.WriteFile(filepath.Join(dir, ".pandaria-install-error"), []byte(err.Error()), 0600)
			os.Exit(1)
		}
		os.Exit(0)
	}

	base := os.Getenv("LOCALAPPDATA")
	if base == "" {
		return
	}
	folder := filepath.Join(base, "DawnForgePandaria", "Launcher")
	if err := os.MkdirAll(folder, 0700); err != nil {
		return
	}

	// A single instance owns settings, partial downloads and the update handoff.
	mutexName, _ := syscall.UTF16PtrFromString("Local\\DawnForge.Pandaria.Launcher")
	kernel := syscall.NewLazyDLL("kernel32.dll")
	handle, _, mutexErr := kernel.NewProc("CreateMutexW").Call(0, 0, uintptr(unsafe.Pointer(mutexName)))
	if handle == 0 {
		return
	}
	defer syscall.CloseHandle(syscall.Handle(handle))
	if mutexErr == syscall.ERROR_ALREADY_EXISTS {
		return
	}

	if err := launch(folder); err != nil {
		_ = os.WriteFile(filepath.Join(folder, "error.log"), []byte(err.Error()), 0600)
	}
}

func launch(folder string) error {
	entries, err := assets.ReadDir(".")
	if err != nil {
		return err
	}
	for _, entry := range entries {
		name := entry.Name()
		data, err := assets.ReadFile(name)
		if err != nil {
			return err
		}
		dest := filepath.Join(folder, name)
		old, err := os.ReadFile(dest)
		if err == nil && sha256.Sum256(old) == sha256.Sum256(data) {
			continue
		}
		if err := os.WriteFile(dest, data, 0600); err != nil {
			return err
		}
	}
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	powershell := filepath.Join(os.Getenv("SystemRoot"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
	cmd := exec.Command(powershell, "-NoProfile", "-STA", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", filepath.Join(folder, "launcher.ps1"), "-AppDirectory", folder, "-LauncherExe", exe, "-LauncherPid", strconv.Itoa(os.Getpid()))
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("%w\n%s", err, out)
	}
	_ = os.Remove(filepath.Join(folder, "error.log"))
	return nil
}
