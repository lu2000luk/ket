//! Windows event channels through `EvtSubscribe` (26 §7.4); the bookmark after the last event is the position. The XML
//! the API renders is read by [`parse_event`], which is tested on recorded events on every platform.

use std::sync::LazyLock;

use opentelemetry_proto::tonic::common::v1::any_value;
use opentelemetry_proto::tonic::logs::v1::LogRecord;
use regex::Regex;

use super::Out;
use super::parse::{any, attr, text, time_nanos};
use crate::config::custom::WinlogConfig;

/// One event as `EvtRender(EvtRenderEventXml)` prints it.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Event {
    pub provider: String,
    pub id: Option<i64>,
    pub level: Option<u8>,
    pub time: String,
    pub record: Option<i64>,
    pub channel: String,
    pub computer: String,
    pub pid: Option<i64>,
    /// `EventData`; values without a name are numbered from 1.
    pub data: Vec<(String, String)>,
}

/// Reads the machine-written XML of an event.
pub fn parse_event(xml: &str) -> Event {
    macro_rules! re {
        ($s:expr) => {{
            static R: LazyLock<Regex> = LazyLock::new(|| Regex::new($s).expect("a constant pattern"));
            &*R
        }};
    }
    let one = |r: &Regex| r.captures(xml).and_then(|c| c.get(1)).map(|m| unescape(m.as_str()));
    let number = |r: &Regex| one(r).and_then(|s| s.parse().ok());
    let mut data = Vec::new();
    for (i, c) in re!(r#"(?s)<Data(?:\s+Name=['"]([^'"]*)['"])?\s*(?:/>|>(.*?)</Data>)"#).captures_iter(xml).enumerate()
    {
        let name = c.get(1).map_or_else(|| (i + 1).to_string(), |m| unescape(m.as_str()));
        data.push((name, c.get(2).map_or_else(String::new, |m| unescape(m.as_str()))));
    }
    Event {
        provider: one(re!(r#"<Provider\s[^>]*?Name=['"]([^'"]*)['"]"#)).unwrap_or_default(),
        id: number(re!(r"<EventID[^>]*>\s*(\d+)")),
        level: number(re!(r"<Level>(\d+)</Level>")).and_then(|n: i64| u8::try_from(n).ok()),
        time: one(re!(r#"<TimeCreated\s[^>]*?SystemTime=['"]([^'"]*)['"]"#)).unwrap_or_default(),
        record: number(re!(r"<EventRecordID>(\d+)")),
        channel: one(re!(r"<Channel>([^<]*)")).unwrap_or_default(),
        computer: one(re!(r"<Computer>([^<]*)")).unwrap_or_default(),
        pid: number(re!(r#"<Execution\s[^>]*?ProcessID=['"](\d+)"#)),
        data,
    }
}

fn unescape(s: &str) -> String {
    if !s.contains('&') {
        return s.into();
    }
    let mut out = s.replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", "\"").replace("&apos;", "'");
    for (code, c) in [("&#13;", "\r"), ("&#xD;", "\r"), ("&#10;", "\n"), ("&#xA;", "\n"), ("&#9;", "\t")] {
        out = out.replace(code, c);
    }
    out.replace("&amp;", "&")
}

/// `message` is the text the publisher formats for the event, when it is installed here.
pub fn record(e: &Event, message: Option<String>, now: u64) -> LogRecord {
    let (severity_number, severity_text) = match e.level {
        Some(1) => (21, "Critical"),
        Some(2) => (17, "Error"),
        Some(3) => (13, "Warning"),
        Some(5) => (5, "Verbose"),
        // 0 is "always logged" (audits)
        Some(_) => (9, "Information"),
        None => (0, ""),
    };
    let body = message.map(|m| m.trim().to_string()).filter(|m| !m.is_empty()).unwrap_or_else(|| {
        let data: Vec<String> = e.data.iter().map(|(k, v)| format!("{k}={v}")).collect();
        format!("{} event {} {}", e.provider, e.id.unwrap_or_default(), data.join(" ")).trim_end().to_string()
    });
    let mut attributes = vec![
        attr("winlog.channel", text(e.channel.clone())),
        attr("winlog.provider", text(e.provider.clone())),
        attr("winlog.computer", text(e.computer.clone())),
    ];
    for (k, v) in [("winlog.event_id", e.id), ("winlog.record_id", e.record), ("process.pid", e.pid)] {
        attributes.extend(v.map(|v| attr(k, any_value::Value::IntValue(v))));
    }
    attributes.extend(e.data.iter().take(64).map(|(k, v)| attr(&format!("winlog.data.{k}"), text(v.clone()))));
    LogRecord {
        time_unix_nano: time_nanos(&e.time.clone().into()).unwrap_or(now),
        observed_time_unix_nano: now,
        severity_number,
        severity_text: severity_text.into(),
        body: any(text(body)),
        attributes,
        ..Default::default()
    }
}

/// The structured query of the configured channels.
pub fn query(cfg: &WinlogConfig) -> String {
    let esc = |s: &str| s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;");
    let xpath = esc(cfg.xpath.as_deref().unwrap_or("*"));
    let one = |c: &String| format!("<Select Path=\"{}\">{xpath}</Select>", esc(c));
    format!("<QueryList><Query Id=\"0\">{}</Query></QueryList>", cfg.channels.iter().map(one).collect::<String>())
}

#[cfg(not(windows))]
pub async fn run(_: WinlogConfig, out: Out) {
    out.failed(Some("the Windows Event Log exists on Windows only; remove it for this machine".into()));
}

#[cfg(windows)]
pub async fn run(cfg: WinlogConfig, mut out: Out) {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::Duration;

    struct Stop(Arc<AtomicBool>);
    impl Drop for Stop {
        fn drop(&mut self) {
            self.0.store(true, Ordering::Relaxed);
        }
    }

    let mut position = out.position().and_then(|v| v.as_str().map(String::from));
    loop {
        let stop = Stop(Arc::default());
        let (tx, mut rx) = tokio::sync::mpsc::channel(4);
        let (c, p, flag) = (cfg.clone(), position.clone(), stop.0.clone());
        let reader = tokio::task::spawn_blocking(move || api::read(&c, p.as_deref(), &flag, &tx));
        out.failed(None);
        loop {
            let batch: api::Batch = tokio::select! {
                b = rx.recv() => match b {
                    Some(b) => b,
                    None => break,
                },
                _ = out.stop.changed() => return,
            };
            out.totals(|t| t.bytes += batch.bytes as u64);
            position = Some(batch.bookmark.clone());
            if !out.send(batch.records, Some(batch.bookmark.into())).await {
                return;
            }
        }
        out.failed(Some(match reader.await {
            Ok(Err(e)) => e,
            Ok(Ok(())) => "the subscription ended".into(),
            Err(e) => e.to_string(),
        }));
        if !out.sleep(Duration::from_secs(10)).await {
            return;
        }
    }
}

#[cfg(windows)]
pub mod api {
    use std::collections::HashMap;
    use std::sync::atomic::{AtomicBool, Ordering};

    use opentelemetry_proto::tonic::logs::v1::LogRecord;
    use windows::Win32::Foundation::{
        ERROR_ACCESS_DENIED, ERROR_EVT_CHANNEL_NOT_FOUND, ERROR_EVT_INVALID_QUERY, ERROR_INSUFFICIENT_BUFFER,
        ERROR_NO_MORE_ITEMS,
    };
    use windows::Win32::System::EventLog::{
        EVT_HANDLE, EvtClose, EvtCreateBookmark, EvtFormatMessage, EvtFormatMessageEvent, EvtNext,
        EvtOpenPublisherMetadata, EvtRender, EvtRenderBookmark, EvtRenderEventXml, EvtSubscribe,
        EvtSubscribeStartAfterBookmark, EvtSubscribeStartAtOldestRecord, EvtSubscribeToFutureEvents, EvtUpdateBookmark,
    };
    use windows::Win32::System::Threading::{CreateEventW, ResetEvent, WaitForSingleObject};
    use windows::core::{HSTRING, Owned, PCWSTR};

    use super::{parse_event, query, record};
    use crate::config::custom::{LogStart, WinlogConfig};
    use crate::logs::now_nanos;

    const EVENTS: usize = 64;

    pub struct Batch {
        pub records: Vec<LogRecord>,
        pub bytes: usize,
        pub bookmark: String,
    }

    struct Evt(EVT_HANDLE);

    impl Drop for Evt {
        fn drop(&mut self) {
            // SAFETY: the handle came from an Evt* call and is closed once
            let _ = unsafe { EvtClose(self.0) };
        }
    }

    fn explain(e: windows::core::Error) -> String {
        let is = |w: windows::Win32::Foundation::WIN32_ERROR| e.code() == w.to_hresult();
        if is(ERROR_ACCESS_DENIED) {
            "KRM may not read a channel: add its account to the \"Event Log Readers\" group (for a service: \
             `net localgroup \"Event Log Readers\" \"NT SERVICE\\krm\" /add`) and restart it"
                .into()
        } else if is(ERROR_EVT_CHANNEL_NOT_FOUND) {
            "a channel does not exist here; `wevtutil el` lists them".into()
        } else if is(ERROR_EVT_INVALID_QUERY) {
            "xpath is not a valid query, for example *[System[Level<=3]]".into()
        } else {
            format!("event log: {e}")
        }
    }

    /// Two calls: the first asks for the size (in UTF-16 units).
    fn sized(mut call: impl FnMut(Option<&mut [u16]>, &mut u32) -> windows::core::Result<()>) -> Option<String> {
        let mut need = 0u32;
        match call(None, &mut need) {
            Err(e) if e.code() == ERROR_INSUFFICIENT_BUFFER.to_hresult() => {}
            _ => return None,
        }
        let mut buf = vec![0u16; need as usize];
        call(Some(&mut buf), &mut need).ok()?;
        let end = buf.iter().position(|c| *c == 0).unwrap_or(buf.len());
        Some(String::from_utf16_lossy(&buf[..end]))
    }

    fn render(h: EVT_HANDLE, flags: u32) -> Option<String> {
        // EvtRender counts bytes, not characters
        sized(|buf, need| {
            let mut props = 0;
            let (len, ptr) = buf.map_or((0, None), |b| (size_of_val(b) as u32, Some(b.as_mut_ptr().cast())));
            // SAFETY: `ptr` is valid for `len` bytes; the out-pointers live across the call
            let r = unsafe { EvtRender(None, h, flags, len, ptr, need, &mut props) };
            *need = need.div_ceil(2);
            r
        })
    }

    fn message(publishers: &mut HashMap<String, Option<Evt>>, provider: &str, event: EVT_HANDLE) -> Option<String> {
        let p = publishers.entry(provider.to_string()).or_insert_with(|| {
            // SAFETY: the string outlives the call
            unsafe { EvtOpenPublisherMetadata(None, &HSTRING::from(provider), PCWSTR::null(), 0, 0) }.ok().map(Evt)
        });
        let p = p.as_ref()?;
        // SAFETY: both handles are open and the buffer's length goes with it
        sized(|buf, need| unsafe {
            EvtFormatMessage(Some(p.0), Some(event), 0, None, EvtFormatMessageEvent.0, buf, need)
        })
    }

    /// Sends events until `stop` is set, the receiver is gone, or the subscription fails.
    pub fn read(
        cfg: &WinlogConfig,
        bookmark: Option<&str>,
        stop: &AtomicBool,
        tx: &tokio::sync::mpsc::Sender<Batch>,
    ) -> Result<(), String> {
        let query = HSTRING::from(query(cfg));
        let saved = bookmark.map(HSTRING::from);
        // SAFETY: every handle is owned by a guard that outlives its use, and every buffer lives across its call
        unsafe {
            let signal = Owned::new(CreateEventW(None, true, false, PCWSTR::null()).map_err(explain)?);
            let mark =
                Evt(EvtCreateBookmark(saved.as_ref().map_or(PCWSTR::null(), |s| PCWSTR(s.as_ptr())))
                    .map_err(explain)?);
            let from = match (bookmark, cfg.start) {
                (Some(_), _) => EvtSubscribeStartAfterBookmark,
                (None, LogStart::End) => EvtSubscribeToFutureEvents,
                (None, LogStart::Beginning) => EvtSubscribeStartAtOldestRecord,
            };
            let after = bookmark.is_some().then_some(mark.0);
            let sub = Evt(EvtSubscribe(None, Some(*signal), PCWSTR::null(), &query, after, None, None, from.0)
                .map_err(explain)?);
            let mut publishers = HashMap::new();
            while !stop.load(Ordering::Relaxed) && !tx.is_closed() {
                // read after a timeout too: a signal set right before the reset below would be missed
                let _ = WaitForSingleObject(*signal, 500);
                loop {
                    let mut events = [0isize; EVENTS];
                    let mut n = 0u32;
                    if let Err(e) = EvtNext(sub.0, &mut events, 0, 0, &mut n) {
                        if e.code() == ERROR_NO_MORE_ITEMS.to_hresult() {
                            let _ = ResetEvent(*signal);
                            break;
                        }
                        return Err(explain(e));
                    }
                    let events: Vec<Evt> = events[..n as usize].iter().map(|h| Evt(EVT_HANDLE(*h))).collect();
                    let mut batch = Batch { records: Vec::new(), bytes: 0, bookmark: String::new() };
                    for e in &events {
                        let _ = EvtUpdateBookmark(mark.0, e.0);
                        let Some(xml) = render(e.0, EvtRenderEventXml.0) else { continue };
                        let event = parse_event(&xml);
                        batch.bytes += xml.len();
                        let text = message(&mut publishers, &event.provider, e.0);
                        batch.records.push(record(&event, text, now_nanos()));
                    }
                    batch.bookmark = render(mark.0, EvtRenderBookmark.0).ok_or("event log: no bookmark")?;
                    if stop.load(Ordering::Relaxed) || tx.blocking_send(batch).is_err() {
                        return Ok(());
                    }
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SERVICE: &str = "<Event xmlns='http://schemas.microsoft.com/win/2004/08/events/event'><System><Provider \
        Name='Service Control Manager' Guid='{555908d1-a6d7-4695-8e1e-26931d2012f4}' EventSourceName='Service Control \
        Manager'/><EventID Qualifiers='49152'>7031</EventID><Version>0</Version><Level>2</Level><Task>0</Task>\
        <Opcode>0</Opcode><Keywords>0x8080000000000000</Keywords><TimeCreated SystemTime='2026-01-02T03:04:05.1234567Z'/>\
        <EventRecordID>9231</EventRecordID><Correlation/><Execution ProcessID='868' ThreadID='1204'/>\
        <Channel>System</Channel><Computer>node-1</Computer><Security/></System><EventData>\
        <Data Name='param1'>Print &amp; Spool</Data><Data Name='param2'>1</Data><Data Name='empty'></Data>\
        <Binary>5300</Binary></EventData></Event>";

    #[test]
    fn events_become_records() {
        let e = parse_event(SERVICE);
        assert_eq!((e.id, e.level, e.record, e.pid), (Some(7031), Some(2), Some(9231), Some(868)));
        assert_eq!((e.channel.as_str(), e.computer.as_str()), ("System", "node-1"));
        assert_eq!(e.provider, "Service Control Manager");
        assert_eq!(e.data[0], ("param1".into(), "Print & Spool".into()));
        assert_eq!(e.data.len(), 3);
        let r = record(&e, None, 1);
        assert_eq!((r.severity_number, r.time_unix_nano), (17, 1_767_323_045_123_456_700));
        assert_eq!(r.body, any(text("Service Control Manager event 7031 param1=Print & Spool param2=1 empty=")));
        assert!(r.attributes.contains(&attr("winlog.channel", text("System"))));
        assert_eq!(record(&e, Some("It stopped.\r\n".into()), 1).body, any(text("It stopped.")));
        // classic sources write data without names
        let e = parse_event(
            "<Event><System><EventID>1</EventID></System><EventData><Data>a</Data><Data>b</Data></EventData></Event>",
        );
        assert_eq!(e.data, vec![("1".into(), "a".into()), ("2".into(), "b".into())]);
    }

    #[test]
    fn queries_are_escaped() {
        let cfg = WinlogConfig {
            channels: vec!["System".into(), "A\"B".into()],
            xpath: Some("*[System[Level<=3]]".into()),
            ..Default::default()
        };
        assert_eq!(
            query(&cfg),
            "<QueryList><Query Id=\"0\"><Select Path=\"System\">*[System[Level&lt;=3]]</Select>\
             <Select Path=\"A&quot;B\">*[System[Level&lt;=3]]</Select></Query></QueryList>"
        );
    }
}
