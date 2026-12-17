mod audit;
mod auth;
mod config;
mod exec;
mod tools;

use anyhow::{Context, Result};
use axum::{middleware, routing::get, Router};
use axum_server::{
    tls_rustls::{RustlsAcceptor, RustlsConfig},
    Handle,
};
use clap::{Parser, Subcommand};
use hyper_util::{
    rt::{TokioExecutor, TokioTimer},
    server::conn::auto::Builder,
};
use mcp_shell_policy::Policy;
use rmcp::transport::streamable_http_server::{
    session::local::LocalSessionManager, StreamableHttpServerConfig, StreamableHttpService,
};
use std::{net::SocketAddr, path::PathBuf, sync::Arc, time::Duration};

/// Délai accordé à un client pour envoyer les en-têtes d'une requête. Sans lui, une
/// connexion muette resterait ouverte indéfiniment, avant même l'authentification.
const HEADER_READ_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Parser)]
#[command(
    name = "mcp-shell",
    version,
    about = "Serveur MCP d'exécution shell sous liste blanche (HTTP streamable, TLS, jetons)"
)]
struct Cli {
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// Démarre le serveur.
    Serve {
        #[arg(short, long, default_value = "/etc/mcp-shell/config.toml")]
        config: PathBuf,
    },
    /// Génère un jeton et son empreinte SHA-256 à coller dans la configuration.
    GenToken,
    /// Valide la configuration, et teste éventuellement une commande contre la politique.
    Check {
        #[arg(short, long, default_value = "/etc/mcp-shell/config.toml")]
        config: PathBuf,
        /// Commande à tester (sans l'exécuter).
        #[arg(long)]
        command: Option<String>,
    },
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "mcp_shell=info,warn".into()),
        )
        .with_target(false)
        .init();

    match Cli::parse().cmd {
        Cmd::GenToken => {
            let (token, hash) = auth::generate_token()?;
            println!("Jeton (à donner au client, ne sera plus affiché) :\n  {token}\n");
            println!("À ajouter dans la configuration :\n[[tokens]]\nname = \"paperclip\"\nsha256 = \"{hash}\"");
            Ok(())
        }
        Cmd::Check { config, command } => {
            let cfg = config::Config::load(&config)?;
            let policy = Policy::new(&cfg.exec.rules())?;
            println!("Configuration valide : {}", config.display());
            if let Some(c) = command {
                match policy.check(&c) {
                    Ok(()) => println!("AUTORISÉE : {c}"),
                    Err(r) => {
                        println!("REFUSÉE : {c}\n  raison : {r}");
                        std::process::exit(2);
                    }
                }
            }
            Ok(())
        }
        Cmd::Serve { config } => serve(config).await,
    }
}

