//! Journal d'audit en JSON lines.
//!
//! Une commande refusée produit une ligne (`denied`). Une commande acceptée en produit
//! deux, reliées par `id` : `started` AVANT l'exécution, puis `executed` (ou `error`).
//! La ligne `started` garantit une trace même si la commande arrête le service ou la
//! machine ; si elle ne peut pas être écrite, la commande n'est pas exécutée.

use serde::Serialize;
use std::path::PathBuf;
use tokio::{fs::OpenOptions, io::AsyncWriteExt, sync::Mutex};

pub struct Audit {
    path: PathBuf,
    lock: Mutex<()>,
}

#[derive(Serialize)]
pub struct AuditEvent<'a> {
    pub ts: String,
    /// Identifiant de l'appel : relie la ligne `started` à la ligne de résultat.
    pub id: &'a str,
    pub client: &'a str,
    pub ip: &'a str,
    pub tool: &'a str,
    pub command: Option<&'a str>,
    pub workdir: Option<&'a str>,
    /// "started", "executed", "denied" ou "error"
    pub outcome: &'a str,
    pub reason: Option<&'a str>,
    pub exit_code: Option<i32>,
    pub timed_out: Option<bool>,
    pub duration_ms: Option<u128>,
}

impl Audit {
    pub fn new(path: PathBuf) -> Self {
        Self {
            path,
            lock: Mutex::new(()),
        }
    }

    /// Ajoute une ligne au journal. L'erreur est journalisée ici ; l'appelant décide
    /// si elle bloque (ligne `started`) ou non (lignes de résultat).
    pub async fn write(&self, ev: AuditEvent<'_>) -> std::io::Result<()> {
        let line = serde_json::to_string(&ev).map_err(std::io::Error::other)? + "\n";
        let _guard = self.lock.lock().await;
        let res = async {
            // 0640 à la création : le journal contient toutes les commandes, il n'a pas
            // à être lisible par les autres utilisateurs de la machine.
            let mut f = OpenOptions::new()
                .create(true)
                .append(true)
                .mode(0o640)
                .open(&self.path)
                .await?;
            f.write_all(line.as_bytes()).await?;
            // tokio écrit en tâche de fond : sans flush, write_all rend la main avant
            // l'écriture réelle (et avant de connaître une erreur comme « disque plein »).
            f.flush().await
        }
        .await;
        if let Err(e) = &res {
            tracing::error!(
                "audit : écriture dans {} impossible : {e}",
                self.path.display()
            );
        }
        res
    }
}

/// Identifiant d'appel : 8 octets aléatoires en hexadécimal.
pub fn new_id() -> String {
    let mut raw = [0u8; 8];
    if getrandom::fill(&mut raw).is_err() {
        // Sans aléa, l'horodatage suffit à distinguer les appels.
        raw = (jiff::Timestamp::now().as_nanosecond() as u64).to_be_bytes();
    }
    hex::encode(raw)
}

pub fn now() -> String {
    // UTC, RFC 3339, à la milliseconde : 2026-11-27T10:30:00.123Z
    jiff::Timestamp::now()
        .strftime("%Y-%m-%dT%H:%M:%S%.3fZ")
        .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn event<'a>(id: &'a str, outcome: &'a str) -> AuditEvent<'a> {
        AuditEvent {
            ts: now(),
            id,
            client: "client",
            ip: "203.0.113.10",
            tool: "run_command",
            command: Some("echo a\necho b"),
            workdir: Some("/"),
            outcome,
            reason: None,
            exit_code: None,
            timed_out: None,
            duration_ms: None,
        }
    }

    #[tokio::test]
    async fn appends_one_json_line_per_event_mode_0640() {
        let dir = std::env::temp_dir().join(format!("mcp-shell-audit-{}", new_id()));
        std::fs::create_dir(&dir).unwrap();
        let path = dir.join("audit.jsonl");
        let audit = Audit::new(path.clone());
        let id = new_id();
        audit.write(event(&id, "started")).await.unwrap();
        audit.write(event(&id, "executed")).await.unwrap();

        let text = std::fs::read_to_string(&path).unwrap();
        let lines: Vec<&str> = text.lines().collect();
        // Le retour ligne de la commande est échappé : une ligne par événement.
        assert_eq!(lines.len(), 2);
        for (line, outcome) in lines.iter().zip(["started", "executed"]) {
            let v: serde_json::Value = serde_json::from_str(line).unwrap();
            assert_eq!(v["id"], id.as_str());
            assert_eq!(v["outcome"], outcome);
            assert_eq!(v["command"], "echo a\necho b");
        }
        let mode = std::fs::metadata(&path).unwrap().permissions().mode();
        assert_eq!(mode & 0o007, 0, "journal lisible par tous : {mode:o}");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[tokio::test]
    async fn write_failure_is_reported() {
        let audit = Audit::new("/nonexistent/mcp-shell/audit.jsonl".into());
        assert!(audit.write(event("0", "started")).await.is_err());
    }

    #[test]
    fn timestamp_format() {
        let ts = now();
        let b = ts.as_bytes();
        assert_eq!(ts.len(), 24, "{ts}");
        assert!(ts.starts_with("20") && ts.ends_with('Z'), "{ts}");
        assert_eq!(
            (b[4], b[10], b[13], b[19]),
            (b'-', b'T', b':', b'.'),
            "{ts}"
        );
    }

    #[test]
    fn ids_are_distinct() {
        assert_ne!(new_id(), new_id());
        assert_eq!(new_id().len(), 16);
    }
}
