# IN PROGRESS
# terminal-emulator

A lightweight Linux terminal emulator written in Zig and rendered with Raylib.

It creates Linux pseudo-terminals, launches an interactive Bash shell, and draws terminal output in a graphical window. The project currently supports tabs, configurable fonts and colors, window resizing and dragging, ANSI text colors and cursor movement, text selection, and clipboard copy/paste.

## Features

- Interactive `/bin/bash --norc -i` sessions
- Linux pseudo-terminal support through `/dev/ptmx` and `/dev/pts`
- Multiple terminal tabs
- Resizable, movable, undecorated Raylib window
- Configurable font, dimensions, background, text, and cursor colors
- ANSI 16-color text support
- Basic cursor movement and erase escape sequences
- Keyboard text selection and clipboard support
- Custom key repeat handling for arrow keys and Backspace

## Platform requirements

This project uses Linux-specific POSIX and pseudo-terminal APIs, including `fork`, `execve`, `poll`, `/dev/ptmx`, and terminal `ioctl` calls. It requires:

- Linux
- Zig 0.15.1 or newer
- A working C toolchain for Raylib
- Bash installed at `/bin/bash`

## Building and running

Install Zig 0.15.1 or newer, clone the repository, and run:

```bash
zig build run
```

Build without launching:

```bash
zig build
```

The executable is installed at:

```text
zig-out/bin/terminal_zig
```

Run the test suite:

```bash
zig build test
```

The build downloads and uses `raylib-zig` as declared in `build.zig.zon`.

## Configuration

The application reads `config.json` from the process working directory.

```json
{
    "font_size": 20,
    "font_path": "font.ttf",
    "window_width": 1000,
    "window_height": 700,
    "bg_color": [10, 10, 12, 255],
    "text_color": [220, 220, 220, 255],
    "cursor_color": [80, 140, 255, 255]
}
```

| Option | Description |
|---|---|
| `font_size` | Font size and character-grid height |
| `font_path` | Optional path to a custom font file |
| `window_width` | Initial window width |
| `window_height` | Initial window height |
| `bg_color` | Window background RGBA color |
| `text_color` | Default text RGBA color |
| `cursor_color` | Cursor RGBA color |

If `font_path` cannot be loaded, the application falls back to Raylib's default font.

## Keyboard shortcuts

| Shortcut | Action |
|---|---|
| `Ctrl+T` | Open a new terminal tab |
| `Ctrl+Tab` | Switch to the next tab |
| `Ctrl+W` | Close the active tab when another tab remains |
| `Ctrl+C` | Send SIGINT-style interrupt input (`0x03`) to Bash |
| `Ctrl+Shift+C` | Copy the current text selection |
| `Ctrl+Shift+V` | Paste clipboard text |
| `Shift` + cursor movement | Select terminal text |
| Arrow keys | Send cursor movement sequences to the shell |
| Backspace | Send Backspace or `Ctrl+W` in Ctrl mode |
| Tab | Send a tab character |

The close, maximize, drag, and resize controls are also provided in the custom window frame.

## Project structure

```text
build.zig         Zig build configuration, executable, run, and test steps
build.zig.zon     Package metadata and Raylib dependency
config.json       Window, font, and terminal color configuration
src/
  main.zig        Terminal emulation and Raylib application loop
  root.zig        Exported library module and basic example test
```

### Runtime flow

1. `main.zig` loads `config.json` and initializes a Raylib window.
2. `TerminalInstance.init` opens `/dev/ptmx`, sets up the pseudo-terminal, forks, and executes Bash in the child process.
3. Keyboard input is written to the pseudo-terminal master descriptor.
4. Output is polled with `poll`, read from the master descriptor, and passed through `processChar`.
5. Characters and ANSI sequences update the terminal grid, cursor, and text colors.
6. The Raylib main loop renders the active tab and custom window controls.

## Terminal implementation

`TerminalInstance` owns the character grid and pseudo-terminal descriptor. Its screen grid is resized whenever the window changes, preserving the existing rows and columns that fit in the new dimensions.

ANSI handling is intentionally small and is implemented as a three-state parser:

- Normal text
- Escape sequence
- CSI bracket sequence

The parser supports:

- `30`–`37` family color codes in a partial ANSI implementation
- SGR reset (`ESC[m`)
- Cursor movement: `A`, `B`, `C`, `D`, `H`, and `f`
- Erase line (`K`)
- Erase display (`J`)
- Backspace and tab handling
- Line wrapping and scrolling

## Build configuration

The build is defined in `build.zig` and provides:

- `zig build` — build and install the executable
- `zig build run` — build and launch `terminal_zig`
- `zig build test` — run tests for both the module and executable roots

The package requires Zig 0.15.1 or newer and declares `raylib-zig` as a dependency in `build.zig.zon`.

## Current limitations

- Linux-only implementation
- Always launches `/bin/bash --norc -i`
- No shell or binary path configuration
- No tab renaming or tab close buttons
- Partial ANSI/terminal escape sequence support
- Uses a fixed character grid rather than a full terminal rendering engine
- No bundled `font.ttf`; one must be supplied to use a custom font

## License

No license has been specified for this repository.
