//! Who is where on the tailnet, from the installed `tailscale` CLI.

use serde::Deserialize;
use std::io::Read;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

#[derive(Deserialize)]
pub struct Status {
    #[serde(rename = "Self")]
    pub this: Node,
    #[serde(rename = "Peer", default, deserialize_with = "or_none")]
    pub peers: std::collections::HashMap<String, Node>,
    #[serde(rename = "CurrentTailnet", default)]
    tailnet: Option<Tailnet>,
}

/// Tailscale writes a map or a list it has nothing in (no peers yet) as null.
fn or_none<'de, D: serde::Deserializer<'de>, T: Default + Deserialize<'de>>(d: D) -> Result<T, D::Error> {
    Ok(Option::<T>::deserialize(d)?.unwrap_or_default())
}

#[derive(Deserialize)]
struct Tailnet {
    #[serde(rename = "MagicDNSSuffix", default)]
    suffix: String,
}

#[derive(Deserialize)]
pub struct Node {
    #[serde(rename = "ID", default)]
    pub id: String,
    #[serde(rename = "DNSName", default)]
    pub dns_name: String,
    #[serde(rename = "TailscaleIPs", default, deserialize_with = "or_none")]
    pub ips: Vec<String>,
    #[serde(rename = "CurAddr", default)]
    pub cur_addr: String,
    /// Whose it is, as Tailscale numbers its users; a tagged machine is nobody's.
    #[serde(rename = "UserID", default)]
    pub user: i64,
    #[serde(rename = "Tags", default)]
    pub tags: Option<Vec<String>>,
    #[serde(rename = "Online", default)]
    pub online: bool,
}

/// This machine's user's other machines that are online, by name and address: the ones a key of that user's
/// may be kept on. None of them where this machine is tagged (it is then nobody's).
pub fn own_machines(status: &Status) -> Vec<(String, Ipv4Addr)> {
    let tagged = |node: &Node| node.tags.as_ref().is_some_and(|tags| !tags.is_empty());
    if status.this.user == 0 || tagged(&status.this) { return Vec::new(); }
    let mut found: Vec<(String, Ipv4Addr)> = status.peers.values()
        .filter(|p| p.online && p.user == status.this.user && !tagged(p))
        .filter_map(|p| Some((p.dns_name.trim_end_matches('.').to_string(), p.ips.iter().find_map(|a| a.parse().ok())?)))
        .filter(|(name, _)| !name.is_empty())
        .collect();
    found.sort();
    found
}

/// Whether `peer` asks this machine by itself which devices it signs for: it does where both are one user's, untagged.
pub fn asks_by_itself(status: &Status, peer: &Peer) -> bool {
    let tagged = |node: &Node| node.tags.as_ref().is_some_and(|tags| !tags.is_empty());
    status.this.user != 0 && !tagged(&status.this)
        && status.peers.values().any(|node| node.id == peer.id && node.user == status.this.user && !tagged(node))
}

/// A peer by its Tailscale name.
pub struct Peer {
    /// Tailscale's lasting id for it; empty when it was given by address.
    pub id: String,
    pub ip: Ipv4Addr,
    pub dns: String,
    /// Its address on this LAN when Tailscale talks to it directly there; None when relayed or IPv6.
    pub lan: Option<Ipv4Addr>,
}

impl Peer {
    /// Still the machine `earlier` was: an address can pass to another while this waits.
    pub fn is(&self, earlier: &Peer) -> bool {
        !self.id.is_empty() && self.id == earlier.id && self.ip == earlier.ip
    }
}

/// The first label of a Tailscale DNS name.
pub fn short(dns: &str) -> &str {
    dns.split('.').next().unwrap_or(dns)
}

/// The CLI: `tailscale` in PATH, else where the App Store app (macOS) or the installer (Windows) puts it.
fn exe() -> std::path::PathBuf {
    let mut candidates = vec![std::path::PathBuf::from("tailscale")];
    if cfg!(target_os = "macos") {
        candidates.extend(["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"].map(Into::into));
    }
    if let Some(programs) = std::env::var_os("ProgramFiles").filter(|_| cfg!(windows)) {
        candidates.push(std::path::Path::new(&programs).join("Tailscale").join("tailscale.exe"));
    }
    let in_path = |p: &std::path::Path| std::env::var_os("PATH").is_some_and(|v| std::env::split_paths(&v).any(|d| d.join(p).is_file()));
    candidates.iter().find(|p| p.is_absolute() && p.exists() || in_path(p)).cloned().unwrap_or_else(|| candidates[0].clone())
}

