# DawnForge Pandaria Launcher

Design v0.1.0 — not a released executable.

Windows client 5.4.8 build 18414. Separate app directory and update channel from Forever and Vanilla.

## Interface
Jade and gold cinematic Pandaria theme. PLAY, DOWNLOADS, UPDATES; separate AUTH/WORLD health, real human player count (never count random bots as humans), client and launcher versions, transfer speed, progress, ETA, website, Discord and changelog.

## Integration prerequisites
- HTTPS status endpoint with explicit auth/world status and human count; unavailable fields shown as unknown.
- HTTPS client manifest with relative paths, file sizes and SHA-256 hashes. Reject traversal and untrusted origins, verify downloads before replacement, resume interrupted transfers.
- Separate launcher update manifest and trusted release verification.
- Windows login and realmlist testing before release.
- Confirm client redistribution rights before public distribution.

No existing launcher or production deployment is modified.
