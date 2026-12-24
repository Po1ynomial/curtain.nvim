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
- Rust 1.92+ and Cargo to build the renderer.

Tested in Kitty 0.51.1 on macOS. Other terminals implementing both features can work too. Multiplexers like tmux, GNU screen and Zellij are currently not supported.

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

For a manual installation, run the following from the plugin directory after cloning, then call `require('curtain').setup()` in your Neovim configuration:

```sh
cargo build --manifest-path service/Cargo.toml --release --locked
```

Rebuild the renderer if Curtain reports an incompatible service after updating. To diagnose missing images or startup errors, run `:checkhealth curtain` after the plugin loads. See `:help curtain-troubleshooting` for details.

## Configuration

No configuration is required. To prevent Typst package downloads, set `opts = { offline = true }` in the plugin spec.

Set `preview_highlight = true` to highlight the expression under the cursor in live previews. This works where Typst preserves the expression's source location. See `:help curtain` for details and all options.

## Acknowledgements

Curtain was inspired by [math-conceal.nvim](https://github.com/pxwg/math-conceal.nvim). Special thanks to [@pxwg](https://github.com/pxwg) for the many insightful discussions.

## License

[MIT](LICENSE) © 2026 Yejia Mo
