//! Politique d'exécution : liste blanche, liste noire, opérateurs shell.
//!
//! Bibliothèque partagée par `mcp-shell` (exécution locale) et `mcp-ssh-gateway`
//! (exécution par SSH) : un seul moteur, une seule suite de tests de contournement.
//!
//! Règles, dans l'ordre :
//! 1. la liste noire (`deny`) est testée sur la commande entière : un motif trouvé = refus ;
//! 2. hors `allow_all`, les caractères que la regex et le shell ne lisent pas de la même
//!    façon sont refusés (caractères de contrôle, espaces et chiffres non ASCII) ;
//! 3. hors `allow_all`, toute expansion du shell est refusée : `$(...)`, `` `...` ``,
//!    `<(...)`, `>(...)`, mais aussi `$VAR`, `${...}`, `$[...]` et `$'...'`. Un `$` n'est
//!    accepté qu'en fin de mot (`grep "erreur$"`) ;
//! 4. hors `allow_redirections`, les redirections `>` et `<` sont refusées ;
//! 5. la mise en arrière-plan (`&` seul, et `&>` que dash lit comme `&` puis `>`) est
//!    refusée : un processus détaché survivrait à la requête ;
//! 6. la commande est découpée sur `;` `&&` `||` `|` `|&` et retour ligne :
//!    CHAQUE segment doit correspondre entièrement à un motif de `allow`.
//!
//! Le découpage est volontairement naïf (il ignore les guillemets) : il ne peut que
//! rendre la vérification plus stricte, jamais plus permissive.
//!
//! Pourquoi refuser tout `$` : interdire `$(` ne suffit pas. bash exécute une commande
//! à partir d'une simple expansion de paramètre, par exemple `${x:=\$\(id\)}${x@P}`
//! (affectation puis expansion « invite ») ou `${HOME:x}` (indice évalué comme une
//! expression arithmétique, dont les indices de tableau sont eux-mêmes expansés).

use regex::Regex;

/// Règles d'un profil de commandes, telles qu'écrites dans la configuration.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Rules {
    /// Désactive la liste blanche : seule la liste noire s'applique.
    pub allow_all: bool,
    /// Autorise les redirections `>` et `<`.
    pub allow_redirections: bool,
    /// Regex des commandes autorisées (correspondance complète de chaque segment).
    pub allow: Vec<String>,
    /// Regex des motifs toujours refusés (recherche sur la commande entière).
    pub deny: Vec<String>,
}

/// Regex de configuration invalide.
#[derive(Debug)]
pub struct InvalidPattern {
    /// `allow` ou `deny`.
    pub list: &'static str,
    pub pattern: String,
    pub source: regex::Error,
}

impl std::fmt::Display for InvalidPattern {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "regex {} invalide : {}", self.list, self.pattern)
    }
}

impl std::error::Error for InvalidPattern {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        Some(&self.source)
    }
}

pub struct Policy {
    allow_all: bool,
    allow_redirections: bool,
    allow: Vec<Regex>,
    deny: Vec<Regex>,
    pub allow_src: Vec<String>,
    pub deny_src: Vec<String>,
}

impl Policy {
    pub fn new(rules: &Rules) -> Result<Self, InvalidPattern> {
        let compile = |list: &'static str, pattern: &str, anchored: bool| {
            let re = if anchored {
                Regex::new(&format!("^(?:{pattern})$"))
            } else {
                Regex::new(pattern)
            };
            re.map_err(|source| InvalidPattern {
                list,
                pattern: pattern.to_string(),
                source,
            })
        };
        let allow = rules
            .allow
            .iter()
            .map(|p| compile("allow", p, true))
            .collect::<Result<Vec<_>, _>>()?;
        let deny = rules
            .deny
            .iter()
            .map(|p| compile("deny", p, false))
            .collect::<Result<Vec<_>, _>>()?;
        Ok(Self {
            allow_all: rules.allow_all,
            allow_redirections: rules.allow_redirections,
            allow,
            deny,
            allow_src: rules.allow.clone(),
            deny_src: rules.deny.clone(),
        })
    }

    /// Vrai si la liste blanche est désactivée (`allow_all`).
    pub fn allows_everything(&self) -> bool {
        self.allow_all
    }

    /// Vrai si les redirections sont autorisées.
    pub fn allows_redirections(&self) -> bool {
        self.allow_redirections
    }

    /// Ok(()) si la commande est autorisée, sinon la raison du refus.
    pub fn check(&self, command: &str) -> std::result::Result<(), String> {
        // `raw` est ce que le shell recevra ; le contrôle des caractères porte dessus,
        // avant tout `trim` (qui retire aussi les espaces non ASCII).
        let raw = command;
        let command = command.trim();
        if command.is_empty() {
            return Err("commande vide".into());
        }
        if command.contains('\0') {
            return Err("caractère NUL interdit".into());
        }
        for (re, src) in self.deny.iter().zip(&self.deny_src) {
            if re.is_match(command) {
                return Err(format!("motif interdit (deny) : {src}"));
            }
        }
        if self.allow_all {
            return Ok(());
        }
        if let Some(c) = raw.chars().find(|c| is_ambiguous(*c)) {
            return Err(format!(
                "caractère interdit : U+{:04X} (contrôle, espace ou chiffre non ASCII)",
                c as u32
            ));
        }
        for sub in ["$(", "`", "<(", ">("] {
            if command.contains(sub) {
                return Err(format!("substitution interdite : {sub}"));
            }
        }
        if has_expansion(command) {
            return Err("expansion `$` interdite ($VAR, ${...}, $[...], $'...') : \
                 un `$` n'est accepté qu'en fin de mot"
                .into());
        }
        if !self.allow_redirections && (command.contains('>') || command.contains('<')) {
            return Err("redirections > < interdites (allow_redirections = false)".into());
        }
        for segment in split_segments(command)? {
            let seg = segment.trim();
            if seg.is_empty() {
                continue;
            }
            if !self.allow.iter().any(|re| re.is_match(seg)) {
                return Err(format!(
                    "segment non autorisé par la liste blanche : `{seg}`"
                ));
            }
        }
        Ok(())
    }
}

