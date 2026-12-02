package main

import (
	"archive/zip"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

func extractArchive(dir string) error {
	archive := filepath.Join(dir, ".pandaria-client.zip")

	reader, err := zip.OpenReader(archive)
	if err != nil {
		return err
	}
	defer reader.Close()

	root, err := filepath.Abs(dir)
	if err != nil {
		return err
	}

	seen := make(map[string]bool)

	progress := &phaseProgress{dir: dir, phase: "Extracting client"}
	for _, entry := range reader.File {
		if !entry.FileInfo().IsDir() {
			progress.total += int64(entry.UncompressedSize64)
			progress.fileTotal++
		}
	}
	progress.publish()

	for _, entry := range reader.File {
		name := strings.ReplaceAll(entry.Name, "\\", "/")
		clean := strings.TrimSuffix(name, "/")

		if clean == "" || strings.HasPrefix(clean, "/") {
			return fmt.Errorf("unsafe ZIP path: %s", name)
		}

		for _, segment := range strings.Split(clean, "/") {
			if segment == "" || segment == "." || segment == ".." ||
				strings.ContainsAny(segment, `<>:"|?*`) ||
				strings.HasSuffix(segment, ".") ||
				strings.HasSuffix(segment, " ") {
				return fmt.Errorf("unsafe ZIP path: %s", name)
			}
		}

		target := filepath.Join(root, filepath.FromSlash(clean))
		rel, err := filepath.Rel(root, target)

		if err != nil || rel == ".." ||
			strings.HasPrefix(rel, ".."+string(os.PathSeparator)) {
			return fmt.Errorf("unsafe extraction path: %s", name)
		}

		if err := checkExtractPath(target); err != nil {
			return err
		}

		key := strings.ToLower(clean)
		if seen[key] {
			return fmt.Errorf("duplicate ZIP path: %s", name)
		}
		seen[key] = true

		if entry.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("ZIP symlink rejected: %s", name)
		}

		if entry.FileInfo().IsDir() {
			if err := os.MkdirAll(target, 0755); err != nil {
				return err
			}
			continue
		}

		if !entry.Mode().IsRegular() {
			return fmt.Errorf("unsupported ZIP entry: %s", name)
		}

		if strings.HasPrefix(key, "wtf/") ||
			key == "data/enus/realmlist.wtf" {
			if _, err := os.Stat(target); err == nil {
				progress.done += int64(entry.UncompressedSize64)
				progress.files++
				continue
			}
		}

		if err := os.MkdirAll(filepath.Dir(target), 0755); err != nil {
			return err
		}

		input, err := entry.Open()
		if err != nil {
			return err
		}

		temp := target + ".dfextract"
		if err := checkExtractPath(temp); err != nil {
			input.Close()
			return err
		}

		output, err := os.Create(temp)
		if err != nil {
			input.Close()
			return err
		}

		n, copyErr := io.Copy(io.MultiWriter(output, progress), input)
		closeErr := output.Close()
		input.Close()

		if copyErr != nil || closeErr != nil ||
			uint64(n) != entry.UncompressedSize64 {
			os.Remove(temp)
			return fmt.Errorf("extraction failed: %s", name)
		}

		if err := os.Rename(temp, target); err != nil {
			return err
		}
		progress.files++
	}

	return nil
}

func checkExtractPath(path string) error {
	for {
		ptr, err := syscall.UTF16PtrFromString(path)
		if err != nil {
			return err
		}

		attr, err := syscall.GetFileAttributes(ptr)
		if err == nil {
			if attr&0x400 != 0 {
				return fmt.Errorf("Windows reparse point rejected: %s", path)
			}
		} else if !os.IsNotExist(err) {
			return err
		}

		parent := filepath.Dir(path)
		if parent == path {
			break
		}
		path = parent
	}
	return nil
}
