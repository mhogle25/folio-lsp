import * as vscode from 'vscode';
import {
    LanguageClient,
    LanguageClientOptions,
    ServerOptions,
    TransportKind,
} from 'vscode-languageclient/node';

let client: LanguageClient | undefined;

export function activate(_context: vscode.ExtensionContext): void {
    const config = vscode.workspace.getConfiguration('folio');
    const serverPath = config.get<string>('server.path', 'folio-lsp');

    const serverOptions: ServerOptions = {
        run: { command: serverPath, transport: TransportKind.stdio },
        debug: { command: serverPath, transport: TransportKind.stdio },
    };

    // Game host-vocabulary files (`<your-game> --dump-ops > ops.json`) teach the
    // server about a host's ops so they get completion/hover/signature help
    // inside {...} blocks. Paths are absolute or relative to the workspace root.
    const vocabulary = config.get<string[]>('vocabulary', []);

    const clientOptions: LanguageClientOptions = {
        documentSelector: [{ scheme: 'file', language: 'folio' }],
        initializationOptions: { vocabulary },
    };

    client = new LanguageClient('folio-lsp', 'Folio Language Server', serverOptions, clientOptions);
    client.start();
}

export function deactivate(): Thenable<void> | undefined {
    if (!client) return undefined;
    return client.stop();
}
