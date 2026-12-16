import { contextBridge, ipcRenderer } from 'electron';

contextBridge.exposeInMainWorld('electronAPI', {
  onWingStatus: (cb: (status: { url: string; loading: boolean }) => void) => {
    ipcRenderer.on('wing:status', (_event, status) => cb(status));
  },
});
