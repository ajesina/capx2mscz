#!/bin/bash
# Convert a Capella file (.capx) to MuseScore (.mscz).
#
# Fixes what MuseScore's Capella importer drops or mishandles:
#   - tempo (importer ignores it; MuseScore would default to 120 BPM)
#   - piano playback sound (importer omits the instrument id, so MuseScore
#     guesses choir sounds from vocal part names)
#   - swing playback (Capella's hidden "swing" text directive)
#   - title (importer leaves it as a stray staff text instead of putting
#     it in the title frame)
#   - pickup measures (importer cannot load them; we pad them to full
#     bars for the import, then shrink them back to real pickup measures
#     in the MuseScore file)
#
# Refuses with a readable error if the file contains other measures that
# don't match the time signature (e.g. underfull bars) — MuseScore's
# importer cannot load those and would only report a meaningless exit code.
#
# Usage: ./capx2mscz.sh input.capx [output.mscz]
#
# Runs on macOS and on Windows under Git Bash. Set MSCORE_PATH if your
# MuseScore lives somewhere unusual.
set -euo pipefail

if [ $# -lt 1 ]; then
    echo "Usage: $0 input.capx [output.mscz]" >&2
    exit 2
fi
in="$1"
out="${2:-${in%.*}.mscz}"

if [ -e "$out" ]; then
    # Ask on the terminal directly, so the prompt also works when stdin
    # is redirected; without a terminal (e.g. cron), refuse to overwrite.
    if ! { : </dev/tty; } 2>/dev/null; then
        echo "ERROR: $out already exists (no terminal to confirm on)." >&2
        exit 1
    fi
    printf 'Overwrite existing "%s"? [y/N] ' "$out" >/dev/tty
    read -r reply </dev/tty || reply=""
    case "$reply" in
        [yY]|[yY][eE][sS]) ;;
        *) echo "Aborted; $out left untouched." >&2; exit 1 ;;
    esac
fi

# Locate MuseScore (env override, well-known locations, then PATH).
MSCORE="${MSCORE_PATH:-}"
if [ -z "$MSCORE" ]; then
    for cand in \
        "/Applications/MuseScore 4.app/Contents/MacOS/mscore" \
        "/c/Program Files/MuseScore 4/bin/MuseScore4.exe" \
        "/c/Program Files/MuseScore Studio 4/bin/MuseScore4.exe"
    do
        if [ -x "$cand" ]; then
            MSCORE="$cand"
            break
        fi
    done
fi
if [ -z "$MSCORE" ]; then
    for name in mscore MuseScore4 musescore4 musescore; do
        if command -v "$name" >/dev/null 2>&1; then
            MSCORE="$name"
            break
        fi
    done
fi
if [ -z "$MSCORE" ]; then
    echo "ERROR: MuseScore not found. Set MSCORE_PATH to its executable." >&2
    exit 1
fi

# Locate a working Python 3. On Windows, "python3" is often a Microsoft
# Store stub that only prints an ad, so actually try running each one.
PYTHON=()
for cand in "python" "python3" "py -3"; do
    read -r -a try <<<"$cand"
    if "${try[@]}" -c 'import sys; sys.exit(0 if sys.version_info[0] == 3 else 1)' >/dev/null 2>&1; then
        PYTHON=("${try[@]}")
        break
    fi
