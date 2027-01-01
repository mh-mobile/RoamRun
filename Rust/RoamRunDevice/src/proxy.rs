//! The Mac app passes a SOCKS5 route per connection. roamrunctl can name an HTTP proxy for the process.

use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

/// The proxy's answer at most: a status line and its headers.
const MAX: usize = 4096;

#[derive(Debug, PartialEq)]
pub struct Proxy {
    host: String,
    port: u16,
}

static NAMED: OnceLock<Proxy> = OnceLock::new();

/// `http://host:port`, and nothing else: no user, no path, not https (a proxy spoken to in the clear).
pub fn parse(url: &str) -> Result<Proxy, String> {
    let bad = || format!("“{url}” isn't a proxy this takes: http://<host>:<port>");
    let rest = url.strip_prefix("http://").ok_or_else(bad)?;
    let rest = rest.strip_suffix('/').unwrap_or(rest);
    let (host, port) = rest.rsplit_once(':').ok_or_else(bad)?;
    let fits = !host.is_empty() && host.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-');
    match port.parse() {
        Ok(port) if fits && port != 0 => Ok(Proxy { host: host.to_string(), port }),
        _ => Err(bad()),
    }
}

/// The proxy named, if one was: for the caller's own connections that go where the device's do (a relay).
pub fn named() -> Option<&'static Proxy> {
    NAMED.get()
}

/// From here on, connections to a device go through this proxy. Once: a second name is refused.
pub fn name(url: &str) -> Result<(), String> {
    NAMED.set(parse(url)?).map_err(|_| "a proxy is named already".to_string())
}

/// A connection to `ip:port` through `proxy`, answered within `within` in all.
pub fn through(proxy: &Proxy, ip: &str, port: u16, within: Duration) -> Result<TcpStream, String> {
    let by = Instant::now() + within;
    let who = format!("the proxy {}:{}", proxy.host, proxy.port);
    let said = |e: std::io::Error| match e.kind() {
        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut => format!("{who}: no answer within {} s", within.as_secs_f32()),
        _ => format!("{who}: {e}"),
    };
    let left = || by.checked_duration_since(Instant::now()).filter(|left| !left.is_zero()).ok_or_else(|| said(std::io::ErrorKind::TimedOut.into()));
    // Each address the name gives (localhost is ::1 before 127.0.0.1).
    let mut stream = Err(format!("{who} has no address"));
    for at in (proxy.host.as_str(), proxy.port).to_socket_addrs().map_err(said)? {
        stream = TcpStream::connect_timeout(&at, left()?).map_err(said);
        if stream.is_ok() { break }
    }
    let mut stream = stream?;
    stream.set_write_timeout(Some(left()?)).map_err(said)?;
    stream.write_all(format!("CONNECT {ip}:{port} HTTP/1.1\r\nHost: {ip}:{port}\r\n\r\n").as_bytes()).map_err(said)?;
    // A byte at a time: what follows the blank line is the device's, and stays unread.
    let mut answer = Vec::new();
    let mut byte = [0u8; 1];
    while !answer.ends_with(b"\r\n\r\n") && !answer.ends_with(b"\n\n") {
        if answer.len() >= MAX { return Err(format!("{who} answered with more than a proxy does")); }
        stream.set_read_timeout(Some(left()?)).map_err(said)?;
        match stream.read(&mut byte) {
            Ok(1) => answer.push(byte[0]),
            Ok(_) => return Err(format!("{who} closed before it answered")),
            Err(e) => return Err(said(e)),
        }
    }
    let line = String::from_utf8_lossy(&answer);
    let line = line.lines().next().unwrap_or("");
    let status = line.split(' ').nth(1).unwrap_or("");
    if !line.starts_with("HTTP/1.") || status.len() != 3 || !status.starts_with('2') {
        return Err(format!("{who} didn't connect to {ip}:{port} ({})", if line.is_empty() { "no status" } else { line }));
    }
    stream.set_read_timeout(None).map_err(said)?;
    stream.set_write_timeout(None).map_err(said)?;
    Ok(stream)
}

/// A connection to `ip:port`: through the proxy named, else as it is.
pub fn reach(ip: &str, port: u16, within: Duration) -> Result<TcpStream, String> {
    match NAMED.get() {
        Some(proxy) => through(proxy, ip, port, within),
        None => {
            let at = format!("{ip}:{port}").parse().map_err(|_| format!("{ip}:{port} isn't an address"))?;
            TcpStream::connect_timeout(&at, within).map_err(|e| e.to_string())
        }
    }
}

pub(crate) struct Socks5<'a> {
    pub server: (&'a str, u16),
    pub login: Option<(&'a str, &'a str)>,
}

