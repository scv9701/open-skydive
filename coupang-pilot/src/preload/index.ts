import { contextBridge, ipcRenderer } from 'electron';

contextBridge.exposeInMainWorld('electronAPI', {
  onWingStatus: (cb: (status: { url: string; loading: boolean }) => void) => {
    ipcRenderer.on('wing:status', (_event, status) => cb(status));
  },
  sendChat: (text: string) => {
    ipcRenderer.send('chat:send', text);
  },
  onAgentMessage: (cb: (msg: { role: string; text: string }) => void) => {
    ipcRenderer.on('agent:message', (_event, msg) => cb(msg));
  },
  onConfirmRequest: (cb: (req: { id: string; question: string }) => void) => {
    ipcRenderer.on('agent:confirm', (_event, req) => cb(req));
  },
  respondConfirm: (id: string, approved: boolean) => {
    ipcRenderer.send('confirm:respond', { id, approved });
  },
});
