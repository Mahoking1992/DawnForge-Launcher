package main

import (
	"fmt"
	"os"
	"path/filepath"
	"time"
)

type phaseProgress struct {
	dir, phase       string
	done, total      int64
	files, fileTotal int
	last             time.Time
}

func (p *phaseProgress) publish() {
	_ = os.WriteFile(filepath.Join(p.dir, ".pandaria-phase"),
		[]byte(fmt.Sprintf("%s|%d|%d|%d|%d",
			p.phase, p.done, p.total, p.files, p.fileTotal)), 0600)
	p.last = time.Now()
}

func (p *phaseProgress) Write(b []byte) (int, error) {
	p.done += int64(len(b))
	if time.Since(p.last) >= time.Second {
		p.publish()
	}
	return len(b), nil
}
