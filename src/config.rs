//! Chargement et validation de la configuration TOML.

use anyhow::{bail, Context, Result};
use ipnet::IpNet;
use serde::Deserialize;
use std::{
    net::SocketAddr,
    path::{Path, PathBuf},
};

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Config {
    /// Adresse d'écoute, ex. "0.0.0.0:8443".
    pub listen: SocketAddr,
    /// Nom lisible du serveur, annoncé à l'agent (ex. "pve-opens").
    pub server_name: String,
    /// Valeurs acceptées pour l'en-tête Host (protection DNS rebinding).
    /// Liste vide = contrôle désactivé.
    #[serde(default)]
    pub allowed_hosts: Vec<String>,
    /// Réseaux autorisés à se connecter. Liste vide = toutes les IP.
    #[serde(default)]
    pub allowed_ips: Vec<IpNet>,
    /// Journal d'audit JSON lines.
    pub audit_log: PathBuf,
    /// Autorise le HTTP en clair quand [tls] est absent (derrière un reverse proxy local).
    #[serde(default)]
    pub allow_plain_http: bool,
    pub tls: Option<TlsConfig>,
    #[serde(default)]
    pub tokens: Vec<TokenConfig>,
    pub exec: ExecConfig,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TlsConfig {
    pub cert: PathBuf,
    pub key: PathBuf,
    /// Intervalle de rechargement du certificat (renouvellement Let's Encrypt sans redémarrage).
    #[serde(default = "default_reload")]
    pub reload_interval_secs: u64,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TokenConfig {
    /// Nom du client (apparaît dans l'audit).
    pub name: String,
    /// SHA-256 hexadécimal du jeton (généré par `mcp-shell gen-token`).
    pub sha256: String,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ExecConfig {
    #[serde(default = "default_shell")]
    pub shell: PathBuf,
    #[serde(default = "default_workdir")]
    pub workdir: PathBuf,
    #[serde(default = "default_path")]
    pub path: String,
    #[serde(default = "default_timeout")]
    pub default_timeout_secs: u64,
    #[serde(default = "default_max_timeout")]
    pub max_timeout_secs: u64,
    #[serde(default = "default_max_output")]
    pub max_output_bytes: usize,
    /// Désactive totalement la liste blanche. Dangereux : à réserver aux tests.
    #[serde(default)]
    pub allow_all: bool,
    /// Autorise les redirections > < >> (écriture/lecture de fichiers par le shell).
    #[serde(default)]
    pub allow_redirections: bool,
    /// Regex (correspondance complète, ancrage automatique) des commandes autorisées.
    #[serde(default)]
    pub allow: Vec<String>,
    /// Regex (recherche partielle) des motifs toujours refusés, prioritaires.
    #[serde(default)]
    pub deny: Vec<String>,
}

impl ExecConfig {
    /// Règles de filtrage de la section `[exec]`.
    pub fn rules(&self) -> mcp_shell_policy::Rules {
        mcp_shell_policy::Rules {
            allow_all: self.allow_all,
            allow_redirections: self.allow_redirections,
            allow: self.allow.clone(),
            deny: self.deny.clone(),
        }
    }
}

fn default_reload() -> u64 {
    3600
}
fn default_shell() -> PathBuf {
    "/bin/sh".into()
}
fn default_workdir() -> PathBuf {
    "/".into()
}
fn default_path() -> String {
    "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin".into()
}
fn default_timeout() -> u64 {
    60
}
fn default_max_timeout() -> u64 {
    600
}
fn default_max_output() -> usize {
    64 * 1024
}

impl Config {
    pub fn load(path: &Path) -> Result<Self> {
        let raw = std::fs::read_to_string(path)
            .with_context(|| format!("lecture de {}", path.display()))?;
        let cfg: Config =
            toml::from_str(&raw).with_context(|| format!("analyse de {}", path.display()))?;
        cfg.validate()?;
        check_permissions(path);
        Ok(cfg)
    }

    fn validate(&self) -> Result<()> {
        if self.tls.is_none() && !self.allow_plain_http {
            bail!(
                "pas de section [tls] : ajoutez-la, ou mettez allow_plain_http = true \
                   (uniquement derrière un reverse proxy qui écoute en local)"
            );
        }
        if self.tokens.is_empty() {
            bail!("aucun jeton [[tokens]] défini : personne ne pourrait se connecter");
        }
        for t in &self.tokens {
            let ok = t.sha256.len() == 64 && t.sha256.chars().all(|c| c.is_ascii_hexdigit());
            if !ok {
                bail!(
                    "jeton '{}' : sha256 doit faire 64 caractères hexadécimaux",
                    t.name
                );
            }
            if t.sha256.chars().all(|c| c == '0') {
                bail!(
                    "jeton '{}' : l'empreinte vaut encore 000…0 (valeur d'exemple). \
                       Lancez `mcp-shell gen-token` et collez la valeur sha256 affichée",
                    t.name
                );
            }
        }
        if !self.exec.allow_all && self.exec.allow.is_empty() {
            bail!(
                "[exec].allow est vide : aucune commande ne serait autorisée \
                   (ou allow_all = true, déconseillé)"
            );
        }
        if self.exec.default_timeout_secs == 0
            || self.exec.default_timeout_secs > self.exec.max_timeout_secs
        {
            bail!("[exec] : il faut 0 < default_timeout_secs <= max_timeout_secs");
        }
        if !self.exec.shell.is_absolute() || !self.exec.workdir.is_absolute() {
            bail!("[exec] : shell et workdir doivent être des chemins absolus");
        }
        Ok(())
    }
}

/// Avertit si la configuration peut être modifiée par quelqu'un d'autre que root.
///
/// Le cas qui compte : les commandes de l'agent tournent sous l'utilisateur du service.
/// Si cet utilisateur peut écrire le fichier (ou le remplacer, en écrivant dans son
/// répertoire), une commande autorisée peut élargir la liste blanche ou ajouter un jeton.
/// Droits attendus : fichier root:mcp-shell 0640, répertoire root:mcp-shell 0750.
fn check_permissions(path: &Path) {
    let euid = unsafe { libc::geteuid() };
    let egid = unsafe { libc::getegid() };
    let dir = path.parent().filter(|d| !d.as_os_str().is_empty());
    for target in std::iter::once(path).chain(dir) {
        if let Some(why) = writable_by(target, euid, egid) {
            tracing::warn!(
                "{} est modifiable par {why} : une commande pourrait élargir la liste blanche \
                 ou ajouter un jeton (attendu : propriétaire root, pas d'écriture pour le groupe)",
                target.display()
            );
        }
    }
}

/// Qui, hors root, peut écrire `path` : tout le monde, ou l'utilisateur `uid`/`gid`.
fn writable_by(path: &Path, uid: u32, gid: u32) -> Option<&'static str> {
    use std::os::unix::fs::MetadataExt;
    let meta = std::fs::metadata(path).ok()?;
    let mode = meta.mode();
    if mode & 0o002 != 0 {
        Some("tous les utilisateurs")
    } else if uid != 0
        && ((meta.uid() == uid && mode & 0o200 != 0) || (meta.gid() == gid && mode & 0o020 != 0))
    {
        Some("l'utilisateur du service")
    } else {
        None
    }
}

#[cfg(test)]
impl ExecConfig {
    /// Configuration minimale pour les tests unitaires.
    pub fn for_tests() -> Self {
        Self {
            shell: "/bin/sh".into(),
            workdir: "/".into(),
            path: default_path(),
            default_timeout_secs: 10,
            max_timeout_secs: 10,
            max_output_bytes: 1024,
            allow_all: false,
            allow_redirections: false,
            allow: Vec::new(),
            deny: Vec::new(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{MetadataExt, PermissionsExt};

    #[test]
    fn detects_who_can_write_the_config() {
        let path = std::env::temp_dir().join(format!("mcp-shell-cfg-{}", std::process::id()));
        std::fs::write(&path, "x").unwrap();
        let meta = std::fs::metadata(&path).unwrap();
        let (owner, group) = (meta.uid(), meta.gid());
        let chmod =
            |m| std::fs::set_permissions(&path, std::fs::Permissions::from_mode(m)).unwrap();
        // Un autre utilisateur non root, d'un autre groupe.
        let (other, other_group) = (owner + 4242, group + 4242);

        chmod(0o640);
        assert_eq!(writable_by(&path, other, other_group), None);
        assert_eq!(writable_by(&path, other, group), None);
        // Le service tourne sous le propriétaire du fichier.
        if owner != 0 {
            assert_eq!(
                writable_by(&path, owner, group),
                Some("l'utilisateur du service")
            );
        }
        // root peut toujours écrire : rien à signaler.
        assert_eq!(writable_by(&path, 0, 0), None);

        chmod(0o660);
        assert_eq!(
            writable_by(&path, other, group),
            Some("l'utilisateur du service")
        );
        assert_eq!(writable_by(&path, other, other_group), None);

        chmod(0o646);
        assert_eq!(
            writable_by(&path, other, other_group),
            Some("tous les utilisateurs")
        );

        std::fs::remove_file(&path).unwrap();
    }
}
