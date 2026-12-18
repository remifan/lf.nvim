/**
 * KLighD connection over a plain WebSocket to Neovim (lf.nvim).
 *
 * Wire format (JSON text frames):
 *   browser → nvim: Sprotty ActionMessage `{clientId, action}` (forwarded as
 *                   `diagram/accept`) or `{method, params}` for KLighD's
 *                   `keith/*` LSP notifications.
 *   nvim → browser: ActionMessage. Actions whose kind starts with `lf/` are
 *                   control messages from lf.nvim and are handled here.
 */

import { ActionMessage } from 'sprotty-protocol';
import { Connection, NotificationType } from '@kieler/klighd-core';

export type ControlHandler = (action: { kind: string; [key: string]: unknown }) => void;

export class DiagramConnection implements Connection {
    private socket: WebSocket | null = null;
    private handlers: ((message: ActionMessage) => void)[] = [];
    private ready!: Promise<void>;
    private resolveReady!: () => void;
    private queue: string[] = [];

    constructor(private readonly url: string, private readonly onControl: ControlHandler) {
        this.resetReady();
    }

    private resetReady(): void {
        this.ready = new Promise((resolve) => (this.resolveReady = resolve));
    }

    /** Connect, reconnecting automatically when Neovim restarts the viewer. */
    connect(onOpen: () => void, onClose: () => void): void {
        const socket = new WebSocket(this.url);
        this.socket = socket;
        socket.onopen = () => {
            this.queue.splice(0).forEach((m) => socket.send(m));
            this.resolveReady();
            onOpen();
        };
        socket.onmessage = (event) => this.receive(event.data as string);
        socket.onclose = () => {
            this.socket = null;
            this.resetReady();
            onClose();
            setTimeout(() => this.connect(onOpen, onClose), 2000);
        };
    }

    private receive(data: string): void {
        let message: ActionMessage;
        try {
            message = JSON.parse(data);
        } catch {
            return;
        }
        const kind = (message.action as { kind?: string } | undefined)?.kind ?? '';
        if (kind.startsWith('lf/')) {
            this.onControl(message.action as never);
            return;
        }
        this.handlers.forEach((handler) => handler(message));
    }

    private send(payload: unknown): void {
        const text = JSON.stringify(payload);
        if (this.socket && this.socket.readyState === WebSocket.OPEN) {
            this.socket.send(text);
        } else {
            this.queue.push(text);
        }
    }

    // --- KLighD Connection interface -------------------------------------

    sendMessage(message: ActionMessage): void {
        this.send(message);
    }

    sendNotification<T extends Record<string, unknown>>(type: NotificationType, payload: T): void {
        if (type === NotificationType.Accept) {
            this.send(payload);
        } else {
            this.send({ method: type, params: payload });
        }
    }

    onMessageReceived(handler: (message: ActionMessage) => void): void {
        this.handlers.push(handler);
    }

    onReady(): Promise<void> {
        return this.ready;
    }
}
