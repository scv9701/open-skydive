import { EventEmitter } from 'events';
import { ChildProcess, spawn } from 'child_process';

export class NdjsonParser extends EventEmitter {
  private buffer = '';

  feed(chunk: string): void {
    this.buffer += chunk;
    const lines = this.buffer.split('\n');
    this.buffer = lines.pop() ?? '';

    for (const line of lines) {
      const trimmed = line.trim();
      if (!trimmed) continue;
      try {
        const obj = JSON.parse(trimmed);
        this.emit('line', obj);
      } catch (err) {
        this.emit('error', err);
      }
    }
  }
}

export interface HostMsg {
  type: string;
  [key: string]: unknown;
}

export interface CoreMsg {
  type: string;
  [key: string]: unknown;
}

export class AgentBridge extends EventEmitter {
  private process: ChildProcess | null = null;
  private parser = new NdjsonParser();
  private binaryPath = '';
  private retryCount = 0;
  private maxRetries = 3;
  private killed = false;

  constructor() {
    super();
    this.parser.on('line', (msg: CoreMsg) => {
      this.emit('core-msg', msg);
    });
    this.parser.on('error', (err) => {
      this.emit('parse-error', err);
    });
  }

  spawn(binaryPath: string): void {
    this.binaryPath = binaryPath;
    this.killed = false;
    this.retryCount = 0;
    this.startProcess();
  }

  send(msg: HostMsg): void {
    if (!this.process?.stdin?.writable) return;
    this.process.stdin.write(JSON.stringify(msg) + '\n');
  }

  kill(): void {
    this.killed = true;
    if (this.process) {
      this.process.kill('SIGTERM');
      this.process = null;
    }
  }

  private startProcess(): void {
    this.process = spawn(this.binaryPath, [], {
      stdio: ['pipe', 'pipe', 'inherit'],
    });

    this.process.stdout?.setEncoding('utf-8');
    this.process.stdout?.on('data', (chunk: string) => {
      this.parser.feed(chunk);
    });

    this.process.on('exit', (code) => {
      this.emit('exit', code);
      if (!this.killed && this.retryCount < this.maxRetries) {
        this.retryCount++;
        const delay = Math.min(1000 * Math.pow(2, this.retryCount - 1), 10000);
        setTimeout(() => this.startProcess(), delay);
      }
    });

    this.process.on('error', (err) => {
      this.emit('error', err);
    });
  }
}
