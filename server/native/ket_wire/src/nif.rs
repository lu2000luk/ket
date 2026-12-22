//! `Ket.Wire.Native`: decoded batches as Erlang terms (02 §4.14). All binaries are fresh copies,
//! so nothing returned references the request body.

use crate::{
    Batch, Error, Event, NORMAL_OUTPUT_PER_BODY_BYTE, OUTPUT_PER_BODY_BYTE, crc32c, decode_with,
    krm,
};
use rustler::types::tuple::make_tuple;
use rustler::{Binary, Encoder, Env, NewBinary, NifResult, Term};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        nil,
        invalid_frame,
        unsupported_section,
        unsupported_value,
        unsupported_wire_version,
        unsupported_codec,
        unsupported_dict,
        batch_too_large,
        body_too_large,
        output_budget,
        non_finite_float,
        timestamp_out_of_range,
        missing_distinct_id,
        string_truncated,
        key_too_long,
        properties_truncated,
    }
}

/// For batches the caller expects to finish well under 1 ms, so the output budget is small and
/// spending it returns `{:error, :output_budget}` (retry with `decode_dirty`). `crc` is the
/// frame's CRC-32C of `body`, or `nil` when the `CRC` flag is clear; `event_count` is the
/// header's, which the EVENTS count must equal.
#[rustler::nif(name = "decode")]
fn decode_nif<'a>(
    env: Env<'a>,
    body: Binary,
    batch_id: Binary,
    crc: Option<u32>,
    event_count: usize,
) -> NifResult<Term<'a>> {
    run(
        env,
        &body,
        &batch_id,
        crc,
        event_count,
        NORMAL_OUTPUT_PER_BODY_BYTE,
    )
}

#[rustler::nif(name = "decode_dirty", schedule = "DirtyCpu")]
fn decode_dirty_nif<'a>(
    env: Env<'a>,
    body: Binary,
    batch_id: Binary,
    crc: Option<u32>,
    event_count: usize,
) -> NifResult<Term<'a>> {
    run(
        env,
        &body,
        &batch_id,
        crc,
        event_count,
        OUTPUT_PER_BODY_BYTE,
    )
}

fn run<'a>(
    env: Env<'a>,
    body: &[u8],
    batch_id: &[u8],
    crc: Option<u32>,
    event_count: usize,
    output_per_byte: usize,
) -> NifResult<Term<'a>> {
    let batch_id = batch_id.try_into().map_err(|_| rustler::Error::BadArg)?;
    let checked = match crc {
        Some(c) if c != crc32c(body) => Err(Error::InvalidFrame),
        _ => build(env, body, batch_id, event_count, output_per_byte),
    };
    Ok(match checked {
        // At the full budget there is nothing to retry with.
        Err(Error::OutputBudget) if output_per_byte == OUTPUT_PER_BODY_BYTE => make_tuple(
            env,
            &[
                atoms::error().encode(env),
                atoms::invalid_frame().encode(env),
            ],
        ),
        Ok(term) => term,
        Err(e) => make_tuple(
            env,
            &[atoms::error().encode(env), error_atom(e).encode(env)],
        ),
    })
}

fn error_atom(e: Error) -> rustler::Atom {
    match e {
        Error::InvalidFrame => atoms::invalid_frame(),
        Error::UnsupportedSection => atoms::unsupported_section(),
        Error::UnsupportedValue => atoms::unsupported_value(),
        Error::UnsupportedWireVersion => atoms::unsupported_wire_version(),
        Error::UnsupportedCodec => atoms::unsupported_codec(),
        Error::UnsupportedDict => atoms::unsupported_dict(),
        Error::BatchTooLarge => atoms::batch_too_large(),
        Error::BodyTooLarge => atoms::body_too_large(),
        Error::OutputBudget => atoms::output_budget(),
    }
}

