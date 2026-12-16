import { BrowserView, BrowserWindow, safeStorage, session } from 'electron';
import { EventEmitter } from 'events';
import { readFile, writeFile, mkdir } from 'fs/promises';
import { join, dirname } from 'path';
import { app } from 'electron';

export interface WingStatus {
  url: string;
  loading: boolean;
}

export interface CookieData {
  name: string;
  value: string;
  domain: string;
  path?: string;
  secure?: boolean;
  httpOnly?: boolean;
  expirationDate?: number;
}

export class WingView extends EventEmitter {
  private view: BrowserView | null = null;
  private currentUrl = '';
  private ready = false;
  private cookiePath: string;
  private ses: Electron.Session;
  private safeStorageAvailable: boolean;

  constructor(
    private mainWindow: BrowserWindow,
    opts?: { session?: Electron.Session; cookiePath?: string; safeStorage?: { isEncryptionAvailable(): boolean; encryptString(s: string): Buffer; decryptString(b: Buffer): string } },
  ) {
    super();
    this.ses = opts?.session ?? session.defaultSession;
    this.safeStorageAvailable = opts?.safeStorage?.isEncryptionAvailable() ?? safeStorage.isEncryptionAvailable();
    this.cookiePath = opts?.cookiePath ?? join(app?.getPath?.('userData') ?? '/tmp', 'wing-cookies.enc');

    this.view = new BrowserView({
      webPreferences: {
        sandbox: true,
        contextIsolation: true,
        session: this.ses,
      },
    });

    mainWindow.addBrowserView(this.view);
    this.updateBounds(mainWindow);

    this.view.webContents.on('did-start-loading', () => {
      this.emitStatus(true);
    });

    this.view.webContents.on('did-finish-load', () => {
      this.ready = true;
      this.currentUrl = this.view?.webContents.getURL() ?? '';
      this.emitStatus(false);
    });
  }

  navigate(url: string): void {
    this.currentUrl = url;
    this.ready = false;
    this.view?.webContents.loadURL(url);
    this.emitStatus(true);
  }

  updateBounds(win: BrowserWindow): void {
    const { width, height } = win.getBounds();
    const chatWidth = Math.floor(width * 0.35);
    this.view?.setBounds({
      x: chatWidth,
      y: 0,
      width: width - chatWidth,
      height,
    });
  }

  getBounds(): Electron.Rectangle | null {
    return this.view?.getBounds() ?? null;
  }

  isReady(): boolean {
    return this.ready;
  }

  getWebContents(): Electron.WebContents | undefined {
    return this.view?.webContents;
  }

  async saveCookies(): Promise<void> {
    const cookies = await this.ses.cookies.get({ domain: '.coupang.com' });
    const data: CookieData[] = cookies.map((c) => ({
      name: c.name,
      value: c.value,
      domain: c.domain ?? '.coupang.com',
      path: c.path,
      secure: c.secure,
      httpOnly: c.httpOnly,
      expirationDate: c.expirationDate,
    }));

    const json = JSON.stringify(data);
    if (this.safeStorageAvailable) {
      const encrypted = safeStorage.encryptString(json);
      await mkdir(dirname(this.cookiePath), { recursive: true });
      await writeFile(this.cookiePath, encrypted);
    } else {
      await mkdir(dirname(this.cookiePath), { recursive: true });
      await writeFile(this.cookiePath, json, 'utf-8');
    }
  }

  async restoreCookies(): Promise<CookieData[]> {
    try {
      const raw = await readFile(this.cookiePath);
      let json: string;
      if (this.safeStorageAvailable) {
        json = safeStorage.decryptString(raw);
      } else {
        json = raw.toString('utf-8');
      }

      const cookies: CookieData[] = JSON.parse(json);
      for (const c of cookies) {
        await this.ses.cookies.set({
          url: `https://${c.domain?.replace(/^\./, '')}${c.path ?? '/'}`,
          name: c.name,
          value: c.value,
          domain: c.domain,
          path: c.path,
          secure: c.secure,
          httpOnly: c.httpOnly,
          expirationDate: c.expirationDate,
        });
      }
      return cookies;
    } catch {
      return [];
    }
  }

  private emitStatus(loading: boolean): void {
    const status: WingStatus = { url: this.currentUrl, loading };
    this.emit('status', status);
  }
}
