# curtain.nvim

[![CI](https://github.com/Po1ynomial/curtain.nvim/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/Po1ynomial/curtain.nvim/actions/workflows/ci.yml)

Render Typst math directly in Neovim. Move the cursor onto an equation to edit its source with a live preview. Move away to see the rendered equation again.

## Features

- **Inline and display math.** Inline equations stay on one row. Display equations fit the window and keep their numbering.
- **Live preview.** See the equation above or below its source as you type. If an edit breaks the equation, the last successful preview stays visible.
- **Native Typst rendering.** Use definitions, imports and math styles from your document without a separate preamble.
- **Independent splits.** Edit the source in one window while another shows the rendered equation.
- **Selection support.** Visual and Select modes reveal the source of equations you select.

## Requirements

- Neovim 0.13+ with `termguicolors` enabled
- A local Kitty-compatible terminal with Unicode placeholders and file-backed graphics. Curtain skips tmux and SSH sessions.
- Rust 1.92+ and Cargo to build the renderer. The Typst CLI is not required.

## Installation

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  'Po1ynomial/curtain.nvim',
  ft = 'typst',
  build = 'cargo build --manifest-path service/Cargo.toml --release --locked',
  opts = {},
}
```

lazy.nvim builds the renderer on installation and updates. Open a `.typ` file to start rendering.

## Configuration

No configuration is required. To prevent Typst package downloads, set `opts = { offline = true }` in the plugin spec. See `:help curtain` for all options and Lua functions.

## License

[MIT](LICENSE) © 2026 Yejia Mo