/// `{:ok, base_ts, event_count, contexts_json, events, warnings, identity, sdk_stats_json}`
fn build<'a>(
    env: Env<'a>,
    body: &[u8],
    batch_id: [u8; 16],
    event_count: usize,
    output_per_byte: usize,
) -> Result<Term<'a>, Error> {
    let mut batch = decode_with(body, batch_id, Some(event_count), output_per_byte)?;
    let nil = atoms::nil().encode(env);
    let mut terms = Terms {
        env,
        strings: vec![None; batch.string_count()],
        uuids: vec![None; batch.uuid_count()],
    };

    let mut buf = Vec::new();
    let mut contexts = Vec::with_capacity(batch.context_count());
    for i in 0..batch.context_count() {
        buf.clear();
        batch.context_json(i, &mut buf)?;
        contexts.push(binary(env, &buf));
    }

    let mut events = Vec::with_capacity(batch.event_count);
    let mut ev = Event::default();
    while batch.next_event(&mut ev)? {
        let opt_str = |terms: &mut Terms<'a>, i: Option<usize>| {
            i.map_or(Ok(nil), |i| terms.string(&batch, i))
        };
        let map = |json: &[u8]| {
            if json.is_empty() {
                nil
            } else {
                binary(env, json)
            }
        };
        let unset = ev
            .unset
            .iter()
            .map(|&k| terms.string(&batch, k))
            .collect::<Result<Vec<_>, _>>()?;
        let mut groups = Vec::with_capacity(ev.groups.len());
        for &(ty, key) in &ev.groups {
            groups.push(make_tuple(
                env,
                &[terms.string(&batch, ty)?, terms.string(&batch, key)?],
            ));
        }
        events.push(make_tuple(
            env,
            &[
                terms.string(&batch, ev.name)?,
                ev.ts_ms.encode(env),
                opt_str(&mut terms, ev.anon)?,
                opt_str(&mut terms, ev.app_user)?,
                ev.session.map_or(Ok(nil), |i| terms.uuid(&batch, i))?,
                ev.context.map_or(nil, |c| c.encode(env)),
                ev.consent.encode(env),
                binary(env, &ev.uuid),
                binary(env, &ev.properties),
                map(&ev.set),
                map(&ev.set_once),
                unset.encode(env),
                groups.encode(env),
            ],
        ));
    }

    let w = batch.warnings;
    let warnings: Vec<Term> = [
        (atoms::non_finite_float(), w.non_finite_float),
        (atoms::timestamp_out_of_range(), w.timestamp_out_of_range),
        (atoms::missing_distinct_id(), w.missing_distinct_id),
        (atoms::string_truncated(), w.string_truncated),
        (atoms::key_too_long(), w.key_too_long),
        (atoms::properties_truncated(), w.properties_truncated),
    ]
    .into_iter()
    .filter(|&(_, n)| n > 0)
    .map(|(k, n)| make_tuple(env, &[k.encode(env), n.encode(env)]))
    .collect();

    let mut identity = Vec::with_capacity(batch.identity.len());
    for &(app_user, token) in &batch.identity {
        identity.push(make_tuple(
            env,
            &[terms.string(&batch, app_user)?, binary(env, token)],
        ));
    }
    let sdk_stats = batch.sdk_stats.as_deref().map_or(nil, |j| binary(env, j));

    Ok(make_tuple(
        env,
        &[
            atoms::ok().encode(env),
            batch.base_ts.encode(env),
            batch.event_count.encode(env),
            contexts.encode(env),
            events.encode(env),
            warnings.encode(env),
            identity.encode(env),
            sdk_stats,
        ],
    ))
}

/// One term per STRINGS / UUIDS entry, built on first use and shared by every event (02 §4.14).
struct Terms<'a> {
    env: Env<'a>,
    strings: Vec<Option<Term<'a>>>,
    uuids: Vec<Option<Term<'a>>>,
}

impl<'a> Terms<'a> {
    fn string(&mut self, batch: &Batch, i: usize) -> Result<Term<'a>, Error> {
        let slot = self.strings.get_mut(i).ok_or(Error::InvalidFrame)?;
        Ok(*slot.get_or_insert_with(|| {
            binary(self.env, batch.string(i).unwrap_or_default().as_bytes())
        }))
    }

    fn uuid(&mut self, batch: &Batch, i: usize) -> Result<Term<'a>, Error> {
        let slot = self.uuids.get_mut(i).ok_or(Error::InvalidFrame)?;
        Ok(*slot.get_or_insert_with(|| binary(self.env, &batch.uuid(i).unwrap_or_default())))
    }
}

fn binary<'a>(env: Env<'a>, bytes: &[u8]) -> Term<'a> {
    let mut bin = NewBinary::new(env, bytes.len());
    bin.as_mut_slice().copy_from_slice(bytes);
    bin.into()
}

/// CRC-32C of `data` for the edge WAL record framing (01 §6.3). `Ket.Wire.crc32c/1` picks the
/// scheduler by size.
#[rustler::nif(name = "crc32c")]
fn crc32c_nif(data: Binary) -> u32 {
    crc32c(&data)
}

#[rustler::nif(name = "crc32c_dirty", schedule = "DirtyCpu")]
fn crc32c_dirty_nif(data: Binary) -> u32 {
    crc32c(&data)
}

