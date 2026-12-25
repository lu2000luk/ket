# Makes the three signature hands (22 §14.3) from the google/fonts files: python hands.py <dir with the downloads>.
#   ofl/dancingscript/DancingScript[wght].ttf  2.001  SIL OFL 1.1   -> KetHand-Flow
#   ofl/caveat/Caveat[wght].ttf                2.000  SIL OFL 1.1   -> KetHand-Note
#   apache/homemadeapple/HomemadeApple-Regular.ttf 1.001 Apache-2.0 -> KetHand-Ink
# (google/fonts at ba5b6e57). Regular weight, Latin and Cyrillic, no layout features, so the browser (woff2) and the
# PDF (ttf) draw a name the same way; renamed, as the OFL asks of a changed font. Needs fonttools and brotli.
import sys
from pathlib import Path

from fontTools import subset
from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont

HERE = Path(__file__).parent
WEB = HERE / "../../../server/priv/static/sign"
CPS = [*range(0x20, 0x7F), *range(0xA0, 0x250), *range(0x400, 0x460), *range(0x1E00, 0x1F00),
       0x2013, 0x2014, 0x2018, 0x2019, 0x201C, 0x201D, 0x2026]

for source, name in [("DancingScript", "Flow"), ("Caveat", "Note"), ("HomemadeApple", "Ink")]:
    font = TTFont(Path(sys.argv[1]) / f"{source}.ttf", recalcTimestamp=False)
    if "fvar" in font:
        font = instantiateVariableFont(font, {"wght": 400})
    o = subset.Options(layout_features=[], name_IDs=[0, 1, 2, 4, 5, 6, 13, 14], hinting=False, notdef_outline=True,
                       drop_tables=["DSIG", "GSUB", "GPOS", "GDEF", "STAT", "gasp"], recalc_timestamp=False)
    s = subset.Subsetter(o)
    s.populate(unicodes=CPS)
    s.subset(font)
    for r in font["name"].names:
        if r.nameID in (1, 4, 6):
            r.string = f"KetHand-{name}" if r.nameID == 6 else f"Ket Hand {name}"
    font.save(HERE / f"KetHand-{name}.ttf")
    font.flavor = "woff2"
    font.save(WEB / f"hand-{name.lower()}.woff2")
