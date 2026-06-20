# folio-lsp

Language Server Protocol implementation for [folio](https://github.com/mhogle25/folio),
the scene-and-dialogue language that embeds [lish](https://github.com/mhogle25/lish)
in `{...}` blocks.

Provides semantic tokens today, with completion, hover, and signature help
landing next. It speaks LSP over stdio: most editors expect this; spawn
`folio-lsp` and connect via standard input/output.

## How it works

folio-lsp is a thin outer layer over the reusable
[lish-lsp](https://github.com/mhogle25/lish-lsp) engine. It parses a folio
document's own structure (scene declarations, beat breaks, sigil strings) and
delegates the lish inside each `{...}` block to lish-lsp's analysis, offsetting
the results back into the outer document. This is the LSP analog of how
[tree-sitter-folio](https://github.com/mhogle25/tree-sitter-folio) injects the
lish grammar into blocks: folio's structure plus real lish intelligence, sharing
one source of truth.

```
folio-lsp  ->  lish-lsp (engine)  ->  lish (language)
   |                                     ^
   +-----------> folio (lexer) ----------+
```

## Building

```sh
zig build
```

The binary lands at `zig-out/bin/folio-lsp`. folio-lsp pins path dependencies on
`../lish`, `../folio`, and `../lish-lsp`, so those repos must sit beside it.

## Editor integration

- **Neovim**: register `folio-lsp` as an LSP client (see the folio plugin in the
  nvim config). `scripts/dev-server.sh` rebuilds then execs the server, so a
  restart always runs a fresh binary.
- **VS Code**: the extension in `editors/vscode/` wires the server in; point
  `folio.server.path` at the binary (or `scripts/dev-server.sh` for a dev loop).

## Status

Semantic tokens: done (folio structure plus delegated lish in blocks).
Completion, hover, signature help, and diagnostics: planned, riding the same
block-delegation path.
