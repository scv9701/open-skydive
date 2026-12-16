import { useState, useEffect } from 'react';
import { Chat, ChatMessage } from './Chat';
import './styles.css';

interface WingStatus {
  url: string;
  loading: boolean;
}

declare global {
  interface Window {
    electronAPI: {
      onWingStatus: (cb: (status: WingStatus) => void) => void;
      sendChat: (text: string) => void;
      onAgentMessage: (cb: (msg: { role: string; text: string }) => void) => void;
      onConfirmRequest: (cb: (req: { id: string; question: string }) => void) => void;
      respondConfirm: (id: string, approved: boolean) => void;
    };
  }
}

export function App() {
  const [wingStatus, setWingStatus] = useState<WingStatus>({ url: '', loading: true });
  const [messages, setMessages] = useState<ChatMessage[]>([]);

  useEffect(() => {
    window.electronAPI?.onWingStatus((status) => {
      setWingStatus(status);
    });

    window.electronAPI?.onAgentMessage((msg) => {
      setMessages((prev) => [...prev, { role: msg.role as 'user' | 'agent', text: msg.text }]);
    });
  }, []);

  const handleSend = (text: string) => {
    setMessages((prev) => [...prev, { role: 'user', text }]);
    window.electronAPI?.sendChat(text);
  };

  return (
    <div className="app">
      <div className="chat-panel">
        <div className="chat-header">CoupangPilot</div>
        <Chat messages={messages} onSend={handleSend} />
      </div>
      <div className="status-bar">
        Wing: {wingStatus.loading ? '로딩 중...' : wingStatus.url}
      </div>
    </div>
  );
}
