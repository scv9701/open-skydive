import { useState, useEffect } from 'react';
import './styles.css';

interface WingStatus {
  url: string;
  loading: boolean;
}

declare global {
  interface Window {
    electronAPI: {
      onWingStatus: (cb: (status: WingStatus) => void) => void;
    };
  }
}

export function App() {
  const [wingStatus, setWingStatus] = useState<WingStatus>({ url: '', loading: true });

  useEffect(() => {
    window.electronAPI?.onWingStatus((status) => {
      setWingStatus(status);
    });
  }, []);

  return (
    <div className="app">
      <div className="chat-panel">
        <div className="chat-header">CoupangPilot</div>
        <div className="chat-messages">
          <p className="placeholder">채팅 준비 중...</p>
        </div>
      </div>
      <div className="status-bar">
        Wing: {wingStatus.loading ? '로딩 중...' : wingStatus.url}
      </div>
    </div>
  );
}
