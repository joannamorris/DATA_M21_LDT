"""Summarise BrainVision .vhdr headers for the m21 LDT Methods section.

Usage:
    python3 vhdr_summary.py FOLDER          # the 56 analysed participants
    python3 vhdr_summary.py FOLDER --all    # every participant found

Searches FOLDER (and subfolders) for *.vhdr files. The participant number is
taken from the file name (S172.vhdr, S172_part1.vhdr, m21_subj101_170919.vhdr).
A recording split into parts repeats the same impedance check in each part's
header, so each participant contributes ONE impedance check: the earliest one.
"""
import sys, re, glob, os, time, statistics as st

ANALYSED = set("""S101 S104 S105 S106 S107 S108 S109 S110 S111 S112 S113 S114
S115 S116 S118 S119 S120 S121 S122 S123 S124 S125 S126 S127 S128 S129 S131
S134 S135 S136 S138 S139 S142 S143 S144 S145 S146 S150 S153 S154 S155 S156
S159 S160 S163 S167 S168 S169 S170 S171 S172 S173 S174 S175 S176 S177""".split())
NONSCALP = {"Mastoid R", "Mastoid L", "HEOG R", "HEOG L", "VEOG L"}

folder = sys.argv[1]
use_all = "--all" in sys.argv[2:]
files = sorted(glob.glob(os.path.join(folder, "**", "*.vhdr"), recursive=True))


def subj_id(name):
    m = re.search(r"(?:^|[^A-Za-z])S(\d{3})", name) or re.search(r"subj(\d+)", name, re.I)
    return f"S{int(m.group(1))}" if m else None


def read(f):
    for attempt in range(4):          # OneDrive may need time to fetch a file
        try:
            with open(f, encoding="utf-8", errors="replace") as fh:
                return fh.read(), None
        except OSError as e:
            err = e.strerror or str(e)
            print(f"  waiting for {os.path.basename(f)} ({err}), retry {attempt + 1}/3",
                  flush=True)
            time.sleep(10)
    return None, err


checks = {}                      # participant -> list of (time, {chan: kOhm}, gnd)
rates, refs, soft, skipped, no_id = set(), set(), set(), [], []
for f in files:
    name = os.path.basename(f)
    sid = subj_id(name)
    if sid is None:
        no_id.append(name); continue
    if not use_all and sid not in ANALYSED:
        continue
    txt, err = read(f)
    if txt is None:
        skipped.append((name, err)); continue
    m = re.search(r"SamplingInterval=(\d+)", txt)
    if m: rates.add(1e6 / int(m.group(1)))
    m = re.search(r"Reference channel:\s*(.+)", txt)
    if m: refs.add(m.group(1).strip())
    m = re.search(r"PyCorder V[\d.]+", txt)
    if m: soft.add(m.group(0))
    t = re.search(r"Impedance \[KOhm\] at (\d+:\d+:\d+)", txt)
    imp = {c.strip(): int(v) for c, v in
           re.findall(r"^\s*\d+\s+([^:\n]+):\s*(\d+)\s*$", txt, re.M)}
    g = re.search(r"^GND:\s*(\d+)", txt, re.M)
    if imp:
        checks.setdefault(sid, []).append((t.group(1) if t else "99:99:99", imp,
                                           int(g.group(1)) if g else None))
    else:
        checks.setdefault(sid, [])

target = sorted(ANALYSED) if not use_all else sorted(checks)
missing = [s for s in target if not checks.get(s)]
used = {s: min(v)[1:] for s, v in checks.items() if v}     # earliest check

scalp = [k for s, (imp, g) in used.items() for c, k in imp.items() if c not in NONSCALP]
allch = [k for s, (imp, g) in used.items() for k in imp.values()]
gnd = [g for s, (imp, g) in used.items() if g is not None]
maxima = sorted(((s, max(v for c, v in imp.items() if c not in NONSCALP))
                 for s, (imp, g) in used.items()), key=lambda t: -t[1])

print()
print(f"Participants: {'all found' if use_all else '56 analysed'}   "
      f"with an impedance check: {len(used)}   missing: {missing or 'none'}")
print("Sampling rate(s), Hz:", sorted(rates), "  Reference:", refs, "  Software:", soft)
for label, vals in (("Scalp electrodes (27)", scalp), ("All 32 channels", allch)):
    if not vals: continue
    print(f"\n{label}: {len(vals)} measurements, median {st.median(vals)} kOhm, "
          f"range {min(vals)}-{max(vals)}")
    for cut in (10, 20, 25, 30, 50):
        print(f"  below {cut:>2} kOhm: {100 * sum(v < cut for v in vals) / len(vals):5.1f}%")
if maxima:
    n_all_under = {c: sum(m < c for _, m in maxima) for c in (25, 50)}
    print(f"\nParticipants with ALL scalp electrodes below 25 kOhm: {n_all_under[25]} "
          f"of {len(maxima)};  below 50 kOhm: {n_all_under[50]} of {len(maxima)}")
    print("Highest per-participant scalp maxima:", maxima[:6])
if gnd:
    print(f"Ground: median {st.median(gnd)} kOhm, range {min(gnd)}-{max(gnd)}")
multi = {s: len(v) for s, v in checks.items() if len(v) > 1}
if multi:
    print("\nParticipants with several headers (earliest check used):", multi)
if no_id:
    print("Files with no recognisable participant number:", no_id)
if skipped:
    print(f"\nSKIPPED {len(skipped)} unreadable file(s):")
    for name, why in skipped:
        print("  ", name, "-", why)
