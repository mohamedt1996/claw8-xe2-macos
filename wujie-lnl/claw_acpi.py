#!/usr/bin/env python3
"""ACPI helpers for the MSI Claw 8 AI+ port of the Wujie 14 / H3C MegaBook Lunar Lake EFI.

Reads the Claw's own ACPI tables (dumped on Windows by windows/Dump-ClawAcpi.ps1, or any acpidump/SSDTTime folder)
and works out what the Wujie EFI did by hand for its laptop:

  * Lunar Lake firmware publishes an x2APIC-only MADT (type 9/10 entries). macOS needs Local APIC (type 0/4) entries,
    so make_lapic_madt() rewrites the Claw's own MADT entry for entry (IDs, flags and IOAPIC/ISO entries unchanged).
  * The DSDT declares 48 processor devices (PR00..PR47) but the MADT enables 8. hidden_processor_patches() returns
    "ACPI0007" -> "XCPI0007" renames for every processor whose _UID is not enabled in the MADT.
  * presence checks (STAS, LPCB, SBUS/MCHC, GPI0 _STA, an existing EC device, PNP0D80) decide which of the Wujie
    SSDTs can be loaded on the Claw without errors.

usage:  claw_acpi.py report <dump dir>
        claw_acpi.py madt <APIC table> <out.aml>
"""
import os
import re
import struct
import sys

HDR = struct.Struct("<4sIBB6s8sI4sI")   # signature, length, revision, checksum, oem id, oem table id, oem rev, creator
MADT_FIXED = 44                          # header (36) + local APIC address + flags


class Table:
    def __init__(self, data: bytes, path: str = ""):
        if len(data) < 36:
            raise ValueError(f"{path}: {len(data)} bytes, not an ACPI table")
        sig, length, rev, _, oem, oem_tid, *_ = HDR.unpack_from(data)
        if length > len(data) or length < 36:
            raise ValueError(f"{path}: header length {length}, file {len(data)}")
        self.data = data[:length]
        self.path = path
        self.sig = sig.decode("ascii", "replace")
        self.revision = rev
        self.oem_id = oem
        self.oem_table_id = oem_tid

    def __repr__(self):
        return f"{self.sig}({self.oem_table_id.decode('ascii', 'replace').rstrip()}, {len(self.data)} bytes)"


def checksum_fix(data: bytearray) -> bytearray:
    data[9] = 0
    data[9] = (-sum(data)) & 0xFF
    return data


def load_dump(folder: str) -> list:
    """Every ACPI table under folder (any extension; identified by its header)."""
    tables = []
    for dirpath, _, files in os.walk(folder):
        for f in sorted(files):
            p = os.path.join(dirpath, f)
            if os.path.getsize(p) < 36 or os.path.getsize(p) > 4 << 20:
                continue
            with open(p, "rb") as fh:
                data = fh.read()
            if not re.fullmatch(rb"[A-Z0-9_]{4}", data[:4]):
                continue
            try:
                tables.append(Table(data, p))
            except ValueError:
                continue
    return tables


def find(tables: list, sig: str) -> list:
    return [t for t in tables if t.sig == sig]


# ---------------------------------------------------------------- MADT
def madt_entries(madt: bytes):
    off = MADT_FIXED
    while off + 2 <= len(madt):
        typ, ln = madt[off], madt[off + 1]
        if ln < 2 or off + ln > len(madt):
            raise ValueError(f"MADT entry at {off:#x}: bad length {ln}")
        yield off, typ, madt[off:off + ln]
        off += ln


def madt_cpus(madt: bytes) -> list:
    """[(uid, apic_id, flags, type)] for local APIC (0) and x2APIC (9) entries."""
    out = []
    for _, typ, e in madt_entries(madt):
        if typ == 0:
            out.append((e[2], e[3], struct.unpack_from("<I", e, 4)[0], 0))
        elif typ == 9:
            apic, flags, uid = struct.unpack_from("<III", e, 4)
            out.append((uid, apic, flags, 9))
    return out


