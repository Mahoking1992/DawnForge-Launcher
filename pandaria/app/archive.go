package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"time"
)

type ArchiveManifest struct {
	SchemaVersion int `json:"schemaVersion"`
	Build         int `json:"build"`
	Archive       struct {
		URL    string `json:"url"`
		Size   int64  `json:"size"`
		SHA256 string `json:"sha256"`
	} `json:"archive"`
}

func downloadArchive(dir string) error {
	client := &http.Client{
		Transport: &http.Transport{
			MaxIdleConns:          16,
			MaxIdleConnsPerHost:   8,
			ResponseHeaderTimeout: 30 * time.Second,
		},
	}

	resp, err := client.Get("https://77.216.169.219/client/archive.json")
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	var m ArchiveManifest
	if resp.StatusCode != 200 {
		return fmt.Errorf("manifest HTTP %d", resp.StatusCode)
	}
	if err := json.NewDecoder(resp.Body).Decode(&m); err != nil {
		return err
	}

	if m.SchemaVersion != 1 || m.Build != 18414 ||
		m.Archive.Size <= 0 || m.Archive.Size > 80<<30 ||
		m.Archive.URL != "https://77.216.169.219/downloads/DawnForge-Pandaria-5.4.8.zip" {
		return fmt.Errorf("invalid archive manifest")
	}

	hash, err := hex.DecodeString(m.Archive.SHA256)
	if err != nil || len(hash) != 32 {
		return fmt.Errorf("invalid SHA256")
	}

	existing := filepath.Join(dir, ".pandaria-client.zip")
	if st, err := os.Stat(existing); err == nil && st.Size() == m.Archive.Size {
		f, err := os.Open(existing)
		if err != nil {
			return err
		}

		h := sha256.New()

		verify := &phaseProgress{dir: dir, phase: "Verifying ZIP", total: m.Archive.Size}
		verify.publish()
		_, err = io.Copy(io.MultiWriter(h, verify), f)
		verify.publish()
		f.Close()

		if err == nil && hex.EncodeToString(h.Sum(nil)) == m.Archive.SHA256 {
			return nil
		}

		if err := os.Remove(existing); err != nil {
			return err
		}
	}

	var downloaded atomic.Int64
	progressPath := filepath.Join(dir, ".pandaria-progress")
	defer os.Remove(progressPath)

	stopProgress := make(chan struct{})
	defer close(stopProgress)

	go func() {
		ticker := time.NewTicker(time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-stopProgress:
				return
			case <-ticker.C:
				_ = os.WriteFile(progressPath,
					[]byte(fmt.Sprintf("%d", downloaded.Load())), 0600)
			}
		}
	}()

	const workers = 8
	var wg sync.WaitGroup
	errs := make(chan error, workers)
	chunk := (m.Archive.Size + workers - 1) / workers

	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			start := int64(i) * chunk
			end := start + chunk - 1
			if end >= m.Archive.Size {
				end = m.Archive.Size - 1
			}

			part := filepath.Join(dir,
				fmt.Sprintf(".pandaria-%s.part%d", m.Archive.SHA256, i))
			expected := end - start + 1

			for attempt := 0; attempt < 5; attempt++ {
				f, err := os.OpenFile(part,
					os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0600)
				if err != nil {
					errs <- err
					return
				}

				st, err := f.Stat()
				if err != nil {
					f.Close()
					errs <- err
					return
				}
				offset := st.Size()
				if attempt == 0 && offset <= expected {
					downloaded.Add(offset)
				}

				if offset == expected {
					f.Close()
					return
				}
				if offset > expected {
					f.Close()
					os.Remove(part)
					continue
				}

				req, err := http.NewRequest("GET", m.Archive.URL, nil)
				if err != nil {
					f.Close()
					errs <- err
					return
				}

				req.Header.Set("Range",
					fmt.Sprintf("bytes=%d-%d", start+offset, end))

				r, err := client.Do(req)
				if err == nil {
					want := fmt.Sprintf("bytes %d-%d/%d",
						start+offset, end, m.Archive.Size)

					if r.StatusCode == 206 &&
						r.Header.Get("Content-Range") == want {
						_, err = io.CopyN(io.MultiWriter(f, progressCounter{&downloaded}), r.Body, expected-offset)
					} else {
						err = fmt.Errorf("invalid range response")
					}
					r.Body.Close()
				}
				f.Close()
				if err == nil {
					return
				}
				time.Sleep(time.Duration(attempt+1) * time.Second)
			}
			errs <- fmt.Errorf("download part %d failed", i)
		}(i)
	}

	wg.Wait()
	close(errs)
	for err := range errs {
		if err != nil {
			return err
		}
	}

	target := filepath.Join(dir, ".pandaria-client.zip")
	out, err := os.Create(target)
	if err != nil {
		return err
	}

	h := sha256.New()

	verify := &phaseProgress{dir: dir, phase: "Merging and verifying ZIP", total: m.Archive.Size}
	verify.publish()
	writer := io.MultiWriter(out, h, verify)

	for i := 0; i < workers; i++ {
		part := filepath.Join(dir,
			fmt.Sprintf(".pandaria-%s.part%d", m.Archive.SHA256, i))
		f, err := os.Open(part)
		if err != nil {
			out.Close()
			return err
		}
		_, err = io.Copy(writer, f)
		f.Close()
		if err != nil {
			out.Close()
			return err
		}
	}

	verify.publish()
	if err := out.Close(); err != nil {
		return err
	}

	if hex.EncodeToString(h.Sum(nil)) != m.Archive.SHA256 {
		os.Remove(target)
		for i := 0; i < workers; i++ {
			os.Remove(filepath.Join(dir,
				fmt.Sprintf(".pandaria-%s.part%d", m.Archive.SHA256, i)))
		}
		return fmt.Errorf("archive SHA256 mismatch")
	}

	for i := 0; i < workers; i++ {
		os.Remove(filepath.Join(dir,
			fmt.Sprintf(".pandaria-%s.part%d", m.Archive.SHA256, i)))
	}
	return nil
}

type progressCounter struct {
	total *atomic.Int64
}

func (p progressCounter) Write(b []byte) (int, error) {
	p.total.Add(int64(len(b)))
	return len(b), nil
}
