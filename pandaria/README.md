# DawnForge Pandaria Launcher

Windows x64 launcher for DawnForge Pandaria (client 5.4.8, build 18414). The Go executable embeds the English PowerShell/WPF interface, artwork and DF icon.

- **Play / Download** launches the selected installation or starts the download.
- **Downloads** resumes an incomplete installation or verifies and repairs an existing one.
- **Home** refreshes the realm status. **Website** opens the DawnForge website.
- **Options** selects the game folder. **Updates** checks the launcher update feed immediately. The launcher also checks on startup.

Client downloads use HTTPS and resume into partial files. A verified file replaces the installed file only after its SHA-256 matches. The launcher uses its own HTTPS update manifest and accepts release binaries from this repository.

## Build and verification

Run `./pandaria/build.ps1` from Windows PowerShell with Go installed, then run `./pandaria/test.ps1` in the same shell. The GitHub workflow builds the executable and runs the same parser, download/repair and WPF smoke tests. Publish the verified build as a versioned GitHub release asset, then update the Pandaria launcher manifest to point at that asset with its SHA-256.