def enabled_uids(madt: bytes) -> set:
    return {uid for uid, _, flags, _ in madt_cpus(madt) if flags & 3}


def needs_lapic(madt: bytes) -> bool:
    types = {typ for _, typ, _ in madt_entries(madt)}
    return 9 in types and 0 not in types


def make_lapic_madt(madt: bytes) -> bytes:
    """x2APIC (9) -> Local APIC (0), x2APIC NMI (10) -> Local APIC NMI (4); every other entry copied unchanged.

    Disabled processors (flags bits 0-1 clear) are dropped, as in the Wujie / H3C tables. Raises if an ID does not fit
    in a byte (then the firmware really needs x2APIC and this approach does not apply)."""
    out = bytearray(madt[:MADT_FIXED])
    for off, typ, e in madt_entries(madt):
        if typ == 9:
            apic, flags, uid = struct.unpack_from("<III", e, 4)
            if not flags & 3:
                continue
            if apic > 0xFE or uid > 0xFE:
                raise ValueError(f"x2APIC entry uid {uid} apic {apic:#x} does not fit a Local APIC entry")
            out += struct.pack("<BBBBI", 0, 8, uid, apic, flags)
        elif typ == 10:
            flags, uid, lint = struct.unpack_from("<HIB", e, 2)
            if uid != 0xFFFFFFFF and uid > 0xFE:
                raise ValueError(f"x2APIC NMI uid {uid} does not fit a Local APIC NMI entry")
            out += struct.pack("<BBBHB", 4, 6, 0xFF if uid == 0xFFFFFFFF else uid, flags, lint)
        else:
            out += e
    struct.pack_into("<I", out, 4, len(out))
    return bytes(checksum_fix(out))


def make_x2apic_madt(madt: bytes) -> bytes:
    """Inverse of make_lapic_madt (tests and CI: rebuilds an x2APIC-only firmware MADT from a converted one)."""
    out = bytearray(madt[:MADT_FIXED])
    for _, typ, e in madt_entries(madt):
        if typ == 0:
            out += struct.pack("<BBHIII", 9, 16, 0, e[3], struct.unpack_from("<I", e, 4)[0], e[2])
        elif typ == 4:
            uid = 0xFFFFFFFF if e[2] == 0xFF else e[2]
            out += struct.pack("<BBHIB3s", 10, 12, struct.unpack_from("<H", e, 3)[0], uid, e[5], bytes(3))
        else:
            out += e
    struct.pack_into("<I", out, 4, len(out))
    return bytes(checksum_fix(out))


# ---------------------------------------------------------------- processors in the DSDT/SSDTs
PROC_RE = re.compile(rb"([A-Z_][A-Z0-9_]{3})\x08_HID\x0dACPI0007\x00")


def _aml_int(data: bytes, off: int):
    op = data[off]
    if op == 0x00:
        return 0
    if op == 0x01:
        return 1
    if op == 0x0A:
        return data[off + 1]
    if op == 0x0B:
        return struct.unpack_from("<H", data, off + 1)[0]
    if op == 0x0C:
        return struct.unpack_from("<I", data, off + 1)[0]
    if op == 0x0D:
        end = data.index(b"\x00", off + 1)
        s = data[off + 1:end]
        return int(s) if s.isdigit() else None
    return None


def processor_devices(table: Table) -> list:
    """[(name, uid or None, find bytes)] for each Device with Name(_HID, "ACPI0007")."""
    out = []
    d = table.data
    for m in PROC_RE.finditer(d):
        uid = None
        u = d.find(b"\x08_UID", m.end(), m.end() + 48)
        if u >= 0:
            try:
                uid = _aml_int(d, u + 5)
            except (IndexError, ValueError):
                uid = None
        out.append((m.group(1).decode(), uid, m.group(0)))
    return out


