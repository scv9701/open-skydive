import { app, BrowserWindow, ipcMain } from 'electron';
import { join } from 'path';
import { WingView } from './wing-view';
import { AgentBridge, CoreMsg } from './agent-bridge';
import { ActionDispatcher } from './ipc-handlers';
import type { Element } from './ax-reader';

app.commandLine.appendSwitch('force-renderer-accessibility');

let mainWindow: BrowserWindow | null = null;
let wingView: WingView | null = null;
let agentBridge: AgentBridge | null = null;
let dispatcher: ActionDispatcher | null = null;
let currentElements: Element[] = [];

const gotLock = app.requestSingleInstanceLock();
if (!gotLock) {
  app.quit();
}

app.on('second-instance', () => {
  if (mainWindow) {
    if (mainWindow.isMinimized()) mainWindow.restore();
    mainWindow.focus();
  }
});

app.whenReady().then(async () => {
  mainWindow = new BrowserWindow({
    width: 1200,
    height: 800,
    titleBarStyle: 'hiddenInset',
    webPreferences: {
      preload: join(__dirname, '../preload/index.js'),
      contextIsolation: true,
      sandbox: true,
    },
  });

  wingView = new WingView(mainWindow);
  await wingView.restoreCookies();
  wingView.navigate('https://seller.coupang.com');

  if (process.env.ELECTRON_RENDERER_URL) {
    mainWindow.loadURL(process.env.ELECTRON_RENDERER_URL);
  } else {
    mainWindow.loadFile(join(__dirname, '../renderer/index.html'));
  }

  mainWindow.on('resize', () => {
    if (wingView && mainWindow) {
      wingView.updateBounds(mainWindow);
    }
  });

  // Agent bridge setup
  const nativeInput = {
    click: (x: number, y: number) => {
      try { require('./native-input').mouseClick(x, y); } catch { /* native not built */ }
    },
    type: (text: string) => {
      try { require('./native-input').keyType(text); } catch { /* native not built */ }
    },
    press: (keys: string) => {
      try { require('./native-input').keyPress(keys); } catch { /* native not built */ }
    },
    scroll: (x: number, y: number, dy: number) => {
      try { require('./native-input').scroll(x, y, dy); } catch { /* native not built */ }
    },
  };

  dispatcher = new ActionDispatcher(nativeInput, []);
  agentBridge = new AgentBridge();

  agentBridge.on('core-msg', async (msg: CoreMsg) => {
    switch (msg.type) {
      case 'request_observation': {
        try {
          const { readAXTree } = require('./ax-reader');
          const wc = wingView?.getWebContents();
          if (wc) {
            currentElements = readAXTree(wc.getOSProcessId());
            dispatcher?.updateElements(currentElements);
          }
        } catch {
          currentElements = [];
        }
        agentBridge?.send({
          type: 'observation',
          seq: (msg as any).seq ?? 0,
          app: 'CoupangWing',
          ui: currentElements,
        });
        break;
      }
      case 'action': {
        try {
          await dispatcher?.dispatch((msg as any).action);
          agentBridge?.send({ type: 'action_result', id: (msg as any).id, ok: true });
        } catch (err: any) {
          agentBridge?.send({ type: 'action_result', id: (msg as any).id, ok: false, error: err.message });
        }
        break;
      }
      case 'confirm_request': {
        mainWindow?.webContents.send('agent:confirm', {
          id: (msg as any).id,
          question: (msg as any).question,
        });
        break;
      }
      case 'finished': {
        mainWindow?.webContents.send('agent:message', {
          role: 'agent',
          text: (msg as any).summary ?? 'Task complete.',
        });
        break;
      }
    }
  });

  // IPC from renderer
  ipcMain.on('chat:send', (_event, text: string) => {
    agentBridge?.send({ type: 'start', task: text });
    mainWindow?.webContents.send('agent:message', { role: 'user', text });
  });

  ipcMain.on('confirm:respond', (_event, { id, approved }: { id: string; approved: boolean }) => {
    agentBridge?.send({ type: 'confirm', id, approved });
  });

  // Spawn agent if binary exists
  const agentBinaryPath = join(__dirname, '../../agent/target/release/skydive');
  try {
    const { existsSync } = require('fs');
    if (existsSync(agentBinaryPath)) {
      agentBridge.spawn(agentBinaryPath);
    }
  } catch { /* agent binary not built yet */ }
});

app.on('before-quit', async () => {
  agentBridge?.kill();
  if (wingView) {
    await wingView.saveCookies();
  }
});

app.on('window-all-closed', () => {
  app.quit();
});