pub(crate) async fn dial(ip: &str, port: u16, socks: Option<&Socks5<'_>>) -> Result<tokio::net::TcpStream, String> {
    if let Some(proxy) = socks {
        use tokio_socks::{Error, tcp::Socks5Stream};
        let socket = tokio::net::TcpStream::connect(proxy.server).await.map_err(|e| format!("SOCKS5 server: {e}"))?;
        let stream = match proxy.login {
            Some((user, password)) => Socks5Stream::connect_with_password_and_socket(socket, (ip, port), user, password).await,
            None => Socks5Stream::connect_with_socket(socket, (ip, port)).await,
        }.map_err(|e| match e {
            Error::PasswordAuthFailure(_) | Error::AuthorizationRequired | Error::NoAcceptableAuthMethods =>
                "SOCKS5 authentication failed".to_string(),
            // Only a refusal from the device suggests that its RemotePairing port moved.
            Error::ConnectionRefused => "Connection refused".to_string(),
            _ => format!("SOCKS5: {e}"),
        })?;
        return Ok(stream.into_inner());
    }

    let Some(proxy) = NAMED.get() else {
        return tokio::net::TcpStream::connect((ip, port)).await.map_err(|e| e.to_string());
    };
    let ip = ip.to_string();
    let stream = tokio::task::spawn_blocking(move || through(proxy, &ip, port, crate::DEADLINE)).await.map_err(|e| e.to_string())??;
    stream.set_nonblocking(true).map_err(|e| e.to_string())?;
    tokio::net::TcpStream::from_std(stream).map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    #[tokio::test]
    async fn socks5_carries_control_and_tunnel_bytes_without_a_process_proxy() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy = Socks5 { server: ("127.0.0.1", listener.local_addr().unwrap().port()), login: None };
        for port in [49152_u16, 55000] {
            let accept = async {
                let (mut client, _) = listener.accept().await.unwrap();
                let mut hello = [0; 3];
                client.read_exact(&mut hello).await.unwrap();
                assert_eq!(hello, [5, 1, 0]);
                client.write_all(&[5, 0]).await.unwrap();
                let mut request = [0; 10];
                client.read_exact(&mut request).await.unwrap();
                let [hi, lo] = port.to_be_bytes();
                assert_eq!(request, [5, 1, 0, 1, 192, 0, 2, 1, hi, lo]);
                client.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 1, 42]).await.unwrap();
            };
            let dialed = async {
                let mut stream = dial("192.0.2.1", port, Some(&proxy)).await.unwrap();
                assert_eq!(stream.read_u8().await.unwrap(), 42);
            };
            tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(accept, dialed) }).await.unwrap();
        }
    }

    /// A proxy that answers one CONNECT with `status`, and then gives back what it is sent.
    fn proxy(status: &'static str) -> (Proxy, std::thread::JoinHandle<String>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let asked = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut asked = Vec::new();
            let mut byte = [0u8; 1];
            while !asked.ends_with(b"\r\n\r\n") {
                stream.read_exact(&mut byte).unwrap();
                asked.push(byte[0]);
            }
            // The device's first bytes in the same write as the answer: they aren't the proxy's.
            stream.write_all(format!("HTTP/1.1 {status}\r\nserver: test\r\n\r\nfirst").as_bytes()).unwrap();
            let mut said = [0u8; 4];
            if stream.read_exact(&mut said).is_ok() { stream.write_all(&said).unwrap(); }
            String::from_utf8(asked).unwrap()
        });
        (Proxy { host: "127.0.0.1".into(), port }, asked)
    }

    #[test]
    fn a_connection_through_a_proxy_asks_for_the_device_and_carries_what_follows() {
        let (proxy, asked) = proxy("200 OK");
        let mut stream = through(&proxy, "100.64.0.9", 49152, Duration::from_secs(10)).unwrap();
        let mut first = [0u8; 5];
        stream.read_exact(&mut first).unwrap();
        assert_eq!(&first, b"first");
        stream.write_all(b"ping").unwrap();
        let mut back = [0u8; 4];
        stream.read_exact(&mut back).unwrap();
        assert_eq!(&back, b"ping");
        assert_eq!(asked.join().unwrap(), "CONNECT 100.64.0.9:49152 HTTP/1.1\r\nHost: 100.64.0.9:49152\r\n\r\n");
    }

    #[test]
    fn a_proxy_that_refuses_isn_t_a_connection() {
        let (proxy, _) = proxy("403 Forbidden");
        let why = through(&proxy, "100.64.0.9", 49152, Duration::from_secs(10)).unwrap_err();
        assert!(why.contains("HTTP/1.1 403 Forbidden") && why.contains("100.64.0.9:49152"), "{why}");
    }

    #[test]
    fn a_proxy_that_answers_slowly_is_given_up_on_in_all_by_the_deadline() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            // A byte now and then: each read in time, the answer never.
            for byte in b"HTTP/1.1 200 OK\r\n" {
                std::thread::sleep(Duration::from_millis(150));
                if stream.write_all(&[*byte]).is_err() { return }
            }
        });
        let began = Instant::now();
        let why = through(&Proxy { host: "127.0.0.1".into(), port }, "100.64.0.9", 49152, Duration::from_millis(500)).unwrap_err();
        assert!(began.elapsed() < Duration::from_millis(900), "{:?}", began.elapsed());
        assert!(why.contains("no answer within 0.5 s"), "{why}");
    }

    #[test]
    fn localhost_is_tried_at_each_of_its_addresses() {
        let (mut proxy, _) = proxy("200 Connection established");
        proxy.host = "localhost".into();
        assert!(through(&proxy, "100.64.0.9", 49152, Duration::from_secs(10)).is_ok());
    }

    #[test]
    fn only_a_plain_http_proxy_is_taken() {
        assert_eq!(parse("http://proxy:8080"), Ok(Proxy { host: "proxy".into(), port: 8080 }));
        assert_eq!(parse("http://10.0.0.1:3128/"), Ok(Proxy { host: "10.0.0.1".into(), port: 3128 }));
        for bad in ["https://proxy:8080", "proxy:8080", "http://proxy", "http://user:pw@proxy:8080", "http://proxy:8080/path", "http://:8080", "http://proxy:0", "socks5://proxy:1080"] {
            assert!(parse(bad).is_err(), "{bad}");
        }
    }
}
