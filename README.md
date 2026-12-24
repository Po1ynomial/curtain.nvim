# curtain.nvim

[![CI](https://github.com/Po1ynomial/curtain.nvim/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/Po1ynomial/curtain.nvim/actions/workflows/ci.yml)

Render Typst math directly in Neovim. Move the cursor onto an equation to edit its source with a live preview. Move away to see the rendered equation again.

## Features

- **Inline and display math.** Inline equations stay on one row. Display equations fit the window and keep their numbering.
- **Live preview.** See the equation above or below its source as you type.
- **Native Typst rendering.** Use definitions, imports and math styles from your document without a separate preamble.
- **Independent splits.** Edit the source in one window while another shows the rendered equation.
- **Selection support.** Visual and Select modes reveal the source of equations you select.

## Requirements

- Linux or macOS, with Neovim 0.13+ and `termguicolors` enabled
- A local terminal supporting the [Kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/) (KGP), including Unicode placeholders and file-backed PNGs

Tested in Kitty 0.51.1 on macOS. Other terminals implementing both features can work too. Multiplexers (tmux, GNU screen, Zellij) and remote sessions (SSH, mosh) are not supported.

## Installation

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  'Po1ynomial/curtain.nvim',
  version = '*',
  ft = 'typst',
  build = './scripts/install.sh',
  opts = {},
}
```

This installs the latest release with a prebuilt renderer.

For manual installation or building from source, see [`doc/curtain.txt`](doc/curtain.txt) (`:help curtain.setup()`). If equations do not render, run `:checkhealth curtain` after opening a `.typ` file.

## Configuration

No configuration is required. To prevent Typst package downloads, set `opts = { offline = true }` in the plugin spec. See `:help curtain` for all options and Lua functions.

## Acknowledgements

Curtain was inspired by [math-conceal.nvim](https://github.com/pxwg/math-conceal.nvim). Special thanks to [@pxwg](https://github.com/pxwg) for the many insightful discussions.

## License

[MIT](LICENSE) © 2026 Yejia Mo
