/**
 * 依存ゼロの LSP クライアント (stdio + Content-Length フレーミング)。
 * JSON-RPC 2.0 の request / notification / server→client request を扱う。
 */

import { spawn, type ChildProcess } from "node:child_process";

export type NotificationHandler = (params: any) => void;

interface Pending {
	resolve: (value: any) => void;
	reject: (reason: Error) => void;
	timer: NodeJS.Timeout;
	method: string;
}

export class LspClient {
	private proc: ChildProcess;
	private nextId = 1;
	private pending = new Map<number, Pending>();
	private handlers = new Map<string, Set<NotificationHandler>>();
	private buffer = Buffer.alloc(0);
	private exited = false;

	capabilities: any = {};
	workspaceFolders: Array<{ uri: string; name: string }> = [];
	private serverRequestHandler?: (method: string, params: any) => any;
	readonly label: string;
	readonly cmd: string;
	readonly args: string[];
	readonly cwd: string;

	constructor(cmd: string, args: string[], cwd: string, env?: Record<string, string>) {
		this.cmd = cmd;
		this.args = args;
		this.cwd = cwd;
		this.label = [cmd, ...args].join(" ");
		this.proc = spawn(cmd, args, {
			cwd,
			stdio: ["pipe", "pipe", "pipe"],
			env: { ...process.env, ...(env ?? {}) },
		});
		this.proc.stdout?.on("data", (chunk: Buffer) => this.onData(chunk));
		// 言語サーバーは stderr にログを出す。破棄するとパイプが詰まって止まるサーバーがあるので読む。
		this.proc.stderr?.on("data", () => {});
		this.proc.on("error", (err) => this.failAll(`spawn failed: ${err.message}`));
		this.proc.on("exit", (code) => {
			this.exited = true;
			this.failAll(`${this.label} exited (code ${code})`);
		});
	}

	get alive(): boolean {
		return !this.exited;
	}

	on(method: string, handler: NotificationHandler): () => void {
		let set = this.handlers.get(method);
		if (!set) {
			set = new Set();
			this.handlers.set(method, set);
		}
		set.add(handler);
		return () => set!.delete(handler);
	}

	/**
	 * サーバー → クライアントのリクエストへの応答。既定の null 応答を嫌うサーバー
	 * (nixd は workspace/configuration を要求する) 用に差し替えられる。
	 */
	onServerRequest(handler: (method: string, params: any) => any): void {
		this.serverRequestHandler = handler;
	}

	private defaultServerRequest(method: string, params: any): any {
		switch (method) {
			case "workspace/applyEdit":
				return { applied: true };
			case "workspace/configuration":
				return (params?.items ?? []).map(() => ({}));
			case "workspace/workspaceFolders":
				return this.workspaceFolders;
			default:
				return null;
		}
	}

	request(method: string, params: any, timeoutMs = 30000): Promise<any> {
		if (this.exited) return Promise.reject(new Error(`${this.label} is not running`));
		const id = this.nextId++;
		return new Promise((resolve, reject) => {
			const timer = setTimeout(() => {
				this.pending.delete(id);
				reject(new Error(`LSP request "${method}" timed out after ${timeoutMs}ms`));
			}, timeoutMs);
			this.pending.set(id, { resolve, reject, timer, method });
			this.write({ jsonrpc: "2.0", id, method, params });
		});
	}

	notify(method: string, params: any): void {
		if (this.exited) return;
		this.write({ jsonrpc: "2.0", method, params });
	}

