//! `Ket.Wire.Native`: decoded batches as Erlang terms (02 §4.14). All binaries are fresh copies,
//! so nothing returned references the request body.

use crate::{
    Batch, Error, Event, NORMAL_OUTPUT_PER_BODY_BYTE, OUTPUT_PER_BODY_BYTE, crc32c, decode_with,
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

rustler::init!("Elixir.Ket.Wire.Native");
