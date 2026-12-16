import { describe, test, expect, vi, beforeEach } from 'vitest';

function createMockSession() {
  const storedCookies: any[] = [];
  return {
    cookies: {
      get: vi.fn(async () => storedCookies),
      set: vi.fn(async (cookie: any) => {
        storedCookies.push(cookie);
      }),
    },
  };
}

function createMockSafeStorage() {
  return {
    isEncryptionAvailable: () => false,
    encryptString: (s: string) => Buffer.from(s),
    decryptString: (b: Buffer) => b.toString('utf-8'),
  };
}

function createMockWindow() {
  const views: any[] = [];
  return {
    addBrowserView: vi.fn((v: any) => views.push(v)),
    getBounds: vi.fn(() => ({ width: 1200, height: 800 })),
    _views: views,
  };
}

vi.mock('electron', () => {
  return {
    BrowserView: vi.fn().mockImplementation(() => ({
      webContents: {
        loadURL: vi.fn(),
        getURL: vi.fn(() => 'https://seller.coupang.com'),
        on: vi.fn(),
      },
      setBounds: vi.fn(),
      getBounds: vi.fn(() => ({ x: 420, y: 0, width: 780, height: 800 })),
    })),
    BrowserWindow: vi.fn(),
    safeStorage: createMockSafeStorage(),
    session: { defaultSession: createMockSession() },
    app: { getPath: () => '/tmp/coupang-pilot-test' },
  };
});

vi.mock('fs/promises', () => {
  const store = new Map<string, Buffer>();
  return {
    writeFile: vi.fn(async (path: string, data: any) => {
      store.set(path, Buffer.isBuffer(data) ? data : Buffer.from(data));
    }),
    readFile: vi.fn(async (path: string) => {
      const val = store.get(path);
      if (!val) throw new Error('ENOENT');
      return val;
    }),
    mkdir: vi.fn(async () => {}),
  };
});

import { WingView } from '../src/main/wing-view';

describe('WingView', () => {
  let wingView: WingView;
  let mockWindow: any;
  let mockSession: any;

  beforeEach(() => {
    mockWindow = createMockWindow();
    mockSession = createMockSession();
    wingView = new WingView(mockWindow as any, {
      session: mockSession as any,
      cookiePath: '/tmp/coupang-pilot-test/wing-cookies.enc',
      safeStorage: createMockSafeStorage() as any,
    });
  });

  test('saveCookies and restoreCookies round-trip', async () => {
    const testCookies = [
      { name: 'sid', value: 'abc123', domain: '.coupang.com', path: '/', secure: true, httpOnly: true },
    ];
    mockSession.cookies.get.mockResolvedValueOnce(testCookies);

    await wingView.saveCookies();
    const restored = await wingView.restoreCookies();

    expect(restored.length).toBe(1);
    expect(restored[0].name).toBe('sid');
  });

  test('navigate sets URL and emits status', () => {
    const events: any[] = [];
    wingView.on('status', (s) => events.push(s));

    wingView.navigate('https://seller.coupang.com');

    expect(events.length).toBeGreaterThan(0);
    expect(events[0].url).toBe('https://seller.coupang.com');
    expect(events[0].loading).toBe(true);
  });

  test('isReady returns false initially', () => {
    expect(wingView.isReady()).toBe(false);
  });

  test('getBounds returns rectangle', () => {
    const bounds = wingView.getBounds();
    expect(bounds).toBeDefined();
  });
});
