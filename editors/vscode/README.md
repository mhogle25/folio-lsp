# folio-lsp for VS Code

VS Code extension that wires the folio language server into the editor. Provides
semantic-token coloring for `.folio` files: folio's own structure (scenes, beat
breaks, sigil strings) plus the lish inside each `{...}` block, delegated to the
lish analysis engine so it colors identically to standalone lish.

## Build

```sh
cd editors/vscode
npm install
npm run compile
```

## Run in development

Open this folder in VS Code, then `F5` to launch an Extension Development Host
with the extension loaded. The host needs `folio-lsp` reachable: either set the
`folio.server.path` setting or put the binary on `PATH`. Point it at
`scripts/dev-server.sh` for a build-then-run dev loop.

## Package as `.vsix`

```sh
npm install -g @vscode/vsce
vsce package
```

The resulting `folio-lsp-vscode-*.vsix` can be installed via
`code --install-extension <file>` or the Extensions view.

## Settings

- `folio.server.path`: absolute path to the `folio-lsp` binary. Defaults to
  `folio-lsp` (must be on `$PATH`).
