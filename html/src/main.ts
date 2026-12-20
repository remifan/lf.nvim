/**
 * Lingua Franca diagram viewer for lf.nvim.
 *
 * Neovim serves this page and bridges the WebSocket to the Lingua Franca
 * language server (KLighD). The `sourceUri` of model requests is filled in by
 * Neovim with the LF file it is following.
 */

import 'reflect-metadata';

import '@kieler/klighd-core/styles/main.css';
import '@kieler/klighd-core/styles/sidebar.css';
import '@kieler/klighd-core/styles/options.css';
import '@kieler/klighd-core/styles/theme.css';

import { bindServices, createKlighdDiagramContainer, getActionDispatcher, requestModel } from '@kieler/klighd-core';
import { TYPES } from 'sprotty';
import { DiagramConnection } from './diagram-connection';

type Level = 'info' | 'error' | 'connecting';

function setStatus(level: Level, text: string): void {
    const indicator = document.getElementById('status-indicator');
    const label = document.getElementById('status-text');
    if (indicator) indicator.className = level;
    if (label) label.textContent = text;
}

function localStorageBackend() {
    return {
        async getItem<T>(key: string): Promise<T | undefined> {
            const item = window.localStorage.getItem(key);
            return item ? (JSON.parse(item) as T) : undefined;
        },
        setItem<T>(key: string, setter: (prev?: T) => T): void {
            const prev = window.localStorage.getItem(key);
            window.localStorage.setItem(key, JSON.stringify(setter(prev ? (JSON.parse(prev) as T) : undefined)));
        },
        removeItem(key: string): void {
            window.localStorage.removeItem(key);
        },
        clear(): void {},
        onClear(): void {},
    };
}

/** Settings injected by lf.nvim when the page is drawn inside Neovim. */
interface EmbeddedSettings {
    animate?: boolean;
}

function main(): void {
    const container = createKlighdDiagramContainer('diagram-container');

    // Inside Neovim every animation frame is an image sent to the terminal,
    // which looks choppy: go (almost) straight to the end state instead.
    // (1 ms, not 0: Sprotty divides by the duration.)
    const embedded = (window as { lfNvim?: EmbeddedSettings }).lfNvim;
    if (embedded && embedded.animate === false) {
        container.rebind(TYPES.CommandStackOptions).toConstantValue({ defaultDuration: 1, undoHistoryLimit: 50 });
    }

    const scheme = location.protocol === 'https:' ? 'wss' : 'ws';
    let dispatcher: ReturnType<typeof getActionDispatcher> | undefined;
    const refresh = () => {
        if (dispatcher) void requestModel(dispatcher, 'lf.nvim');
    };

    // next to the page: its path carries the access token (/<token>/ws)
    const connection = new DiagramConnection(`${scheme}://${location.host}${location.pathname.replace(/[^/]*$/, '')}ws`, (action) => {
        switch (action.kind) {
            case 'lf/refresh':
                refresh();
                break;
            case 'lf/status':
                setStatus(action.level === 'error' ? 'error' : 'info', String(action.message ?? ''));
                if (action.message) document.title = `${action.message} — LF diagram`;
                break;
        }
    });

    bindServices(container, {
        connection,
        sessionStorage: window.sessionStorage,
        persistenceStorage: localStorageBackend(),
    });

    // A distinct Sprotty client id per tab lets several tabs coexist.
    const clientId = `lf-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 8)}`;
    (container.get(TYPES.ModelSource) as { clientId?: string }).clientId = clientId;

    connection.connect(
        () => {
            setStatus('info', 'Connected');
            dispatcher = dispatcher ?? getActionDispatcher(container);
            refresh();
        },
        () => setStatus('connecting', 'Disconnected — waiting for Neovim…'),
    );
}

document.addEventListener('DOMContentLoaded', () => {
    setStatus('connecting', 'Connecting…');
    try {
        main();
    } catch (error) {
        console.error(error);
        setStatus('error', `Failed to start: ${error}`);
    }
});
