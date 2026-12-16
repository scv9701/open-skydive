import { app, BrowserWindow } from 'electron';
import { join } from 'path';
import { WingView } from './wing-view';

app.commandLine.appendSwitch('force-renderer-accessibility');

let mainWindow: BrowserWindow | null = null;
let wingView: WingView | null = null;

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
});

app.on('before-quit', async () => {
  if (wingView) {
    await wingView.saveCookies();
  }
});

app.on('window-all-closed', () => {
  app.quit();
});