fn command() -> Command {
    let mut command = Command::new(exe());
    // Not handed what opens a pairing: it has no use for it.
    command.env_remove("ROAMRUNCTL_PASSPHRASE");
    if let Some(term) = term(std::env::var_os("TERM")) {
        command.env("TERM", term);
    }
    command
}

/// The TERM to give Tailscale where this process has none. Tailscale.app's binary is the GUI and the CLI in
/// one: with none of TERM, TERM_PROGRAM and SHLVL (as from an MCP client that is an app, or launchd) it takes
/// itself for the GUI, prints that the GUI failed to start and exits 0.
fn term(current: Option<std::ffi::OsString>) -> Option<&'static str> {
    current.is_none_or(|term| term.is_empty()).then_some("dumb")
}

/// What Tailscale printed where it isn't JSON, rather than where parsing it stopped.
fn unreadable(what: &str, out: &str, e: serde_json::Error) -> String {
    let said = out.trim();
    if said.starts_with('{') {
        return format!("tailscale {what} wasn't readable ({e})");
    }
    if said.is_empty() {
        return format!("tailscale {what} printed nothing");
    }
    format!("tailscale {what} printed something other than JSON: {}", said.chars().take(200).collect::<String>())
}

fn run(args: &[&str]) -> Result<String, String> {
    let out = command().args(args).output().map_err(|e| format!("tailscale isn't installed here ({e})"))?;
    if !out.status.success() {
        return Err(format!("tailscale {}: {}", args[0], String::from_utf8_lossy(&out.stderr).trim()));
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

/// The same, given `within` to answer: what waits on it (a request) isn't held by a Tailscale that hangs. Not
/// given this process's input, which is `mcp`'s requests over stdio.
fn run_within(args: &[&str], within: Duration) -> Result<String, String> {
    answered_within(command().args(args), args[0], within)
}

fn answered_within(command: &mut Command, what: &str, within: Duration) -> Result<String, String> {
    let mut child = command.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped())
        .spawn().map_err(|e| format!("tailscale isn't installed here ({e})"))?;
    let out = Kept::from(child.stdout.take().ok_or("tailscale gave no output")?);
    let said = Kept::from(child.stderr.take().ok_or("tailscale gave no output")?);
    let until = Instant::now() + within;
    loop {
        if let Some(status) = child.try_wait().map_err(|e| e.to_string())? {
            // Its pipes end with it, unless a child of it (a wrapper script's) holds them: waited on briefly.
            let by = Instant::now() + AFTER_IT;
            let (out, said) = (out.by(by), said.by(by));
            return if status.success() { Ok(out) } else { Err(format!("tailscale {what}: {}", said.trim())) };
        }
        if Instant::now() >= until {
            let _ = child.kill();
            let _ = child.wait();
            // What it printed before, on either (`serve` says there what it waits for).
            let by = Instant::now() + AFTER_IT;
            let out = format!("{}\n{}", out.by(by), said.by(by));
            let out = out.trim();
            return Err(format!("tailscale {what} didn't answer in {} s{}", within.as_secs(), if out.is_empty() { String::new() } else { format!(": {}", out.chars().take(500).collect::<String>()) }));
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// How long a pipe is waited on to end once what wrote to it ended (or was killed).
const AFTER_IT: Duration = Duration::from_millis(500);

/// What a pipe gave, kept as it comes (not only at its end, which a child holding it may put off), and its end.
struct Kept { text: std::sync::Arc<std::sync::Mutex<Vec<u8>>>, ended: std::sync::mpsc::Receiver<()> }

impl Kept {
    fn from(mut pipe: impl Read + Send + 'static) -> Kept {
        let (text, (end, ended)) = (std::sync::Arc::new(std::sync::Mutex::new(Vec::new())), std::sync::mpsc::channel());
        let into = text.clone();
        std::thread::spawn(move || {
            let mut chunk = [0u8; 4096];
            while let Ok(n @ 1..) = pipe.read(&mut chunk) { into.lock().unwrap_or_else(|e| e.into_inner()).extend_from_slice(&chunk[..n]) }
            let _ = end.send(());
        });
        Kept { text, ended }
    }

    /// What it gave by its end, or by `until`.
    fn by(&self, until: Instant) -> String {
        let _ = self.ended.recv_timeout(until.saturating_duration_since(Instant::now()));
        String::from_utf8_lossy(&self.text.lock().unwrap_or_else(|e| e.into_inner())).into_owned()
    }
}

/// Who is at a tailnet address, as `tailscale whois --json` says: what `mcp --http` lets a caller in by.
#[derive(Deserialize, Default)]
pub struct Whois {
    #[serde(rename = "Node", default)]
    pub node: WhoisNode,
    #[serde(rename = "UserProfile", default)]
    pub user: WhoisUser,
}

#[derive(Deserialize, Default)]
pub struct WhoisNode {
    /// What `Status`'s nodes call `ID`.
    #[serde(rename = "StableID", default)]
    pub id: String,
    #[serde(rename = "Tags", default)]
    pub tags: Option<Vec<String>>,
    /// Set on a machine shared into this tailnet from another: the user who shared it.
    #[serde(rename = "Sharer", default)]
    pub sharer: i64,
}

#[derive(Deserialize, Default)]
pub struct WhoisUser {
    #[serde(rename = "LoginName", default)]
    pub login: String,
}

/// HTTPS on the tailnet at `https` (Tailscale's certificate for this machine's name), handed to `target` on this
/// machine, in the background: refused where something is served at that port already.
/// Where HTTPS isn't turned on for the tailnet, `tailscale serve` says so on its output and may wait for it: it is
/// held to SERVE_WITHIN, and the port is looked for in its status afterwards.
/// Taken as served by this only where the port hands on to `target`: another's, set up meanwhile, is neither
/// taken for it nor taken off. Gives the port's part of the status as this left it, for `serve_https_off_as_left`.
pub fn serve_https(https: u16, target: &str) -> Result<serde_json::Value, String> {
    serve_port_free(&run_within(&["serve", "status", "--json"], SERVE_WITHIN)?, https)?;
    let said = run_within(&["serve", "--bg", "--yes", &format!("--https={https}"), target], SERVE_WITHIN);
    let status = run_within(&["serve", "status", "--json"], SERVE_WITHIN);
    let ours = status.clone().and_then(|out| handed_to(&out, https, target));
    let need = "HTTPS certificates may need turning on for the tailnet (the admin console's DNS page)";
    match (said, ours) {
        // Another path set at view's name meanwhile: `off` would take it too, so neither is taken.
        (Ok(_), Ok(true)) if !handed_alone(&status.clone()?, https, target)? => Err(format!("port {https} was given another path too as view served it: left as it is (`tailscale serve status`; only if nothing else is wanted at port {https}, `tailscale serve --https={https} off` removes every path there)")),
        (Ok(_), Ok(true)) => at_port(&status?, https),
        (Ok(said), Ok(false)) => Err(format!("tailscale serve didn't serve port {https} for view{}; {need}", if said.trim().is_empty() { String::new() } else { format!(": {}", said.trim()) })),
        // Served, as serve said, and its status not readable: taken off, not left for the next start to find.
        (Ok(_), Err(why)) => { let _ = serve_https_off(https); Err(why) }
        (Err(why), ours) => {
            if ours == Ok(true) { let _ = serve_https_off(https); }
            Err(format!("{why}; {need}"))
        }
    }
}

/// Whether `tailscale serve status --json` has the port hand on to `target` (each name it serves it at).
fn handed_to(out: &str, https: u16, target: &str) -> Result<bool, String> {
    if !served(out, https)? { return Ok(false) }
    let status: serde_json::Value = serde_json::from_str(out).map_err(|e| unreadable("serve status", out, e))?;
    let suffix = format!(":{https}");
    let ours = status["Web"].as_object().is_some_and(|web| web.iter().any(|(at, site)| {
        at.ends_with(&suffix) && site["Handlers"].as_object().is_some_and(|handlers| handlers.values().any(|h| h["Proxy"].as_str() == Some(target)))
    }));
    Ok(ours)
}

/// Whether each name the port hands on to `target` at serves only `/` there (a name the machine had before may be
/// listed at the port too, with what it served then).
fn handed_alone(out: &str, https: u16, target: &str) -> Result<bool, String> {
    let status: serde_json::Value = serde_json::from_str(out).map_err(|e| unreadable("serve status", out, e))?;
    let suffix = format!(":{https}");
    Ok(status["Web"].as_object().into_iter().flatten()
        .filter(|(at, _)| at.ends_with(&suffix))
        .filter_map(|(_, site)| site["Handlers"].as_object())
        .filter(|handlers| handlers.values().any(|h| h["Proxy"].as_str() == Some(target)))
        .all(|handlers| handlers.len() == 1 && handlers.contains_key("/")))
}

/// The port's part of `tailscale serve status --json`: its TCP entry, and what each name serves at it and lets
/// Funnel reach.
fn at_port(out: &str, https: u16) -> Result<serde_json::Value, String> {
    let status: serde_json::Value = serde_json::from_str(out).map_err(|e| unreadable("serve status", out, e))?;
    let suffix = format!(":{https}");
    let of = |key: &str| -> serde_json::Map<String, serde_json::Value> {
        status[key].as_object().into_iter().flatten().filter(|(at, _)| at.ends_with(&suffix)).map(|(at, v)| (at.clone(), v.clone())).collect()
    };
    Ok(serde_json::json!({ "TCP": status["TCP"][https.to_string()], "Web": of("Web"), "AllowFunnel": of("AllowFunnel") }))
}

/// How long `tailscale serve --bg` gets: it answers at once where it can serve.
const SERVE_WITHIN: Duration = Duration::from_secs(20);

fn serve_port_free(out: &str, https: u16) -> Result<(), String> {
    if served(out, https)? { return Err(format!("port {https} is served already (tailscale serve status): pick another for --https. If it shows only a proxy to http://127.0.0.1:… there, left by a view that was killed, `tailscale serve --https={https} off` takes it off")) }
    Ok(())
}

/// Whether `tailscale serve status --json` lists that port.
fn served(out: &str, https: u16) -> Result<bool, String> {
    let status: serde_json::Value = serde_json::from_str(out).map_err(|e| unreadable("serve status", out, e))?;
    if !status.is_object() { return Err("tailscale serve status wasn't an object".into()) }
    Ok(!status["TCP"][https.to_string()].is_null())
}

/// That HTTPS port no longer served; the rest of `tailscale serve` as it is. Bounded: Ctrl-C waits on it.
pub fn serve_https_off(https: u16) -> Result<(), String> {
    run_within(&["serve", &format!("--https={https}"), "off"], SERVE_WITHIN).map(|_| ())
}

/// The same, only while the port is as `serve_https` left it (`left`): anything set there since (another path,
/// another app, the machine renamed) is left as it is, and false said. `off` takes the whole port.
pub fn serve_https_off_as_left(https: u16, left: &serde_json::Value) -> Result<bool, String> {
    if at_port(&run_within(&["serve", "status", "--json"], SERVE_WITHIN)?, https)? == *left { serve_https_off(https).map(|_| true) } else { Ok(false) }
}

/// Who is at `ip`, with five seconds for Tailscale to say.
pub fn whois(ip: IpAddr) -> Result<Whois, String> {
    let out = run_within(&["whois", "--json", &ip.to_string()], Duration::from_secs(5))?;
    serde_json::from_str(&out).map_err(|e| unreadable("whois", &out, e))
}

/// With ten seconds to answer: a listener asks it for each connection, and a signature for each one made.
pub fn status() -> Result<Status, String> {
    status_from(&run_within(&["status", "--json"], Duration::from_secs(10))?)
}

/// Its state read first: signed out or stopped, the rest of it may be anything (Self too).
fn status_from(out: &str) -> Result<Status, String> {
    #[derive(Deserialize)]
    struct State { #[serde(rename = "BackendState", default)] backend_state: String }
    if let Some(problem) = serde_json::from_str::<State>(out).ok().and_then(|s| state_problem(&s.backend_state)) {
        return Err(problem);
    }
    serde_json::from_str(out).map_err(|e| unreadable("status", out, e))
}

/// None while Tailscale is up (or too old to say); else what to do.
pub fn state_problem(state: &str) -> Option<String> {
    match state {
        "" | "Running" => None,
        "NeedsLogin" => Some("Tailscale here isn't signed in: `tailscale up`".into()),
        "Stopped" => Some("Tailscale here is disconnected: `tailscale up`".into()),
        other => Some(format!("Tailscale here isn't ready ({other})")),
    }
}

/// The peer a person means by `name`: its whole Tailscale name, or the first label of one in this
/// tailnet. Never the name a device gives itself, and never a guess between two (as RoamRun does).
pub fn peer(status: &Status, name: &str) -> Result<Peer, String> {
    let (node, mut peer) = found(status, name)?;
    peer.lan = if node.cur_addr.is_empty() {
        // Nothing talked to it lately: a ping says which way packets go.
        let pong = run(&["ping", "-c", "3", "--timeout", "3s", "--until-direct=false", &peer.ip.to_string()]).unwrap_or_default();
        pinged(&pong)
    } else {
        direct(&node.cur_addr)
    };
    Ok(peer)
}

/// The same, where only who it is matters: nothing is asked of the network for where it is.
pub fn known(status: &Status, name: &str) -> Result<Peer, String> {
    found(status, name).map(|(_, peer)| peer)
}

fn found<'a>(status: &'a Status, name: &str) -> Result<(&'a Node, Peer), String> {
    let want = name.trim_end_matches('.').to_lowercase();
    // An older Tailscale doesn't say its tailnet's suffix: this machine's own name has it.
    let own = status.this.dns_name.trim_end_matches('.').split_once('.').map_or("", |(_, rest)| rest);
    let suffix = status.tailnet.as_ref().map(|t| t.suffix.trim_matches('.')).filter(|s| !s.is_empty()).unwrap_or(own).to_lowercase();
    let mut found: Vec<&Node> = status
        .peers
        .values()
        .filter(|p| {
            let dns = p.dns_name.trim_end_matches('.').to_lowercase();
            !dns.is_empty() && (want == dns || !suffix.is_empty() && dns == format!("{want}.{suffix}"))
        })
        .collect();
    let node = match found.len() {
        0 => return Err(format!("no peer named {name} on this tailnet (its Tailscale name, as `tailscale status` lists it)")),
        1 => found.remove(0),
        _ => {
            let mut names: Vec<&str> = found.iter().map(|p| p.dns_name.trim_end_matches('.')).collect();
            names.sort();
            return Err(format!("{name} is more than one peer: {}", names.join(", ")));
        }
    };
    let ip = node
        .ips
        .iter()
        .find_map(|a| a.parse::<Ipv4Addr>().ok())
        .ok_or(format!("{name} has no IPv4 address on the tailnet"))?;
    let dns = node.dns_name.trim_end_matches('.').to_string();
    Ok((node, Peer { id: node.id.clone(), ip, dns, lan: None }))
}

/// The host of a direct "ip:port" endpoint; None for IPv6.
pub fn direct(endpoint: &str) -> Option<Ipv4Addr> {
    match endpoint.parse::<SocketAddr>().ok()? {
        SocketAddr::V4(a) => Some(*a.ip()),
        SocketAddr::V6(_) => None,
    }
}

/// The direct endpoint a `tailscale ping` reports ("via 192.168.0.19:41641 in 3ms"); None via DERP or IPv6.
pub fn pinged(output: &str) -> Option<Ipv4Addr> {
    output.lines().find_map(|line| {
        let via = line.split(" via ").nth(1)?.split_whitespace().next()?;
        direct(via)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn a_hung_tailscale_behind_a_wrapper_still_times_out() {
        // A script that doesn't exec it: the kill ends the shell, its child keeps the output open.
        let began = Instant::now();
        let said = answered_within(Command::new("/bin/sh").args(["-c", "echo started; /bin/sleep 10; true"]), "whois", Duration::from_millis(300));
        assert!(said.as_ref().is_err_and(|why| why.starts_with("tailscale whois didn't answer")), "{said:?}");
        assert!(began.elapsed() < Duration::from_secs(3), "{:?}", began.elapsed());
    }

    #[cfg(unix)]
    #[test]
    fn what_tailscale_printed_before_it_hung_is_said() {
        // Also where a child of the wrapper holds the output open after the kill.
        for script in ["echo enable HTTPS first; exec /bin/sleep 10", "echo enable HTTPS first; /bin/sleep 10; true", "echo enable HTTPS first >&2; /bin/sleep 10; true"] {
            let said = answered_within(Command::new("/bin/sh").args(["-c", script]), "serve", Duration::from_millis(300));
            assert!(said.as_ref().is_err_and(|why| why.contains("enable HTTPS first")), "{script}: {said:?}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn a_wrapper_that_ended_isnt_waited_on_for_a_child_holding_its_output() {
        // Both pipes held, or only the one whose text isn't used: not waited on for the time it was given.
        for script in ["echo answered; /bin/sleep 5 & exit 0", "echo answered; /bin/sleep 5 >/dev/null & exit 0"] {
            let began = Instant::now();
            let said = answered_within(Command::new("/bin/sh").args(["-c", script]), "status", Duration::from_secs(3));
            assert_eq!(said.as_deref().map(str::trim), Ok("answered"), "{script}");
            assert!(began.elapsed() < Duration::from_millis(1500), "{script}: {:?}", began.elapsed());
        }
    }

    #[test]
    fn tailscale_is_given_a_term_only_where_there_is_none() {
        assert_eq!(term(None), Some("dumb"));
        assert_eq!(term(Some("".into())), Some("dumb"));
        assert_eq!(term(Some("xterm-256color".into())), None);
    }

    /// What Tailscale.app's binary printed, started as the GUI from an app (seen with 1.104.4): said as it is.
    #[test]
    fn what_tailscale_printed_instead_of_json_is_said() {
        let gui = "The Tailscale GUI failed to start: The operation couldn’t be completed. (Tailscale.CLIError error 3.)\n";
        let why = status_from(gui).err().unwrap();
        assert!(why.contains("other than JSON") && why.contains("The Tailscale GUI failed to start"), "{why}");
        assert!(status_from("").err().unwrap().contains("printed nothing"));
        assert!(status_from(r#"{"Self": 3}"#).err().unwrap().contains("wasn't readable"));
        let long = "x".repeat(1000);
        assert!(status_from(&long).err().unwrap().len() < 300);
    }

    #[test]
    fn only_this_users_own_machines_that_are_online_are_asked() {
        let status = |me: &str| -> Status { serde_json::from_str(&format!(r#"{{"Self":{{"ID":"me","DNSName":"box.tail.ts.net.","TailscaleIPs":["100.64.0.1"],"UserID":7{me}}},"Peer":{{
            "a":{{"ID":"a","DNSName":"laptop.tail.ts.net.","TailscaleIPs":["100.64.0.2","fd7a::2"],"UserID":7,"Online":true}},
            "b":{{"ID":"b","DNSName":"asleep.tail.ts.net.","TailscaleIPs":["100.64.0.3"],"UserID":7,"Online":false}},
            "c":{{"ID":"c","DNSName":"theirs.tail.ts.net.","TailscaleIPs":["100.64.0.4"],"UserID":8,"Online":true}},
            "d":{{"ID":"d","DNSName":"ci.tail.ts.net.","TailscaleIPs":["100.64.0.5"],"UserID":7,"Online":true,"Tags":["tag:ci"]}}}}}}"#)).unwrap() };
        assert_eq!(own_machines(&status("")), [("laptop.tail.ts.net".to_string(), Ipv4Addr::new(100, 64, 0, 2))]);
        // A tagged machine is nobody's: it asks none (one is named for it instead).
        assert!(own_machines(&status(r#","Tags":["tag:ci"]"#)).is_empty());
    }

    #[test]
    fn ping_output() {
        let ok = "pong from iphone (100.64.0.9) via 192.168.0.19:41641 in 3ms\n";
        assert_eq!(pinged(ok), Some(Ipv4Addr::new(192, 168, 0, 19)));
        assert_eq!(pinged("pong from iphone (100.64.0.9) via DERP(tok) in 20ms\n"), None);
        assert_eq!(pinged("pong from iphone (100.64.0.9) via [fe80::1]:41641 in 3ms\n"), None);
        assert_eq!(pinged("no reply\n"), None);
        assert_eq!(pinged(""), None);
        let late = "pong from iphone (100.64.0.9) via DERP(tok) in 20ms\npong from iphone (100.64.0.9) via 192.168.0.19:41641 in 3ms\n";
        assert_eq!(pinged(late), Some(Ipv4Addr::new(192, 168, 0, 19)));
    }

    #[test]
    fn cur_addr() {
        assert_eq!(direct("192.168.0.19:41641"), Some(Ipv4Addr::new(192, 168, 0, 19)));
        assert_eq!(direct("[fe80::1]:41641"), None);
        assert_eq!(direct(""), None);
        assert_eq!(direct("192.168.0.19"), None);
    }

    #[test]
    fn peers_by_their_tailscale_name() {
        let json = r#"{"Self":{"DNSName":"me.tail.ts.net.","HostName":"me","TailscaleIPs":["100.64.0.1"]},
            "CurrentTailnet":{"MagicDNSSuffix":"tail.ts.net"},
            "Peer":{"shared":{"DNSName":"iphone-15.other.ts.net.","HostName":"iPhone 15","TailscaleIPs":["100.64.0.7"]},
                "same":{"ID":"n2","DNSName":"iphone-15-1.tail.ts.net.","HostName":"iPhone 15","TailscaleIPs":["100.64.0.8"]},"k":{"ID":"n1","DNSName":"iPhone-15.tail.ts.net.","HostName":"iPhone 15","TailscaleIPs":["fd7a::1","100.64.0.9"],"CurAddr":"192.168.0.19:41641"}}}"#;
        let st: Status = serde_json::from_str(json).unwrap();
        // `known`, but for the one whose LAN address is looked at: `peer` pings those nothing talked to lately.
        let peer = known;
        for name in ["iphone-15", "iPhone-15.tail.ts.net", "iphone-15.tail.ts.net."] {
            let p = super::peer(&st, name).unwrap();
            assert_eq!((p.ip, p.dns.as_str(), p.lan), (Ipv4Addr::new(100, 64, 0, 9), "iPhone-15.tail.ts.net", Some(Ipv4Addr::new(192, 168, 0, 19))));
        }
        assert!(peer(&st, "nobody").is_err());
        // What a device calls itself is anyone's to choose, and two here choose the same.
        assert!(peer(&st, "iphone 15").is_err());
        assert_eq!(peer(&st, "iphone-15.other.ts.net").unwrap().ip, Ipv4Addr::new(100, 64, 0, 7));
        // The same machine later: its id and its address both, and an id there is.
        let (was, other) = (peer(&st, "iphone-15").unwrap(), peer(&st, "iphone-15-1").unwrap());
        assert!(peer(&st, "iphone-15").unwrap().is(&was));
        assert!(!other.is(&was));
        assert!(!Peer { id: "n2".into(), ..peer(&st, "iphone-15").unwrap() }.is(&was));
        assert!(!Peer { ip: other.ip, ..peer(&st, "iphone-15").unwrap() }.is(&was));
        // Without the tailnet's suffix said, this machine's own name gives it.
        let old: Status = serde_json::from_str(&json.replace(r#""CurrentTailnet":{"MagicDNSSuffix":"tail.ts.net"},"#, "")).unwrap();
        assert_eq!(peer(&old, "iphone-15").unwrap().ip, Ipv4Addr::new(100, 64, 0, 9));
        let unnamed = peer(&st, "iphone-15.other.ts.net").unwrap();
        assert!(!unnamed.is(&unnamed));
        assert_eq!(short(&st.this.dns_name), "me");
        assert!(status_from(json).is_ok());   // a Tailscale too old to say its state is taken as up
    }

    /// Signed out or stopped, Tailscale writes what it has none of as null: said as what to do, not as unreadable.
    #[test]
    fn a_status_with_nothing_in_it_is_read() {
        let signed_out = r#"{"BackendState":"NeedsLogin","Self":{"ID":"","TailscaleIPs":null},"Peer":null}"#;
        assert!(status_from(signed_out).err().is_some_and(|e| e.contains("signed in")));
        // Read before the rest, which may then be missing too.
        assert!(status_from(r#"{"BackendState":"NeedsLogin","Peer":null}"#).err().is_some_and(|e| e.contains("signed in")));
        let alone = r#"{"BackendState":"Running","Self":{"ID":"n1","DNSName":"pc.example.ts.net.","TailscaleIPs":["100.64.0.2"]},"Peer":null}"#;
        let addressless = r#"{"BackendState":"Running","Self":{"ID":"n1","TailscaleIPs":["100.64.0.2"]},"Peer":{"k":{"ID":"n2","TailscaleIPs":null}}}"#;
        assert!(status_from(addressless).is_ok_and(|s| s.peers["k"].ips.is_empty()));
        assert!(status_from(alone).is_ok_and(|s| s.peers.is_empty() && s.this.ips.len() == 1));
        assert!(status_from("not json").err().is_some_and(|e| e.contains("other than JSON: not json")));
    }

    #[test]
    fn backend_states() {
        assert_eq!(state_problem("Running"), None);
        assert_eq!(state_problem(""), None);
        assert!(state_problem("NeedsLogin").unwrap().contains("signed in"));
        assert!(state_problem("Stopped").unwrap().contains("disconnected"));
        assert!(state_problem("Starting").unwrap().contains("Starting"));
    }
    #[test]
    fn serve_never_overwrites_a_port_or_an_unreadable_status() {
        assert!(serve_port_free("{}", 8443).is_ok());
        assert!(serve_port_free(r#"{"TCP":{"443":{"HTTPS":true}}}"#, 8443).is_ok());
        assert!(serve_port_free(r#"{"TCP":{"8443":{"HTTPS":true}}}"#, 8443).unwrap_err().contains("served already"));
        for out in ["", "not JSON", "null", "[]"] { assert!(serve_port_free(out, 8443).is_err()); }
        assert_eq!(served(r#"{"TCP":{"8443":{"HTTPS":true}}}"#, 8443), Ok(true));
        assert_eq!(served(r#"{"TCP":{"443":{"HTTPS":true}}}"#, 8443), Ok(false));
        assert!(served("null", 8443).is_err());
        let ours = r#"{"TCP":{"8443":{"HTTPS":true}},"Web":{"m.example.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:5000"}}}}}"#;
        assert_eq!(handed_to(ours, 8443, "http://127.0.0.1:5000"), Ok(true));
        assert_eq!(handed_to(ours, 8443, "http://127.0.0.1:5001"), Ok(false));
        assert_eq!(handed_to(&ours.replace(":8443\"", ":443\""), 8443, "http://127.0.0.1:5000"), Ok(false));
        assert_eq!(handed_to("{}", 8443, "http://127.0.0.1:5000"), Ok(false));
        // The port as view left it, whatever else is served: anything set at the port since makes it another.
        let left = at_port(ours, 8443).unwrap();
        let elsewhere = ours.replace(r#""Web":{"#, r#""TCP2":{},"Web":{"m.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:3000"}}},"#);
        assert_eq!(at_port(&elsewhere, 8443).unwrap(), left);
        let path = ours.replace(r#""/":{"Proxy":"http://127.0.0.1:5000"}"#, r#""/":{"Proxy":"http://127.0.0.1:5000"},"/x":{"Proxy":"http://127.0.0.1:7000"}"#);
        let renamed = ours.replace(r#""Web":{"#, r#""Web":{"new.example.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:7000"}}},"#);
        let funnel = ours.replace(r#""Web":{"#, r#""AllowFunnel":{"m.example.ts.net:8443":true},"Web":{"#);
        // A path set at view's name as it served: not view's alone; a name the machine had before: still view's.
        assert_eq!(handed_alone(&path, 8443, "http://127.0.0.1:5000"), Ok(false));
        assert_eq!(handed_alone(ours, 8443, "http://127.0.0.1:5000"), Ok(true));
        assert_eq!(handed_alone(&ours.replace(r#""Web":{"#, r#""Web":{"old.example.ts.net:8443":{"Handlers":{"/x":{"Proxy":"http://127.0.0.1:4000"}}},"#), 8443, "http://127.0.0.1:5000"), Ok(true));
        for changed in [path, renamed, funnel, "{}".into()] {
            assert_ne!(changed, ours);
            assert_ne!(at_port(&changed, 8443).unwrap(), left, "{changed}");
        }
    }

    /// At Ctrl-C, `--https`'s port is taken off only where it is as view left it: by a `tailscale` that answers
    /// with the port handed to 127.0.0.1:9999, in a test of its own process (PATH is the process's).
    #[cfg(unix)]
    #[test]
    fn https_is_taken_off_only_while_it_is_views() {
        use std::os::unix::fs::PermissionsExt;
        const AS: &str = "ROAMRUNCTL_TEST_SERVE_TARGET";
        if let Some(target) = std::env::var_os(AS) {
            let left = at_port(&format!(r#"{{"TCP":{{"8443":{{"HTTPS":true}}}},"Web":{{"mac.tail.ts.net:8443":{{"Handlers":{{"/":{{"Proxy":"{}"}}}}}}}}}}"#, target.to_str().unwrap()), 8443).unwrap();
            let _ = serve_https_off_as_left(8443, &left).unwrap();
            return;
        }
        let dir = std::env::temp_dir().join(format!("roamrunctl-serve-off-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let script = dir.join("tailscale");
        std::fs::write(&script, r##"#!/bin/sh
printf '%s\n' "$*" >> "$ROAMRUNCTL_TEST_CALLS"
if [ "$2" = status ]; then
  printf '%s\n' '{"TCP":{"8443":{"HTTPS":true}},"Web":{"mac.tail.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:9999"}}}}}'
fi
"##).unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        let mut paths = vec![dir.clone()];
        paths.extend(std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()));
        let path = std::env::join_paths(paths).unwrap();
        let calls = |target: &str| {
            let log = dir.join(format!("calls-{}", target.rsplit(':').next().unwrap()));
            let status = Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "tailscale::tests::https_is_taken_off_only_while_it_is_views", "--nocapture"])
                .env(AS, target).env("PATH", &path).env("ROAMRUNCTL_TEST_CALLS", &log).status().unwrap();
            assert!(status.success(), "{target}");
            std::fs::read_to_string(log).unwrap()
        };
        let (another, ours) = (calls("http://127.0.0.1:5000"), calls("http://127.0.0.1:9999"));
        std::fs::remove_dir_all(dir).unwrap();
        assert_eq!(another, "serve status --json\n");
        assert_eq!(ours, "serve status --json\nserve --https=8443 off\n");
    }
}
