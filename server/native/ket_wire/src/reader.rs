//! Primitive encodings (02 §4.2) over a forward-only byte cursor.

use crate::Error;

#[derive(Clone, Copy, Default)]
pub struct Reader<'a>(&'a [u8]);

impl<'a> Reader<'a> {
    pub fn new(buf: &'a [u8]) -> Self {
        Reader(buf)
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    pub fn u8(&mut self) -> Result<u8, Error> {
        let (&b, rest) = self.0.split_first().ok_or(Error::InvalidFrame)?;
        self.0 = rest;
        Ok(b)
    }

    pub fn bytes(&mut self, n: usize) -> Result<&'a [u8], Error> {
        let (head, rest) = self.0.split_at_checked(n).ok_or(Error::InvalidFrame)?;
        self.0 = rest;
        Ok(head)
    }

    pub fn array<const N: usize>(&mut self) -> Result<[u8; N], Error> {
        self.bytes(N)?.try_into().map_err(|_| Error::InvalidFrame)
    }

    pub fn u16le(&mut self) -> Result<u16, Error> {
        Ok(u16::from_le_bytes(self.array()?))
    }

    pub fn u32le(&mut self) -> Result<u32, Error> {
        Ok(u32::from_le_bytes(self.array()?))
    }

    pub fn u64le(&mut self) -> Result<u64, Error> {
        Ok(u64::from_le_bytes(self.array()?))
    }

    /// LEB128, at most 10 bytes, the 10th ≤ 0x01; non-minimal encodings are accepted.
    pub fn uvarint(&mut self) -> Result<u64, Error> {
        let mut v = 0u64;
        for shift in (0..70).step_by(7) {
            let b = self.u8()?;
            if shift == 63 && b > 1 {
                return Err(Error::InvalidFrame);
            }
            v |= u64::from(b & 0x7f) << shift;
            if b & 0x80 == 0 {
                return Ok(v);
            }
        }
        Err(Error::InvalidFrame)
    }

    pub fn svarint(&mut self) -> Result<i64, Error> {
        let u = self.uvarint()?;
        Ok(((u >> 1) as i64) ^ -((u & 1) as i64))
    }

    /// A `uvarint` used as a table index or length.
    pub fn index(&mut self) -> Result<usize, Error> {
        usize::try_from(self.uvarint()?).map_err(|_| Error::InvalidFrame)
    }

    /// An optional `ref`: 0 = absent, k = table[k-1].
    pub fn opt_ref(&mut self, table_len: usize) -> Result<Option<usize>, Error> {
        match self.index()? {
            0 => Ok(None),
            k if k <= table_len => Ok(Some(k - 1)),
            _ => Err(Error::InvalidFrame),
        }
    }

    /// An element count, checked against the bytes left before anything is allocated.
    pub fn count(&mut self, min_elem_size: usize) -> Result<usize, Error> {
        let n = self.index()?;
        match n.checked_mul(min_elem_size) {
            Some(bytes) if bytes <= self.0.len() => Ok(n),
            _ => Err(Error::InvalidFrame),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn varints() {
        let mut r = Reader::new(&[0x00, 0x7f, 0xdc, 0x0b, 0x80, 0x00]);
        assert_eq!(r.uvarint(), Ok(0));
        assert_eq!(r.uvarint(), Ok(127));
        assert_eq!(r.uvarint(), Ok(1500));
        assert_eq!(r.uvarint(), Ok(0), "non-minimal is accepted");

        let max = [0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01];
        assert_eq!(Reader::new(&max).uvarint(), Ok(u64::MAX));
        let mut over = max;
        over[9] = 0x02;
        assert_eq!(Reader::new(&over).uvarint(), Err(Error::InvalidFrame));
        assert_eq!(Reader::new(&[0x80; 11]).uvarint(), Err(Error::InvalidFrame));
        assert_eq!(Reader::new(&[0x80]).uvarint(), Err(Error::InvalidFrame));

        let mut z = Reader::new(&[0x00, 0x01, 0x02, 0x05]);
        assert_eq!(
            [z.svarint(), z.svarint(), z.svarint(), z.svarint()],
            [Ok(0), Ok(-1), Ok(1), Ok(-3)]
        );
        assert_eq!(Reader::new(&max).svarint(), Ok(i64::MIN));
    }

    #[test]
    fn counts_are_bounded_by_remaining_bytes() {
        assert_eq!(Reader::new(&[0x02, 0, 0]).count(1), Ok(2));
        assert_eq!(
            Reader::new(&[0x03, 0, 0]).count(1),
            Err(Error::InvalidFrame)
        );
        let huge = [0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01];
        assert_eq!(Reader::new(&huge).count(16), Err(Error::InvalidFrame));
    }
}