async fn serve(config_path: PathBuf) -> Result<()> {
    // Les commandes de l'agent tournent sous le même utilisateur que ce processus.
    // Non « dumpable », sa mémoire (jetons des requêtes en cours, clé TLS) n'est plus
    // lisible par elles via /proc/<pid>/mem ou ptrace, et il ne produit pas de core.
    // L'attribut est remis à zéro par execve : les commandes ne sont pas concernées.
    unsafe { libc::prctl(libc::PR_SET_DUMPABLE, 0, 0, 0, 0) };

    let cfg = config::Config::load(&config_path)?;
    let policy = Policy::new(&cfg.exec.rules())?;
    let auth_state = Arc::new(auth::AuthState::new(&cfg.tokens, cfg.allowed_ips.clone())?);

    if cfg.exec.allow_all {
        tracing::warn!("allow_all = true : TOUTE commande est acceptée (hors liste deny)");
    }
    if unsafe { libc::geteuid() } == 0 {
        tracing::warn!("le service tourne en root : utilisez un utilisateur dédié et sudoers");
    }

    let hostname = std::fs::read_to_string("/proc/sys/kernel/hostname")
        .map(|s| s.trim().to_string())
        .unwrap_or_else(|_| "inconnu".into());

    let shared = Arc::new(tools::Shared {
        server_name: cfg.server_name.clone(),
        hostname,
        exec: cfg.exec,
        policy,
        audit: audit::Audit::new(cfg.audit_log.clone()),
    });

    let mut http_cfg = StreamableHttpServerConfig::default();
    http_cfg = if cfg.allowed_hosts.is_empty() {
        http_cfg.disable_allowed_hosts()
    } else {
        http_cfg.with_allowed_hosts(cfg.allowed_hosts.clone())
    };

    let svc_shared = shared.clone();
    let mcp = StreamableHttpService::new(
        move || Ok(tools::ShellServer::new(svc_shared.clone())),
        LocalSessionManager::default().into(),
        http_cfg,
    );

    // /health est sans jeton (supervision), mais derrière le filtre IP comme le reste :
    // le filtre est appliqué à l'acceptation de la connexion (auth::IpFilter).
    let app = Router::new()
        .nest_service("/mcp", mcp)
        .layer(middleware::from_fn_with_state(auth_state, auth::middleware))
        .route("/health", get(|| async { "ok\n" }));
    let ip_filter = auth::IpFilter::new(cfg.allowed_ips.clone());
    let make = app.into_make_service_with_connect_info::<SocketAddr>();

    let handle = Handle::new();
    tokio::spawn(shutdown_on_signal(handle.clone()));

    match &cfg.tls {
        Some(tls) => {
            // rustls >= 0.23.48 marque le fournisseur ring comme déprécié (pas d'échange
            // de clés post-quantique). Il reste sûr et maintenu ; aws-lc-rs imposerait une
            // chaîne de compilation C pour la cible musl statique.
            #[allow(deprecated)]
            let provider = rustls::crypto::ring::default_provider();
            let _ = provider.install_default();
            let rustls_cfg = RustlsConfig::from_pem_file(&tls.cert, &tls.key)
                .await
                .with_context(|| {
                    format!(
                        "chargement TLS ({} / {})",
                        tls.cert.display(),
                        tls.key.display()
                    )
                })?;
            tokio::spawn(reload_tls(
                rustls_cfg.clone(),
                tls.cert.clone(),
                tls.key.clone(),
                Duration::from_secs(tls.reload_interval_secs.max(60)),
            ));
            tracing::info!("écoute HTTPS sur {} (endpoint /mcp)", cfg.listen);
            // Le filtre IP passe avant la négociation TLS.
            let mut server = axum_server::bind(cfg.listen)
                .acceptor(RustlsAcceptor::new(rustls_cfg).acceptor(ip_filter))
                .handle(handle);
            limit_header_read(server.http_builder());
            server.serve(make).await?;
        }
        None => {
            if cfg.listen.ip().is_loopback() {
                tracing::warn!(
                    "écoute en HTTP clair sur {} : à réserver à un reverse proxy local",
                    cfg.listen
                );
            } else {
                tracing::warn!(
                    "écoute en HTTP clair sur {} (adresse non locale) : les jetons et les \
                     commandes circulent EN CLAIR sur le réseau. Écoutez sur 127.0.0.1 \
                     derrière un reverse proxy, ou ajoutez [tls]",
                    cfg.listen
                );
            }
            let mut server = axum_server::bind(cfg.listen)
                .acceptor(ip_filter)
                .handle(handle);
            limit_header_read(server.http_builder());
            server.serve(make).await?;
        }
    }
    Ok(())
}

fn limit_header_read(builder: &mut Builder<TokioExecutor>) {
    builder
        .http1()
        .timer(TokioTimer::new())
        .header_read_timeout(HEADER_READ_TIMEOUT);
}

async fn reload_tls(cfg: RustlsConfig, cert: PathBuf, key: PathBuf, every: Duration) {
    let mtime = |p: &PathBuf| std::fs::metadata(p).and_then(|m| m.modified()).ok();
    let mut last = (mtime(&cert), mtime(&key));
    loop {
        tokio::time::sleep(every).await;
        let now = (mtime(&cert), mtime(&key));
        if now != last {
            match cfg.reload_from_pem_file(&cert, &key).await {
                Ok(()) => {
                    tracing::info!("certificat TLS rechargé");
                    last = now;
                }
                Err(e) => tracing::error!("rechargement TLS impossible : {e}"),
            }
        }
    }
}

async fn shutdown_on_signal(handle: Handle<SocketAddr>) {
    use tokio::signal::unix::{signal, SignalKind};
    let mut term = signal(SignalKind::terminate()).expect("signal SIGTERM");
    tokio::select! {
        _ = term.recv() => {},
        _ = tokio::signal::ctrl_c() => {},
    }
    tracing::info!("arrêt demandé");
    handle.graceful_shutdown(Some(Duration::from_secs(10)));
}
