//! PDF text extraction for the AI `file-parser` plugin's `pdf-text` engine (04 §25.2), on lopdf (MIT).
//!
//! Reads at most `max_pages` pages in page order and keeps at most `max_bytes` bytes of text (cut on a
//! character boundary). The input itself is capped at [`MAX_INPUT`]. A page whose text cannot be decoded
//! contributes nothing; a file that does not parse is [`PdfError::BadPdf`].

use lopdf::Document;

/// Largest PDF accepted (the proxy's request body cap).
pub const MAX_INPUT: usize = 32 * 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PdfError {
    /// Not a PDF lopdf can read (or over [`MAX_INPUT`]).
    BadPdf,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PdfText {
    pub text: String,
    /// Pages in the document.
    pub pages: u32,
    /// Pages whose text was read.
    pub read: u32,
    /// Pages or text were cut by the limits.
    pub truncated: bool,
}

/// The text of the first `max_pages` pages of `bytes`, at most `max_bytes` bytes of it.
pub fn pdf_text(bytes: &[u8], max_pages: u32, max_bytes: usize) -> Result<PdfText, PdfError> {
    if bytes.len() > MAX_INPUT {
        return Err(PdfError::BadPdf);
    }
    let doc = Document::load_mem(bytes).map_err(|_| PdfError::BadPdf)?;
    let numbers: Vec<u32> = doc.get_pages().keys().copied().collect();
    let pages = u32::try_from(numbers.len()).unwrap_or(u32::MAX);
    let mut text = String::new();
    let mut read = 0u32;
    let mut truncated = pages > max_pages;

    for n in numbers.iter().take(max_pages as usize) {
        let page = doc.extract_text(&[*n]).unwrap_or_default();
        read += 1;
        let room = max_bytes.saturating_sub(text.len());
        if page.len() > room {
            let mut cut = room;
            while cut > 0 && !page.is_char_boundary(cut) {
                cut -= 1;
            }
            text.push_str(page.get(..cut).unwrap_or(""));
            truncated = true;
            break;
        }
        text.push_str(&page);
    }

    Ok(PdfText {
        text,
        pages,
        read,
        truncated,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_non_pdf() {
        assert_eq!(pdf_text(b"not a pdf", 10, 1000), Err(PdfError::BadPdf));
    }
}
