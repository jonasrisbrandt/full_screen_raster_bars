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

## Bitmap asset pipeline (PNG/JPG -> Amiga planar)

Tool: `tools/img2amiga.py`

Install dependency:

```powershell
python -m pip install Pillow
```

Basic conversion (default 320x256, 4 bpl, fit+pad, dither, reserve index 0):

```powershell
python tools/img2amiga.py .\assets\logo.png --outdir build\assets --name logo
```

5 bitplanes, dithering off:

```powershell
python tools/img2amiga.py .\assets\pic.jpg --bitplanes 5 --dither off --outdir build\assets --name pic
```

Generated files (`--name logo`, `--layout both`):

- `build/assets/logo_pal.asm`
- `build/assets/logo_bpl0.bin` ... `build/assets/logo_bplN.bin`
- `build/assets/logo_planar.bin`
- `build/assets/logo_meta.txt`

Main options:

- `--width`, `--height`
- `--bitplanes 4|5`
- `--scale fit-pad|stretch|crop`
- `--dither on|off`
- `--reserve-color0 on|off`
- `--layout planes|combined|both`
- `--preview-png on|off`

Notes for rasterbars overlay:

- With `--reserve-color0 on` (default), transparent/padded pixels are forced to index `0`.
- If your copper writes `COLOR00` per line, index `0` areas show rasterbars/background.
- For PNG input, only alpha-transparent pixels are mapped to index `0` (opaque dark colors are not auto-remapped to `0`).
- For PNG input, semi-transparent pixels are baked to real RGB colors before quantization, so soft shadow/glow stays visible.

Minimal asm import example (4 bpl):

```asm
        include "build/assets/logo_pal.asm"

        section chip,data_c
logo_bpl0:      incbin "build/assets/logo_bpl0.bin"
logo_bpl1:      incbin "build/assets/logo_bpl1.bin"
logo_bpl2:      incbin "build/assets/logo_bpl2.bin"
logo_bpl3:      incbin "build/assets/logo_bpl3.bin"
```

Use your init code to:

1. Point `BPL1PT..BPL4PT` to `logo_bpl0..logo_bpl3`.
2. Load `logo_palette` into `COLOR01..` and keep `COLOR00` for bars.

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
