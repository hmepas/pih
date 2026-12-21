# pih

**p**ut **i**mage **h**ere. Paste clipboard images into the current working directory as PNG files (`paste-<uuid>.png`).

macOS only. Built as a single zero-dependency Swift binary using AppKit, ImageIO, Accelerate, and zlib.

## Requirements

- macOS with Xcode Command Line Tools (`swiftc`)

## Build and install

```sh
make
make install
```

By default `make install` installs to `~/bin/pih`. Make sure `~/bin` is in your `PATH`, or pass a different prefix:

```sh
make install PREFIX=/usr/local
```

## Usage

Run `pih` in any directory:

```sh
$ pih
Ctrl-V: save clipboard image  Ctrl-C: exit
paste-3f9c2a1b-4e6d-4c8a-9b1f-2a7e6c4d8f01.png
```

Keys in interactive mode:

- `Ctrl-V` saves the current clipboard image to the working directory and prints the filename to `stdout`.
- `Ctrl-C` or `Ctrl-D` exits and restores terminal state.

Interactive prompts and errors go to `stderr`, so `stdout` only contains saved filenames.

To save the current clipboard image once and exit (works in scripts and non-TTY contexts):

```sh
pih --once
# or
pih -1
```

## How it stays fast

- Prefers `public.png` directly when present in the clipboard and writes raw bytes with POSIX I/O, skipping re-encoding.
- Pre-warms the pasteboard connection and prepares the current clipboard image in the background while waiting for `Ctrl-V`.
- Parses uncompressed macOS TIFF clipboards without copying pixel buffers and encodes PNG strips in parallel across all CPU cores with SIMD filtering and `zlib`, preserving ICC color profiles such as Display P3.
- Falls back to `ImageIO` for compressed TIFF, JPEG, HEIC, WebP, GIF, and EXIF-rotated images.

## License

MIT. See [LICENSE](LICENSE).