	async initialize(rootUri: string, rootPath: string): Promise<any> {
		this.workspaceFolders = [{ uri: rootUri, name: rootPath.split("/").pop() ?? rootPath }];
		const res = await this.request(
			"initialize",
			{
				processId: process.pid,
				clientInfo: { name: "pi-lsp", version: "1.0" },
				locale: "en",
				rootUri,
				capabilities: {
					textDocument: {
						synchronization: { dynamicRegistration: false, didOpen: true, didChange: true, didSave: true },
						publishDiagnostics: { relatedInformation: true, versionSupport: true, dataSupport: true },
						diagnostic: { dynamicRegistration: false, interFileDependencies: true, workspaceDiagnostics: true },
						hover: { contentFormat: ["markdown", "plaintext"] },
						definition: { linkSupport: true },
						declaration: { linkSupport: true },
						typeDefinition: { linkSupport: true },
						implementation: { linkSupport: true },
						references: { subFileSupport: true },
						documentSymbol: { hierarchicalDocumentSymbolSupport: true },
						rename: { prepareSupport: true, prepareSupportDefaultBehavior: 1 },
						formatting: {},
						rangeFormatting: {},
						codeAction: {
							isPreferredSupport: true,
							codeActionLiteralSupport: {
								codeActionKind: {
									valueSet: ["source", "source.organizeImports", "refactor", "refactor.extract", "refactor.inline", "refactor.rewrite"],
								},
							},
						},
					},
					workspace: {
						workspaceFolders: true,
						applyEdit: true,
						configuration: true,
						didChangeConfiguration: { dynamicRegistration: false },
						didChangeWatchedFiles: { dynamicRegistration: false },
						fileOperations: {
							didCreate: false,
							didRename: false,
							didDelete: false,
							willCreateFiles: false,
							willRenameFiles: true,
							willDeleteFiles: false,
						},
					},
					window: { workDoneProgress: true },
					workDoneProgress: true,
				},
			},
			90000,
		);
		this.capabilities = res?.capabilities ?? {};
		this.notify("initialized", {});
		this.notify("workspace/didChangeConfiguration", { settings: {} });
		return res;
	}

	async shutdown(): Promise<void> {
		if (this.exited) return;
		try {
			await this.request("shutdown", null, 5000);
			this.notify("exit", null);
		} catch {
			// シャットダウンに失敗したサーバーは無視して殺す
		}
		this.kill();
	}

	kill(): void {
		if (!this.proc.killed && !this.exited) this.proc.kill("SIGTERM");
	}

	private write(msg: any): void {
		const json = JSON.stringify(msg);
		const body = Buffer.from(json, "utf8");
		this.proc.stdin?.write(`Content-Length: ${body.length}\r\n\r\n`);
		this.proc.stdin?.write(body);
	}

	private failAll(reason: string): void {
		for (const p of this.pending.values()) {
			clearTimeout(p.timer);
			p.reject(new Error(reason));
		}
		this.pending.clear();
	}

	private onData(chunk: Buffer): void {
		this.buffer = this.buffer.length === 0 ? chunk : Buffer.concat([this.buffer, chunk]);
		for (;;) {
			const headerEnd = this.buffer.indexOf("\r\n\r\n");
			if (headerEnd === -1) return;
			const header = this.buffer.subarray(0, headerEnd).toString("ascii");
			const match = /content-length:\s*(\d+)/i.exec(header);
			if (!match) {
				this.buffer = this.buffer.subarray(headerEnd + 4);
				continue;
			}
			const length = Number(match[1]);
			const bodyStart = headerEnd + 4;
			if (this.buffer.length < bodyStart + length) return;
			const body = this.buffer.subarray(bodyStart, bodyStart + length).toString("utf8");
			this.buffer = this.buffer.subarray(bodyStart + length);
			let msg: any;
			try {
				msg = JSON.parse(body);
			} catch {
				continue;
			}
			this.dispatch(msg);
		}
	}

	private dispatch(msg: any): void {
		const hasId = msg.id !== undefined && msg.id !== null;
		if (hasId && msg.method === undefined) {
			const pending = this.pending.get(msg.id as number);
			if (!pending) return;
			this.pending.delete(msg.id as number);
			clearTimeout(pending.timer);
			if (msg.error) pending.reject(new Error(`${pending.method}: ${msg.error.message ?? JSON.stringify(msg.error)}`));
			else pending.resolve(msg.result);
			return;
		}
		if (hasId && msg.method) {
			// サーバーからのリクエスト (progress 作成、capability 登録、applyEdit など) に答える。
			let result: any;
			try {
				result = this.serverRequestHandler ? this.serverRequestHandler(msg.method, msg.params) : this.defaultServerRequest(msg.method, msg.params);
			} catch {
				result = null;
			}
			this.write({ jsonrpc: "2.0", id: msg.id, result: result ?? null });
			const set = this.handlers.get(msg.method);
			if (set) for (const h of set) h(msg.params);
			return;
		}
		const set = this.handlers.get(msg.method);
		if (set) for (const h of set) h(msg.params);
	}
}
