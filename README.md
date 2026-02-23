# full_screen_raster_bars

Amiga 500 (OCS, PAL) fullscreen raster bars demo in 68000 assembly.

The effect is built around:
- CPU-rendered 256-line color buffer
- Copper split (top + bottom segment)
- Double-buffered line data and copper color payload
- VBL + COPER IRQ sync for stable frame commits

## Project layout

- `src/main.s` - main demo code (render, copper packer, IRQ runtime)
- `emulator/a500-dev.uae` - WinUAE profile for cycle-exact A500 testing
- `tools/make-startup.ps1` - writes `uae/dh0/s/startup-sequence` with `DH0:demo`
- `uae/dh0/` - mounted Amiga-side hard disk content
- `build/` - local build output (ignored by git)

## Build

Example with `vasm` (mot syntax, hunk exe):

```powershell
New-Item -ItemType Directory -Force build | Out-Null
vasmm68k_mot -Fhunkexe -m68000 -o build/demo src/main.s
Copy-Item build/demo uae/dh0/demo -Force
```

## Prepare startup-sequence

```powershell
powershell -ExecutionPolicy Bypass -File tools/make-startup.ps1
```

This writes:

- `uae/dh0/s/startup-sequence` -> `DH0:demo`

## Run in WinUAE

1. Open `emulator/a500-dev.uae`.
2. Ensure a directory hard drive is mapped to `uae/dh0` as `DH0:`.
3. Boot. Startup-sequence runs `DH0:demo`.

## Notes

- Current `.gitignore` excludes:
  - `/build/`
  - `/uae/dh0/demo/`
