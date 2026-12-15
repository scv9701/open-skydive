//! [`Io`] over stdin/stdout NDJSON (the real bridge to the Swift host).
//! Only protocol lines go to stdout; diagnostics go to stderr.

use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::mpsc;

use crate::agent::Io;
use crate::protocol::{CoreMsg, HostMsg};

pub struct StdioIo {
    rx: mpsc::UnboundedReceiver<HostMsg>,
    out: tokio::io::Stdout,
}

impl StdioIo {
    /// Spawns a reader task on stdin. Must be called inside a tokio runtime.
    pub fn new() -> Self {
        let (tx, rx) = mpsc::unbounded_channel();
        tokio::spawn(async move {
            let mut lines = BufReader::new(tokio::io::stdin()).lines();
            loop {
                match lines.next_line().await {
                    Ok(Some(line)) => {
                        let line = line.trim();
                        if line.is_empty() {
                            continue;
                        }
                        match serde_json::from_str::<HostMsg>(line) {
                            Ok(m) => {
                                if tx.send(m).is_err() {
                                    break;
                                }
                            }
                            Err(e) => {
                                let shown: String = line.chars().take(200).collect();
                                eprintln!("[skydive-agent] bad host message ({e}): {shown}");
                            }
                        }
                    }
                    Ok(None) => break,
                    Err(e) => {
                        eprintln!("[skydive-agent] stdin error: {e}");
                        break;
                    }
                }
            }
        });
        StdioIo {
            rx,
            out: tokio::io::stdout(),
        }
    }
}

impl Default for StdioIo {
    fn default() -> Self {
        Self::new()
    }
}

impl Io for StdioIo {
    async fn send(&mut self, msg: CoreMsg) -> anyhow::Result<()> {
        let mut line = msg.to_line();
        line.push('\n');
        self.out.write_all(line.as_bytes()).await?;
        self.out.flush().await?;
        Ok(())
    }

    async fn recv(&mut self) -> Option<HostMsg> {
        self.rx.recv().await
    }
}