/// Caractères lus différemment par la regex et par le shell (ou par l'administrateur
/// qui relit le journal) : caractères de contrôle autres que tabulation et retour ligne,
/// espaces non ASCII (`\s` les accepte, le shell les colle au mot), chiffres non ASCII
/// (`\d` les accepte).
fn is_ambiguous(c: char) -> bool {
    (c.is_control() && !matches!(c, '\t' | '\n' | '\r'))
        || (!c.is_ascii() && (c.is_whitespace() || c.is_numeric()))
}

/// Vrai si la commande contient un `$` qui peut ouvrir une expansion, c'est-à-dire
/// suivi d'autre chose que la fin de la commande, un blanc ou `"`.
fn has_expansion(cmd: &str) -> bool {
    let mut chars = cmd.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '$' && !matches!(chars.peek(), None | Some(' ' | '\t' | '\n' | '\r' | '"')) {
            return true;
        }
    }
    false
}

/// Découpe sur `;` `&&` `||` `|` `|&` et retour ligne.
///
/// Un `&` qui suit `>` ou `<` (`2>&1`, `>&2`, `<&3`) fait partie d'une redirection :
/// ce n'est pas un séparateur. Tout autre `&` seul est une mise en arrière-plan,
/// refusée. C'est aussi le cas de `&>` : bash y lit une redirection, mais dash
/// (`/bin/sh` sous Debian) y lit `&` puis `>`.
fn split_segments(cmd: &str) -> std::result::Result<Vec<String>, String> {
    let chars: Vec<char> = cmd.chars().collect();
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        let next = chars.get(i + 1).copied();
        let prev = if i > 0 { Some(chars[i - 1]) } else { None };
        match c {
            ';' | '\n' | '\r' => out.push(std::mem::take(&mut cur)),
            '|' => {
                out.push(std::mem::take(&mut cur));
                // `||` (ou logique) et `|&` (tube stdout + stderr)
                if matches!(next, Some('|') | Some('&')) {
                    i += 1;
                }
            }
            '&' if next == Some('&') => {
                out.push(std::mem::take(&mut cur));
                i += 1;
            }
            '&' if matches!(prev, Some('>') | Some('<')) => cur.push(c),
            '&' if next == Some('>') => {
                return Err("`&>` interdit : écrire `> fichier 2>&1`".into());
            }
            '&' => return Err("mise en arrière-plan `&` interdite".into()),
            _ => cur.push(c),
        }
        i += 1;
    }
    out.push(cur);
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn policy(allow: &[&str], deny: &[&str], redirections: bool) -> Policy {
        let rules = Rules {
            allow_redirections: redirections,
            allow: allow.iter().map(|s| s.to_string()).collect(),
            deny: deny.iter().map(|s| s.to_string()).collect(),
            ..Rules::default()
        };
        Policy::new(&rules).unwrap()
    }

    #[test]
    fn allowlist_full_match() {
        let p = policy(&[r"pvesm status", r"df -h( \S+)?"], &[], false);
        assert!(p.check("pvesm status").is_ok());
        assert!(p.check("df -h /var").is_ok());
        assert!(p.check("pvesm status; rm -rf /").is_err());
        assert!(p.check("pvesm statusX").is_err());
    }

    #[test]
    fn pipes_each_segment_checked() {
        let p = policy(&[r"pct list", r"grep -i \w+"], &[], false);
        assert!(p.check("pct list | grep -i running").is_ok());
        assert!(p.check("pct list | sh").is_err());
        assert!(p.check("pct list && reboot").is_err());
    }

    #[test]
    fn substitutions_and_redirections() {
        let p = policy(&[r"echo .*"], &[], false);
        assert!(p.check("echo $(id)").is_err());
        assert!(p.check("echo `id`").is_err());
        assert!(p.check("echo x > /etc/passwd").is_err());
        let p = policy(&[r"journalctl .*"], &[], true);
        assert!(p.check("journalctl -u pveproxy 2>&1").is_ok());
    }

    #[test]
    fn deny_wins() {
        let p = policy(&[r".*"], &[r"\brm\b"], false);
        assert!(p.check("rm -rf /").is_err());
        assert!(p.check("ls").is_ok());
    }

    #[test]
    fn background_refused() {
        let p = policy(&[r"sleep \d+", r"hostname"], &[], false);
        assert!(p.check("sleep 3600 &").is_err());
        assert!(p.check("sleep 3600 & hostname").is_err());
        assert!(p.check("sleep 1 && hostname").is_ok());
        assert!(p.check("sleep 1 || hostname").is_ok());
    }

    #[test]
    fn redirection_ampersands_are_not_separators() {
        let p = policy(&[r"journalctl -u \w+( 2>&1)?", r"grep \w+"], &[], true);
        assert!(p.check("journalctl -u pveproxy 2>&1 | grep error").is_ok());
        assert!(p.check("journalctl -u pveproxy |& grep error").is_ok());
        assert_eq!(
            split_segments("a 2>&1 |& b && c || d; e").unwrap(),
            vec!["a 2>&1 ", " b ", " c ", " d", " e"]
        );
        assert!(split_segments("a >&2").is_ok());
        assert!(split_segments("a & b").is_err());
        // dash lit `a &> f` comme `a &` puis `> f` : refusé quel que soit le shell.
        assert!(split_segments("a &> f").is_err());
        assert!(split_segments("a &>> f").is_err());
    }

    #[test]
    fn parameter_expansion_refused() {
        // Motif volontairement large, comme `df -h( \S+)?` de l'ancienne config d'exemple.
        let p = policy(&[r"df -h( \S+)?", r"echo .*", r"grep \S+"], &[], false);
        // Exécution de commande sans `$(` : affectation puis expansion « invite ».
        assert!(p.check(r"df -h ${x:=\$\(id\)}${x@P}").is_err());
        // Indice de sous-chaîne évalué comme expression arithmétique.
        assert!(p.check(r"df -h ${x:=a[\$\(id\)]}${HOME:x}").is_err());
        // Ancienne syntaxe arithmétique de bash.
        assert!(p.check(r"df -h ${x:=a[\$\(id\)]}$[x]").is_err());
        // Variables, paramètres spéciaux, guillemets ANSI-C (octets arbitraires).
        for cmd in [
            "echo $HOME",
            "echo ${HOME}",
            "echo $1",
            "echo $?",
            "echo $$",
            "echo $@",
            "echo $_",
            r"grep $'\x2dre.'",
            "echo a$b",
            "echo $(id)",
        ] {
            assert!(p.check(cmd).is_err(), "aurait dû être refusée : {cmd}");
        }
        // Un `$` de fin de mot reste littéral pour le shell.
        assert!(p.check(r#"grep "erreur$""#).is_ok());
        assert!(p.check("grep erreur$").is_ok());
        assert!(p.check("echo 5$ de plus").is_ok());
        assert!(p.check("echo a$\necho b").is_ok());
    }

    #[test]
    fn ambiguous_characters_refused() {
        let p = policy(&[r"pct config \d+", r"hostname", r"echo .*"], &[], false);
        assert!(p.check("pct config 100").is_ok());
        // `\d` accepte les chiffres de toutes les écritures : pas la politique.
        assert!(p.check("pct config ١٢٣").is_err());
        // Espace insécable : pour le shell, il fait partie du nom de la commande.
        assert!(p.check("hostname\u{a0}").is_err());
        assert!(p.check("\u{a0}hostname").is_err());
        assert!(p.check("echo a\u{2028}b").is_err());
        // Séquences d'échappement de terminal, retour arrière.
        assert!(p.check("echo \u{1b}[2J").is_err());
        assert!(p.check("echo a\u{8}b").is_err());
        // Tabulation et lettres accentuées restent permises.
        assert!(p.check("echo été\tfini").is_ok());
        assert!(p.check("  hostname\t").is_ok());
    }

    #[test]
    fn allow_all_only_applies_deny() {
        let rules = Rules {
            allow_all: true,
            deny: vec![r"\brm\b".into()],
            ..Rules::default()
        };
        let p = Policy::new(&rules).unwrap();
        assert!(p
            .check("echo $HOME > /tmp/x & echo «\u{a0}fini\u{a0}»")
            .is_ok());
        assert!(p.check("rm -rf /").is_err());
        assert!(p.check("echo a\0b").is_err());
    }

    #[test]
    fn newlines_split() {
        let p = policy(&[r"hostname"], &[], false);
        assert!(p.check("hostname\nhostname").is_ok());
        assert!(p.check("hostname\nreboot").is_err());
        assert!(p.check("hostname\r\nreboot").is_err());
    }

    #[test]
    fn invalid_pattern_is_reported() {
        let rules = Rules {
            allow: vec!["ls".into(), "(".into()],
            ..Rules::default()
        };
        let err = Policy::new(&rules).err().expect("regex invalide acceptée");
        assert_eq!(err.list, "allow");
        assert_eq!(err.pattern, "(");
        assert_eq!(err.to_string(), "regex allow invalide : (");
    }
}