/// fsyncs a directory so a file created or renamed in it is durable; OTP cannot open a directory.
#[rustler::nif(name = "fsync_dir", schedule = "DirtyIo")]
fn fsync_dir_nif(env: Env, path: String) -> Term {
    match std::fs::File::open(&path).and_then(|dir| dir.sync_all()) {
        Ok(()) => atoms::ok().encode(env),
        Err(e) => (atoms::error(), e.to_string()).encode(env),
    }
}

/// A KRM native batch (26 §8.2, `Ket.Wire.krm_decode/1`):
/// `{:ok, {batch_id, seq, sent_at_ms, config_version, defs, points, logs, stats, part, parts, otlp}}` with defs
/// `{ref, name, kind, unit, [{key, value}], hash}`, points `{ref, ts_ms, value, min, max, count, p95}` (nil when
/// absent or not finite), logs the encoded `ResourceLogs`, otlp `{signal, body}` pairs and stats a keyword-ordered tuple of the nine counters or nil;
/// `{:error, :invalid_frame | :batch_too_large}`.
#[rustler::nif(name = "krm_decode", schedule = "DirtyCpu")]
fn krm_decode_nif<'a>(env: Env<'a>, body: Binary) -> Term<'a> {
    match krm::decode(&body) {
        Ok(b) => (atoms::ok(), krm_batch(env, &b)).encode(env),
        Err(krm::KrmError::Invalid) => (atoms::error(), atoms::invalid_frame()).encode(env),
        Err(krm::KrmError::TooLarge) => (atoms::error(), atoms::batch_too_large()).encode(env),
    }
}

fn krm_batch<'a>(env: Env<'a>, b: &krm::Batch) -> Term<'a> {
    let defs: Vec<Term> = b
        .defs
        .iter()
        .map(|d| {
            let labels: Vec<(&str, &str)> = d
                .labels
                .iter()
                .map(|l| (l.key.as_str(), l.value.as_str()))
                .collect();
            make_tuple(
                env,
                &[
                    d.r#ref.encode(env),
                    d.name.encode(env),
                    d.kind.encode(env),
                    d.unit.encode(env),
                    labels.encode(env),
                    d.hash.encode(env),
                ],
            )
        })
        .collect();
    let points: Vec<Term> = b
        .points
        .iter()
        .map(|p| {
            make_tuple(
                env,
                &[
                    p.r#ref.encode(env),
                    p.ts_ms.encode(env),
                    finite(Some(p.value)).encode(env),
                    finite(p.min).encode(env),
                    finite(p.max).encode(env),
                    p.count.encode(env),
                    finite(p.p95).encode(env),
                ],
            )
        })
        .collect();
    let logs: Vec<Term> = b.logs.iter().map(|l| binary(env, l)).collect();
    let otlp: Vec<(i32, Term)> = b
        .otlp
        .iter()
        .map(|o| (o.signal, binary(env, &o.body)))
        .collect();
    let stats = match &b.stats {
        None => atoms::nil().encode(env),
        Some(s) => make_tuple(
            env,
            &[
                s.points_collected.encode(env),
                s.series_active.encode(env),
                s.series_dropped.encode(env),
                s.buffer_bytes.encode(env),
                s.buffer_batches.encode(env),
                s.dropped_batches.encode(env),
                s.dropped_points.encode(env),
                s.send_errors.encode(env),
                s.resent_batches.encode(env),
            ],
        ),
    };
    make_tuple(
        env,
        &[
            binary(env, &b.batch_id),
            b.seq.encode(env),
            b.sent_at_ms.encode(env),
            b.config_version.encode(env),
            defs.encode(env),
            points.encode(env),
            logs.encode(env),
            stats,
            b.part.encode(env),
            b.parts.encode(env),
            otlp.encode(env),
        ],
    )
}

// NaN and infinities have no Erlang float: nil (the server drops a point without a value)
fn finite(v: Option<f64>) -> Option<f64> {
    v.filter(|x| x.is_finite())
}

/// The agent's `series_hash` (26 §4.1) of each `{name, [{key, value}]}`, for series the server builds itself (OTLP
/// mode, JSON batches without hashes).
#[rustler::nif(name = "krm_series_hashes", schedule = "DirtyCpu")]
fn krm_series_hashes_nif(series: Vec<(String, Vec<(String, String)>)>) -> Vec<u64> {
    series
        .iter()
        .map(|(name, labels)| krm::series_hash(name, labels))
        .collect()
}

rustler::init!("Elixir.Ket.Wire.Native");