done
if [ ${#PYTHON[@]} -eq 0 ]; then
    echo "ERROR: no working Python 3 found on PATH." >&2
    exit 1
fi
export PYTHONUTF8=1  # Windows Python otherwise uses a legacy codepage

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Read one line of the pre-flight metadata, tolerating CRLF line ends
# from Windows Python.
meta_line() { sed -n "${1}p" "$tmp/meta" | tr -d '\r'; }

# --- 1. Pre-flight: validate the meter, read tempo/swing/title, pad a
#        pickup measure if there is one. Writes the (possibly padded)
#        capx to $tmp and prints: bpm / swing / pickup length / title. ---
"${PYTHON[@]}" - "$in" "$tmp/in.capx" > "$tmp/meta" <<'ENDPY'
import re, sys, zipfile
from fractions import Fraction
import xml.etree.ElementTree as ET

NS = "{http://www.capella.de/CapXML/4.0}"
ET.register_namespace("", "http://www.capella.de/CapXML/4.0")

def duration_of(dur_el):
    val = Fraction(dur_el.get("base"))
    dots = int(dur_el.get("dots", "0"))
    val *= Fraction(2) - Fraction(1, 2 ** dots)
    tuplet = dur_el.find(f"{NS}tuplet")
    if tuplet is not None:
        count = int(tuplet.get("count"))
        val *= Fraction(2 ** (count.bit_length() - 1), count)
    return val

def measure_len(timesig):
    if timesig in ("C", "c", "allaBreve", "C/"):
        return Fraction(1)
    num, den = timesig.split("/")
    return Fraction(int(num), int(den))

src, dst = sys.argv[1], sys.argv[2]
data = zipfile.ZipFile(src).read("score.xml")
if data.startswith(b"\xef\xbb\xbf"):
    data = data[3:]
root = ET.fromstring(data)

# Tempo: first tempo attribute found anywhere.
tempo = next((el.get("tempo") for el in root.iter() if el.get("tempo")), None)

# Swing: Capella's playback directive is a text object reading "swing".
swing = any((c.text or "").strip().lower() == "swing"
            for c in root.iter(f"{NS}content"))

# Title: the text object with the largest font, ignoring page-number
# placeholders ("#") and tiny text. Subtitle: the next-largest real text
# (more than a few characters, so music-font glyphs don't count) in the
# same drawObjects group as the title.
title, subtitle, best, title_group = "", "", 13, None
for group in root.iter(f"{NS}drawObjects"):
    for text_el in group.iter(f"{NS}text"):
        font = text_el.find(f"{NS}font")
        content = text_el.find(f"{NS}content")
        if font is None or content is None:
            continue
        h = int(float(font.get("height", "0")))
        txt = "".join(content.itertext()).strip()
        if h > best and len(txt) > 1 and txt != "#":
            best, title, title_group = h, txt, group
if title_group is not None:
    sub_best = 0
    for text_el in title_group.iter(f"{NS}text"):
        font = text_el.find(f"{NS}font")
        content = text_el.find(f"{NS}content")
        if font is None or content is None:
            continue
        h = int(float(font.get("height", "0")))
        txt = "".join(content.itertext()).strip()
        if txt != title and len(txt) > 3 and sub_best < h < best:
            sub_best, subtitle = h, txt

# Composer: a text in the first system that is right-aligned, multi-line,
# or carries composer-style wording (Arr./Trad./Comp. or a year) — and is
# not the title, subtitle, or a hidden playback directive. If several
# match, take the topmost one.
composer, comp_y = "", None
first_system = next(iter(root.find(f"{NS}systems")), None)
if first_system is not None:
    claimed = {" ".join(title.split()), " ".join(subtitle.split())}
    for text_el in first_system.iter(f"{NS}text"):
        font = text_el.find(f"{NS}font")
        content = text_el.find(f"{NS}content")
        if font is None or content is None:
            continue
        if font.get("color", "") == "FFFFFF":
            continue
        raw = "".join(content.itertext()).strip()
        if len(raw) <= 3 or " ".join(raw.split()) in claimed:
            continue
        if int(float(font.get("height", "0"))) >= best:
            continue
        if ("\n" in raw or text_el.get("align") == "right"
                or re.search(r"\b(arr|trad|comp|bearb)\b\.?|\b\d{4}\b",
                             raw, re.I)):
            y = float(text_el.get("y", "0"))
            if comp_y is None or y < comp_y:
                comp_y, composer = y, raw
composer_lines = [" ".join(l.split()) for l in composer.split("\n")]
composer_lines = [l for l in composer_lines if len(l) > 1]
composer = "\\n".join(composer_lines)  # escaped: meta file is line-based

# Meter check: every span between explicit barlines must be a whole
# number of measures. Spans are tracked per staff across systems.
violations = []      # (ordinal, system, approx bar, staff, span, timesig)
timesig_by_staff, bar_by_staff, ordinal_by_staff = {}, {}, {}

def close_span(desc, span, sys_i):
    ts = timesig_by_staff.get(desc)
    if ts is None or span == 0:
        return
    mlen = measure_len(ts)
    n, rem = divmod(span, mlen)
    ordinal = ordinal_by_staff.get(desc, 0)
    bar = bar_by_staff.get(desc, 1)
    if rem != 0:
        violations.append((ordinal, sys_i, bar, desc, span, ts))
    ordinal_by_staff[desc] = ordinal + 1
    bar_by_staff[desc] = bar + int(n) + (1 if rem else 0)

for sys_i, system in enumerate(root.find(f"{NS}systems"), start=1):
    for staff in system.find(f"{NS}staves"):
        desc = staff.get("layout", "?")
        for voice in staff.find(f"{NS}voices") or []:
            objs = voice.find(f"{NS}noteObjects")
            if objs is None:
                continue
            span = Fraction(0)
            for obj in objs:
                tag = obj.tag.replace(NS, "")
                if tag in ("timeSign", "barline"):
                    if tag == "timeSign":
                        close_span(desc, span, sys_i)
                        timesig_by_staff[desc] = obj.get("time")
                    else:
                        close_span(desc, span, sys_i)
                    span = Fraction(0)
                elif tag in ("chord", "rest"):
                    d = obj.find(f"{NS}duration")
                    if d is not None:
                        span += duration_of(d)
            close_span(desc, span, sys_i)
            span = Fraction(0)

# A pickup is the one auto-fixable violation: every offending span is the
# FIRST span of its staff, and all leave the same remainder.
pickup = Fraction(0)
if violations:
    mlens = {measure_len(v[5]) for v in violations}
    rems = {v[4] % measure_len(v[5]) for v in violations}
    if (all(v[0] == 0 for v in violations)
            and len(mlens) == 1 and len(rems) == 1):
        pickup = rems.pop()
        pad = mlens.pop() - pickup
        # Pad every voice of the first system with rests, largest first.
        parts = []
        while pad:
            p = Fraction(1)
            while p > pad:
                p /= 2
            parts.append(p)
            pad -= p
        first_system = list(root.find(f"{NS}systems"))[0]
        for staff in first_system.find(f"{NS}staves"):
            for voice in staff.find(f"{NS}voices") or []:
                objs = voice.find(f"{NS}noteObjects")
                if objs is None:
                    continue
                pos = next((i for i, o in enumerate(objs)
                            if o.tag.replace(NS, "") in ("chord", "rest")),
                           len(list(objs)))
                for p in reversed(parts):
                    rest = ET.Element(f"{NS}rest")
                    ET.SubElement(rest, f"{NS}duration", {"base": str(p)})
                    objs.insert(pos, rest)
    else:
        print("ERROR: the meter in this file is not directly convertible — "
              "MuseScore's importer cannot load measures that don't fill "
              "their time signature:", file=sys.stderr)
        seen = []
        for _, sys_i, bar, desc, span, ts in violations:
            msg = (f"  line {sys_i}, around measure {bar} ({desc}): "
                   f"content lasts {span} whole notes, not a whole "
                   f"number of {ts} measures")
            if msg not in seen:
                seen.append(msg)
        for msg in seen[:8]:
            print(msg, file=sys.stderr)
        if len(seen) > 8:
            print(f"  ... and {len(seen) - 8} more places", file=sys.stderr)
        print("Fix the notation in Capella (or accept that this file needs "
              "manual conversion).", file=sys.stderr)
        sys.exit(1)

with zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED) as z:
    z.writestr("score.xml",
               ET.tostring(root, encoding="utf-8", xml_declaration=True))

print(tempo or 120)
print(1 if swing else 0)
print(pickup)
print(" ".join(title.split()))
print(" ".join(subtitle.split()))
print(composer)
ENDPY

bpm=$(meta_line 1)
swing=$(meta_line 2)
pickup=$(meta_line 3)
title=$(meta_line 4)
subtitle=$(meta_line 5)
composer=$(meta_line 6)

# --- 2. Import via MuseScore, to an uncompressed .mscx we can edit. ---
"$MSCORE" -o "$tmp/score.mscx" "$tmp/in.capx" 2>/dev/null

# --- 3. Patch the MuseScore XML: piano sound, invisible tempo marking,
#        proper title frame, and restore the real pickup measure. ---
"${PYTHON[@]}" - "$tmp/score.mscx" "$bpm" "$pickup" "$title" "$subtitle" "$composer" <<'ENDPY'
import sys
from fractions import Fraction
import xml.etree.ElementTree as ET

path, bpm, pickup, title, subtitle, composer = sys.argv[1:7]
composer = composer.replace("\\n", "\n")
tree = ET.parse(path)
score = tree.getroot().find("Score")
staves = score.findall("Staff")

# Piano playback sound for every part.
for instr in score.iter("Instrument"):
    instr.set("id", "piano")
    iid = ET.Element("instrumentId")
    iid.text = "keyboard.piano"
    instr.insert(0, iid)

# Title/subtitle/composer: set the meta tags, put real texts into the
# title frame, and drop the stray staff-text copies the importer created.
if title or subtitle or composer:
    for mt in score.findall("metaTag"):
        if mt.get("name") == "workTitle" and title:
            mt.text = title
        elif mt.get("name") == "subtitle" and subtitle:
            mt.text = subtitle
        elif mt.get("name") == "composer" and composer:
            mt.text = ", ".join(composer.split("\n"))
    vbox = staves[0].find("VBox")
    if vbox is None:
        vbox = ET.Element("VBox")
        ET.SubElement(vbox, "height").text = "10"
        staves[0].insert(0, vbox)
    for t in list(vbox.findall("Text")):  # imported page-number junk
        te = t.find("text")
        if te is not None and "".join(te.itertext()).strip() == "#":
            vbox.remove(t)
    children = list(vbox)
    idx = next((i for i, c in enumerate(children) if c.tag == "Text"),
               len(children))
    for style, content in [("title", title), ("subtitle", subtitle),
                           ("composer", composer)]:
        if not content:
            continue
        t = ET.Element("Text")
        ET.SubElement(t, "style").text = style
        ET.SubElement(t, "text").text = content
        vbox.insert(idx, t)
        idx += 1
    def norm(s):
        return " ".join(t for t in s.split() if any(c.isalnum() for c in t))
    claimed = {norm(s) for s in (title, subtitle, composer) if s}
    for measure in score.iter("Measure"):
        for voice in measure.findall("voice"):
            for st in list(voice.findall("StaffText")):
                te = st.find("text")
                if te is not None and \
                        norm("".join(te.itertext())) in claimed:
                    voice.remove(st)

# Invisible tempo marking at the very start (invisible elements still
# drive playback).
first_voice = staves[0].find("Measure").find("voice")
tempo = ET.Element("Tempo")
ET.SubElement(tempo, "tempo").text = f"{float(bpm) / 60:g}"
ET.SubElement(tempo, "followText").text = "1"
ET.SubElement(tempo, "visible").text = "0"
text = ET.SubElement(tempo, "text")
sym = ET.SubElement(text, "sym")
sym.text = "metNoteQuarterUp"
sym.tail = f" = {bpm}"
insert_at = next((i for i, c in enumerate(list(first_voice))
                  if c.tag not in ("KeySig", "TimeSig", "Clef")), 0)
first_voice.insert(insert_at, tempo)

# Pickup: remove the padding rests we added before the import and shrink
# the first measure to the true pickup length.
if pickup != "0":
    r = Fraction(pickup)
    NAMES = {"whole": Fraction(1), "half": Fraction(1, 2),
             "quarter": Fraction(1, 4), "eighth": Fraction(1, 8),
             "16th": Fraction(1, 16), "32nd": Fraction(1, 32),
             "64th": Fraction(1, 64), "breve": Fraction(2)}
    default_mlen = None
    for staff in staves:
        for ts in staff.find("Measure").iter("TimeSig"):
            n, d = ts.find("sigN"), ts.find("sigD")
            if n is not None and d is not None:
                default_mlen = Fraction(int(n.text), int(d.text))
                break
        if default_mlen is not None:
            break
    for staff in staves:
        measure = staff.find("Measure")
        for voice in measure.findall("voice"):
            removed, mlen = Fraction(0), default_mlen
            for el in list(voice):
                if el.tag == "TimeSig":
                    n = el.find("sigN")
                    d = el.find("sigD")
                    if n is not None and d is not None:
                        mlen = Fraction(int(n.text), int(d.text))
                elif el.tag == "Rest":
                    dt = el.find("durationType").text
                    if dt == "measure":
                        # Padding + a rest-only pickup merged into one
                        # full-measure rest: replace it with rests of just
                        # the pickup length.
                        if mlen is None:
                            sys.exit("pickup fix: full-measure rest before "
                                     "the time signature")
                        pos = list(voice).index(el)
                        voice.remove(el)
                        rev = {v: k for k, v in NAMES.items()}
                        left = r
                        while left:
                            p = Fraction(1)
                            while p > left:
                                p /= 2
                            rest = ET.Element("Rest")
                            ET.SubElement(rest, "durationType").text = rev[p]
                            voice.insert(pos, rest)
                            pos += 1
                            left -= p
                        removed = mlen - r
                        break
                    dots = el.find("dots")
                    ndots = int(dots.text) if dots is not None else 0
                    voice.remove(el)
                    removed += NAMES[dt] * (Fraction(2)
                                            - Fraction(1, 2 ** ndots))
                    if mlen is not None and removed == mlen - r:
                        break
                elif el.tag == "Chord":
                    sys.exit("pickup fix: found a note before the padding "
                             "rests were fully removed")
            if mlen is None or removed != mlen - r:
                sys.exit("pickup fix: could not remove the padding rests "
                         "cleanly")
        measure.set("len", str(r))
        irr = ET.Element("irregular")
        irr.text = "1"
        measure.insert(0, irr)

tree.write(path, encoding="UTF-8", xml_declaration=True)
ENDPY

# --- 4. Repackage as .mscz. ---
"$MSCORE" -o "$out" "$tmp/score.mscx" 2>/dev/null

# --- 5. Swing playback: MuseScore keeps playback style in score_style.mss
#        inside the .mscz, so patch that zip member directly. ---
if [ "$swing" = 1 ]; then
    "${PYTHON[@]}" - "$out" <<'ENDPY'
import os, sys, zipfile
path = sys.argv[1]
tmp = path + ".tmp"
with zipfile.ZipFile(path) as zin, zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED) as zout:
    for item in zin.infolist():
        data = zin.read(item.filename)
        if item.filename.endswith(".mss"):
            text = data.decode("utf-8")
            text = text.replace("<swingUnit></swingUnit>",
                                "<swingUnit>eighth</swingUnit>")
            text = text.replace("<swingRatio>60</swingRatio>",
                                "<swingRatio>66</swingRatio>")
            data = text.encode("utf-8")
        zout.writestr(item, data)
os.replace(tmp, path)
ENDPY
fi

extras=""
[ "$swing" = 1 ] && extras="$extras, swing playback"
[ "$pickup" != 0 ] && extras="$extras, pickup measure of $pickup"
[ -n "$title" ] && extras="$extras, title \"$title\""
[ -n "$subtitle" ] && extras="$extras, subtitle \"$subtitle\""
[ -n "$composer" ] && extras="$extras, composer \"${composer//\\n/ / }\""
echo "Wrote $out ($bpm BPM, piano sound$extras)"