def hidden_processor_patches(tables: list, uids: set) -> list:
    """OpenCore ACPI > Patch entries hiding processor devices that the MADT does not enable."""
    patches = []
    for t in tables:
        if t.sig not in ("DSDT", "SSDT"):
            continue
        for name, uid, find_b in processor_devices(t):
            if uid is None or uid in uids:
                continue
            if t.data.count(find_b) != 1:
                continue
            patches.append({
                "Comment": f"[claw] Hide processor {name} (UID {uid}): not enabled in the MADT",
                "Find": find_b, "Replace": find_b.replace(b"ACPI0007", b"XCPI0007"),
                "TableSignature": t.sig.encode(), "OemTableId": t.oem_table_id, "Count": 1,
            })
    return patches


# ---------------------------------------------------------------- presence checks
GPI0_STA = bytes.fromhex("5f5354410" "0a447535441085f55494400")     # Method(_STA){Return(GSTA)} Name(_UID, Zero)
EISA_PNP0C09 = bytes.fromhex("0c41d00c09")                            # EisaId("PNP0C09")


def device_named(blob: bytes, name: bytes) -> bool:
    """Is there a Device (5B 82 PkgLength NameSeg) whose NameSeg is name? (PkgLength is 1-4 bytes.)"""
    for m in re.finditer(re.escape(b"\x5b\x82"), blob):
        lead = blob[m.end():m.end() + 1]
        if not lead:
            continue
        n = (lead[0] >> 6) + 1
        if blob[m.end() + n:m.end() + n + 4] == name:
            return True
    return False


def checks(tables: list) -> dict:
    dsdt = find(tables, "DSDT")
    blob = b"".join(t.data for t in tables if t.sig in ("DSDT", "SSDT"))
    d0 = dsdt[0].data if dsdt else b""
    return {
        "dsdt": bool(dsdt),
        "STAS": b"STAS" in blob,
        "PC00.LPCB": b"PC00" in blob and device_named(blob, b"LPCB"),
        "EC device named EC": device_named(blob, b"EC__"),
        "PNP0C09 EC": EISA_PNP0C09 in blob,
        "SBUS": device_named(blob, b"SBUS"),
        "MCHC": device_named(blob, b"MCHC"),
        "GPI0 _STA pattern": d0.count(GPI0_STA) == 1,
        "_OSI calls": blob.count(b"_OSI"),
        "PNP0D80": b"PNP0D80" in blob or bytes.fromhex("0c41d00d80") in blob,
        "LID0": device_named(blob, b"LID0"),
    }


def report(folder: str) -> str:
    tables = load_dump(folder)
    lines = [f"tables: {', '.join(repr(t) for t in tables) or 'none'}"]
    apic = find(tables, "APIC")
    if apic:
        m = apic[0].data
        cpus = madt_cpus(m)
        lines.append(f"MADT: {len(m)} bytes, {'x2APIC only -> needs Local APIC rewrite' if needs_lapic(m) else 'has Local APIC entries'}")
        lines.append("  cpus (uid, apic id, flags, type): " + ", ".join(f"({u},{a:#x},{f},{t})" for u, a, f, t in cpus))
        patches = hidden_processor_patches(tables, enabled_uids(m))
        lines.append(f"processors to hide: {len(patches)} ({', '.join(p['Comment'].split()[3] for p in patches)})")
    else:
        lines.append("MADT: missing from the dump")
    for k, v in checks(tables).items():
        lines.append(f"{k}: {v}")
    return "\n".join(lines)


def main(argv):
    if len(argv) >= 3 and argv[1] == "report":
        print(report(argv[2]))
    elif len(argv) >= 4 and argv[1] == "madt":
        with open(argv[2], "rb") as f:
            t = Table(f.read(), argv[2])
        with open(argv[3], "wb") as f:
            f.write(make_lapic_madt(t.data))
        print(f"wrote {argv[3]}")
    else:
        print(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
