"""
Win11Forge Linux engine.

Same job as modules/Forge.Core.psm1, built on Linux tools instead of DISM:
  wimlib-imagex   (wimtools)            export / edit / apply Windows images
  hivexregedit    (libwin-hivex-perl)   edit offline registry hives
  7z (p7zip / 7zip)                     read the source ISO (Microsoft ISOs keep their files in UDF only)
  xorriso                               write the new ISO
  parted, mkfs.vfat, mkfs.ntfs          only for Windows To Go and writing a USB installer (needs root)

Differences from the Windows engine, by necessity:
  * Store apps are blocked offline (Deprovisioned registry keys, so they never install for the
    new account) and physically removed by firstlogon.ps1 on the first boot.
  * Drivers are staged in C:\\Windows\\Setup\\Drivers and installed by pnputil during setup (specialize pass,
    before the first desktop); for ISO output the extra driver folders also go in \\$WinPEDriver$ so Windows
    Setup itself sees them. Laptop folders (drivers/<laptop>/) go in the image only, not in Setup.
  * Windows To Go drives get their final boot files from Microsoft's bcdboot on the first boot,
    via a one-time mini Windows PE taken from the ISO. UEFI boot only.
"""
import fnmatch
import hashlib
import io
import json
import os
import re
import shutil
import struct
import subprocess
import tempfile
import time
import urllib.request
import zipfile
from pathlib import Path
from xml.sax.saxutils import escape

ROOT = Path(__file__).resolve().parent.parent
CONFIG = ROOT / "config"
DRIVERS = ROOT / "drivers"
RST_INF = re.compile(r"(?i)^iastor\w*\.inf$")   # Intel RST/VMD driver (iaStorVD, iaStorAC, ...)

TOOLS_ISO = ["wimlib-imagex", "hivexregedit", "xorriso", "7z"]
TOOLS_USB = ["parted", "mkfs.vfat", "wimlib-imagex", "lsblk", "wipefs", "mount", "umount", "findmnt"]
SYSTEM_MOUNTS = {"/", "/boot", "/boot/efi", "/efi", "/home", "/usr", "/var", "/opt", "/srv", "[SWAP]"}
FAT32_MAX = 4 * 1024 ** 3 - 1
USB_LAYOUTS = ("exfat", "fat32")  # write_usb: FAT32 boot + exFAT data (default), or one FAT32 partition
TOOLS_WTG = ["wimlib-imagex", "hivexregedit", "xorriso", "7z", "parted", "mkfs.vfat", "mkfs.ntfs", "lsblk", "wipefs", "mount", "umount"]
SPLIT_LIMIT = 4000 * 1024 * 1024
HIVE_PREFIX = {"SOFT": r"HKEY_LOCAL_MACHINE\SOFTWARE", "SYS": r"HKEY_LOCAL_MACHINE\SYSTEM", "USER": r"HKEY_CURRENT_USER"}
HIVE_FILE = {"SOFT": "SOFTWARE", "SYS": "SYSTEM", "USER": "NTUSER.DAT"}
HIVE_WIM_PATH = {"SOFT": "/Windows/System32/config/SOFTWARE", "SYS": "/Windows/System32/config/SYSTEM", "USER": "/Users/Default/NTUSER.DAT"}

# Common Linux (IANA) zones -> Windows time zone ids, used for the default only.
TZ_MAP = {
    "UTC": "UTC", "Etc/UTC": "UTC", "Europe/London": "GMT Standard Time", "Europe/Berlin": "W. Europe Standard Time",
    "Europe/Paris": "Romance Standard Time", "Europe/Madrid": "Romance Standard Time", "Europe/Rome": "W. Europe Standard Time",
    "Europe/Istanbul": "Turkey Standard Time", "Europe/Moscow": "Russian Standard Time", "Africa/Cairo": "Egypt Standard Time",
    "Asia/Riyadh": "Arab Standard Time", "Asia/Dubai": "Arabian Standard Time", "Asia/Karachi": "Pakistan Standard Time",
    "Asia/Kolkata": "India Standard Time", "Asia/Shanghai": "China Standard Time", "Asia/Tokyo": "Tokyo Standard Time",
    "Asia/Singapore": "Singapore Standard Time", "Australia/Sydney": "AUS Eastern Standard Time",
    "America/New_York": "Eastern Standard Time", "America/Chicago": "Central Standard Time",
    "America/Denver": "Mountain Standard Time", "America/Los_Angeles": "Pacific Standard Time",
    "America/Sao_Paulo": "E. South America Standard Time", "Africa/Johannesburg": "South Africa Standard Time",
    "Africa/Lagos": "W. Central Africa Standard Time", "Asia/Amman": "Jordan Standard Time", "Asia/Baghdad": "Arabic Standard Time",
}
WINDOWS_TZ_CHOICES = sorted(set(TZ_MAP.values()))
LCID_KEYBOARDS = {"en-US": "0409:00000409", "en-GB": "0809:00000809", "ar-SA": "0401:00000401", "ar-EG": "0c01:00000401",
                  "fr-FR": "040c:0000040c", "de-DE": "0407:00000407", "es-ES": "0c0a:0000040a", "tr-TR": "041f:0000041f"}


INSTALL_HINT = ("Debian/Ubuntu: sudo apt install wimtools libwin-hivex-perl xorriso p7zip-full parted dosfstools exfatprogs ntfs-3g\n"
                "Fedora:        sudo dnf install wimlib-utils hivex xorriso p7zip p7zip-plugins parted dosfstools exfatprogs ntfs-3g\n"
                "Arch:          sudo pacman -S wimlib hivex libisoburn 7zip parted dosfstools exfatprogs ntfs-3g\n"
                "Laptop driver .exe packs (Lenovo SCCM etc.) also need innoextract (same name on all three).")


class ForgeError(Exception):
    pass


def find_7z():
    for n in ("7z", "7zz", "7za"):
        if shutil.which(n):
            return n
    return None


def quiet_run(args):
    """Run a helper that is nice to have (partprobe, udevadm); missing is fine."""
    try:
        subprocess.run(args, capture_output=True)
    except OSError:
        pass


def load_json(name):
    with open(CONFIG / name, encoding="utf-8") as f:
        return json.load(f)


def carve_zips(data):
    """Yield every complete zip archive embedded in a binary (found from its end-of-central-directory record)."""
    for m in re.finditer(rb"PK\x05\x06", data):
        e = m.start()
        if e + 22 > len(data):
            continue
        cd_size, cd_off = struct.unpack("<II", data[e + 12:e + 20])
        clen = struct.unpack("<H", data[e + 20:e + 22])[0]
        start = e - cd_size - cd_off
        if start < 0 or data[start:start + 4] != b"PK\x03\x04":
            continue
        try:
            yield zipfile.ZipFile(io.BytesIO(data[start:e + 22 + clen]))
        except zipfile.BadZipFile:
            continue


def inf_text(data):
    """Decode an .inf (Intel ships UTF-16 LE with a BOM, others ANSI/UTF-8)."""
    if data[:2] in (b"\xff\xfe", b"\xfe\xff"):
        return data.decode("utf-16")
    if data[:3] == b"\xef\xbb\xbf":
        return data[3:].decode("utf-8", "replace")
    return data.decode("latin-1")


def inf_source_files(text):
    """File names an .inf needs beside it: [SourceDisksFiles] and [SourceDisksFiles.amd64]."""
    names, on = set(), False
    for raw in text.splitlines():
        line = raw.split(";", 1)[0].strip()
        if line.startswith("["):
            on = re.fullmatch(r"(?i)\[\s*SourceDisksFiles(\.amd64)?\s*\]", line) is not None
        elif on and line:
            name = line.split("=", 1)[0].strip().strip('"')
            if name:
                names.add(name.lower())
    return names


def inf_catalogs(text):
    """CatalogFile= values of an .inf (CatalogFile, CatalogFile.NTamd64, ...), lower case."""
    return {m.group(1).strip().strip('"').lower()
            for m in re.finditer(r"(?im)^\s*CatalogFile(?:\.\w+)?\s*=\s*([^;\r\n]+)", text)}


def extract_intel_rst(exe_bytes, dest):
    """Write Intel's complete VMD driver (iaStorVD.inf and every file it needs) from a SetupRST.exe into dest.
    The files all come from ONE embedded zip: the folder that holds iaStorVD.inf, taken whole, and only when it has
    every file the .inf's [SourceDisksFiles] lists. (Taking only .inf/.sys/.cat broke Windows Setup with 0x80070002:
    the 18.x .inf also copies iaStorAfs.sys, RstMwService.exe and others.) Returns the number of files written."""
    dest = Path(dest)
    for z in carve_zips(exe_bytes):
        # iaStorVD.inf, or iaStorVD21.inf from 21.x on (not the iaStorHsa* extension .infs)
        for inf in [i for i in z.namelist() if re.fullmatch(r"(?i)iaStorVD\d*\.inf", Path(i).name)]:
            folder = inf.rsplit("/", 1)[0] + "/" if "/" in inf else ""
            files = [i for i in z.namelist() if i.startswith(folder) and "/" not in i[len(folder):] and not i.endswith("/")]
            if sum(1 for i in files if re.fullmatch(r"(?i)iaStorVD\d*\.inf", Path(i).name)) != 1:
                continue  # one driver version only
            have = {Path(i).name.lower() for i in files}
            text = inf_text(z.read(inf))
            need, cats = inf_source_files(text), inf_catalogs(text)
            if not need or not cats or not (need | cats) <= have:
                continue
            dest.mkdir(parents=True, exist_ok=True)
            for name in files:
                (dest / Path(name).name).write_bytes(z.read(name))
            return len(files)
    return 0


def pick_intel_rst(pkgs, want=None):
    """The one Intel RST package a build uses: the one whose id (or version) is `want`, else the default one."""
    if want:
        for p in pkgs:
            if want in (p.get("id"), p.get("version")):
                return p
        raise ForgeError(f"IntelRstPackage '{want}' is not in config/intel-rst.json. Use one of: "
                         + ", ".join(p.get("id", p["version"]) for p in pkgs))
    return next((p for p in pkgs if p.get("default")), pkgs[0])


# ---------------------------------------------------------------------- laptop driver folders
def list_laptops(base=None):
    """The laptop driver folders: each subfolder of drivers/ with a laptop.json (folders starting with _ are templates)."""
    base = Path(base) if base else DRIVERS
    out = []
    for d in sorted(base.iterdir()) if base.is_dir() else []:
        if d.is_dir() and not d.name.startswith(("_", ".")) and (d / "laptop.json").is_file():
            out.append(laptop_info(d))
    return out


def laptop_info(folder):
    folder = Path(folder)
    info = {}
    if (folder / "laptop.json").is_file():
        try:
            info = json.loads((folder / "laptop.json").read_text(encoding="utf-8"))
        except ValueError as e:
            raise ForgeError(f"{folder / 'laptop.json'} is not valid JSON: {e}")
    info.setdefault("name", folder.name)
    info["id"], info["path"] = folder.name, str(folder)
    return info


def find_laptop(want, base=None):
    """A laptop by folder name (drivers/<name>), by its display name, or by a path to any folder."""
    if not want:
        return None
    for lp in list_laptops(base):
        if want in (lp["id"], lp["name"]):
            return lp
    if Path(want).expanduser().is_dir():
        return laptop_info(Path(want).expanduser())
    names = ", ".join(lp["id"] for lp in list_laptops(base)) or "none yet"
    raise ForgeError(f"Laptop '{want}' not found in drivers/. Available: {names}")


def driver_packs(folder):
    """The .exe and .zip driver packs dropped at the top of a laptop folder."""
    folder = Path(folder)
    return sorted(p for p in folder.iterdir() if p.is_file() and p.suffix.lower() in (".exe", ".zip"))


def find_infs(folder):
    """.inf files under a folder, any case (vendor packs mix .inf and .INF; rglob("*.inf") is case-sensitive on Linux)."""
    return [p for p in Path(folder).rglob("*") if p.suffix.lower() == ".inf" and p.is_file()]


loose_infs = find_infs


def rst_infs(folder):
    """Intel RST/VMD .inf files under a folder, relative to it."""
    return sorted(p.relative_to(folder) for p in find_infs(folder) if RST_INF.match(p.name))


class Engine:
    def __init__(self, log=print, progress=None):
        self.log = log
        self.progress = progress  # optional callback(percent) for long wimlib steps

    # ------------------------------------------------------------------ process helpers
    def run(self, args, ok=(0,), capture=False, quiet=False):
        args = [str(a) for a in args]
        if not quiet:
            self.log("> " + " ".join(args))
        p = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
        out = []
        for line in p.stdout:
            line = line.rstrip()
            out.append(line)
            if not capture and line.strip() and not quiet:
                # wimlib progress lines repeat a lot; keep the log readable
                pm = re.search(r"(\d+)%\)?\s*done\s*$", line)
                if pm and self.progress:
                    self.progress(int(pm.group(1)))
                if pm and "(100%)" not in line:
                    continue
                self.log("  " + line.strip())
        code = p.wait()
        if code not in ok:
            tail = "\n".join(out[-15:])
            raise ForgeError(f"{Path(args[0]).name} failed (exit {code})\n{tail}")
        return "\n".join(out)

    @staticmethod
    def missing_tools(mode):
        tools = {"WTG": TOOLS_WTG, "USB": TOOLS_USB}.get(mode, TOOLS_ISO)
        return [t for t in tools
                if (find_7z() is None if t == "7z" else shutil.which(t) is None)]

    def iso_extract(self, iso, dest, members=None, quiet=False):
        """Copy files out of an ISO. Official Microsoft ISOs keep everything in a UDF file system
        (the ISO9660 part only has a README), which xorriso cannot read, so 7-Zip is used."""
        sz = find_7z()
        if sz is None:
            raise ForgeError("7-Zip is needed to read Windows ISOs (they use UDF).\n" + INSTALL_HINT)
        Path(dest).mkdir(parents=True, exist_ok=True)
        args = [sz, "x", "-y", "-bsp0", "-bso0", f"-o{dest}", str(iso)]
        if members:
            args += list(members)
        self.run(args, ok=(0, 1), quiet=quiet)

    # ------------------------------------------------------------------ source
    def find_install(self, media):
        for n in ("install.wim", "install.esd"):
            p = Path(media) / "sources" / n
            if p.exists():
                return p
        if (Path(media) / "sources" / "install.swm").exists():
            raise ForgeError("Split install.swm images are not supported. Use the original Microsoft ISO.")
        raise ForgeError("No sources/install.wim or install.esd. Is this a Windows 11 ISO?")

    def editions(self, iso, scratch=None):
        """List editions. For an .iso only the install image is copied out (to read its metadata)."""
        if Path(iso).is_dir():
            img = self.find_install(iso)
            return self.parse_info(self.run(["wimlib-imagex", "info", img], capture=True, quiet=True))
        if not Path(iso).is_file():
            raise ForgeError(f"ISO not found: {iso}")
        if scratch:
            Path(scratch).mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="forge-", dir=scratch) as tmp:
            self.iso_extract(iso, tmp, ["sources/install.wim", "sources/install.esd", "sources/install.swm"], quiet=True)
            img = self.find_install(tmp)
            return self.parse_info(self.run(["wimlib-imagex", "info", img], capture=True, quiet=True))

    @staticmethod
    def parse_info(text):
        eds, cur = [], None
        for line in text.splitlines():
            m = re.match(r"^\s*([A-Za-z ]+?):\s*(.*)$", line)
            if not m:
                continue
            k, v = m.group(1).strip(), m.group(2).strip()
            if k == "Index":
                cur = {"Index": int(v), "Name": "", "EditionId": "", "Build": "", "Language": "", "Arch": ""}
                eds.append(cur)
            elif cur is not None:
                if k == "Name":
                    cur["Name"] = v
                elif k == "Edition ID":
                    cur["EditionId"] = v
                elif k == "Build":
                    cur["Build"] = v
                elif k == "Default Language" or (k == "Languages" and not cur["Language"]):
                    cur["Language"] = v.split()[0] if v else ""
                elif k == "Architecture":
                    cur["Arch"] = v
        return eds

    # ------------------------------------------------------------------ answer file
    @staticmethod
    def expand_template(text, flags, tokens):
        rx = re.compile(r"<!--#IF (\w+)-->\r?\n?(.*?)<!--#ENDIF \1-->\r?\n?", re.S)
        while rx.search(text):
            text = rx.sub(lambda m: m.group(2) if flags.get(m.group(1)) else "", text)
        for k, v in tokens.items():
            text = text.replace("{{%s}}" % k, "" if v is None else str(v))
        return text

    def unattend(self, o):
        keys = load_json("editions.json")["genericKeys"]
        key = keys.get(o.get("EditionId") or "")
        pc = (o.get("ComputerName") or "").strip()
        flags = {"ISO": o["Mode"] == "ISO", "WIPE": bool(o.get("WipeDisk0")), "KEY": bool(key),
                 "BYPASS": bool(o.get("BypassHardware")), "AUTOLOGON": bool(o.get("AutoLogon", True))}
        flags["RUNSYNC"] = flags["BYPASS"] or flags["WIPE"]
        tokens = {"LOCALE": escape(o["Locale"]), "KEYBOARD": escape(o["Keyboard"]), "TIMEZONE": escape(o["TimeZone"]),
                  "USER": escape(o["UserName"]), "PASSWORD": escape(o.get("Password") or ""),
                  "COMPUTERNAME": escape(pc) if pc else "*", "PRODUCTKEY": key}
        tpl = (CONFIG / "unattend.template.xml").read_text(encoding="utf-8")
        return self.expand_template(tpl, flags, tokens)

    # ------------------------------------------------------------------ registry
    @staticmethod
    def when(w, o):
        return {"always": True, "ads": bool(o.get("RemoveAds")), "bypass": bool(o.get("BypassHardware")),
                "wtg": o["Mode"] == "WTG", "portable": o["Mode"] == "WTG" and bool(o.get("PortableMode"))}.get(w, False)

    def reg_files(self, o, deprovision):
        """Build one .reg text per hive."""
        cfg = load_json("tweaks.json")
        per = {h: {} for h in HIVE_PREFIX}
        for t in cfg["set"]:
            if self.when(t["when"], o):
                per[t["hive"]].setdefault(t["key"], []).append((t["name"], int(t["value"])))
        for fam in sorted(deprovision):
            per["SOFT"].setdefault(r"Microsoft\Windows\CurrentVersion\Appx\AppxAllUserStore\Deprovisioned" + "\\" + fam, [])
        files = {}
        for h, keys in per.items():
            if not keys:
                continue
            lines = ["Windows Registry Editor Version 5.00", ""]
            # hivexregedit cannot create missing parent keys, so every ancestor gets its own
            # (empty) section first. Existing values are kept; listed values are added/replaced.
            ordered = []
            for k in keys:
                parts = k.split("\\")
                for i in range(1, len(parts) + 1):
                    a = "\\".join(parts[:i])
                    if a.lower() not in (x.lower() for x in ordered):
                        ordered.append(a)
            for k in ordered:
                vals = next((vv for kk, vv in keys.items() if kk.lower() == k.lower()), [])
                lines.append(f"[{HIVE_PREFIX[h]}\\{k}]")
                for n, v in vals:
                    lines.append(f'"{n}"=dword:{v & 0xFFFFFFFF:08x}')
                lines.append("")
            files[h] = "\n".join(lines) + "\n"
        deletes = [d["key"] for d in cfg["delete"] if d["hive"] == "SOFT" and self.when(d["when"], o)]
        return files, deletes

    def merge_reg(self, hive_file, hive, text):
        with tempfile.NamedTemporaryFile("w", suffix=".reg", delete=False, encoding="utf-8", newline="") as f:
            f.write(text)
            name = f.name
        try:
            self.run(["hivexregedit", "--merge", "--prefix", HIVE_PREFIX[hive], hive_file, name], quiet=True)
        finally:
            os.unlink(name)

    def edit_hives(self, hive_dir, o, deprovision):
        files, deletes = self.reg_files(o, deprovision)
        for h, text in files.items():
            hf = Path(hive_dir) / HIVE_FILE[h]
            if not hf.exists():
                self.log(f"  (hive {HIVE_FILE[h]} not in image, skipped)")
                continue
            self.merge_reg(hf, h, text)
        for k in deletes:
            try:
                self.merge_reg(Path(hive_dir) / "SOFTWARE", "SOFT",
                               f"Windows Registry Editor Version 5.00\n\n[-{HIVE_PREFIX['SOFT']}\\{k}]\n")
            except ForgeError:
                pass  # key not present in this build
        n = sum(t.count('"=dword:') for t in files.values())
        self.log(f"  applied {n} registry values, blocked {len(deprovision)} apps")
        return list(files)

    # ------------------------------------------------------------------ apps
    def provisioned_apps(self, wim):
        out = self.run(["wimlib-imagex", "dir", wim, "1", "--path=/Program Files/WindowsApps"], capture=True, quiet=True, ok=(0, 1))
        names = set()
        for line in out.splitlines():
            m = re.match(r"^/Program Files/WindowsApps/([^/]+)$", line.strip())
            if m and m.group(1).count("_") >= 4:
                names.add(m.group(1))
        return sorted(names)

    @staticmethod
    def families_to_block(folders, patterns):
        fams = set()
        for f in folders:
            parts = f.split("_")
            name, pub = parts[0], parts[-1]
            if any(fnmatch.fnmatch(name.lower(), p.lower()) for p in patterns):
                fams.add(f"{name}_{pub}")
        return fams

    # ------------------------------------------------------------------ USB disks
    @staticmethod
    def disk_of(path):
        """The whole disk (e.g. /dev/sdb) that holds a file or mount point, or ''."""
        try:
            src = subprocess.run(["findmnt", "-nvo", "SOURCE", "-T", str(path)], capture_output=True, text=True).stdout.strip()
            out = subprocess.run(["lsblk", "-npso", "NAME,TYPE", src], capture_output=True, text=True).stdout
            disks = [l.split()[0] for l in out.splitlines() if l.split()[1:] == ["disk"]]
            return disks[-1] if disks else ""
        except Exception:
            return ""

    @staticmethod
    def usb_disks(lsblk_json=None):
        """USB disks only (flash drives, external SSDs). Never the disk Linux runs from, and never a
        disk that holds a system mount (/, /boot, /home, swap...)."""
        out = lsblk_json
        if out is None:
            out = subprocess.run(["lsblk", "-J", "-b", "-o", "NAME,PATH,SIZE,MODEL,TRAN,TYPE,RM,MOUNTPOINT"],
                                 capture_output=True, text=True).stdout
        root_disk = Engine.disk_of("/") if lsblk_json is None else ""

        def mounts(node):
            yield node.get("mountpoint")
            for c in node.get("children") or []:
                yield from mounts(c)
        disks = []
        for d in json.loads(out or '{"blockdevices":[]}')["blockdevices"]:
            if d.get("type") != "disk" or d.get("tran") != "usb" or d.get("path") == root_disk:
                continue
            if any(m and (m in SYSTEM_MOUNTS or m.startswith("/boot")) for m in mounts(d)):
                continue
            size = int(d.get("size") or 0)
            if size == 0:  # empty card reader slot
                continue
            disks.append({"path": d["path"], "size": size,
                          "label": f"{d['path']}: {(d.get('model') or 'USB disk').strip()} ({size / 1e9:.0f} GB)"})
        return disks

    def partitions(self, dev):
        out = self.run(["lsblk", "-lnpo", "NAME,TYPE", dev], capture=True, quiet=True)
        return [l.split()[0] for l in out.splitlines() if l.split()[1:] == ["part"]]

    # ------------------------------------------------------------------ Intel RST / VMD
    def intel_rst(self, work, want=None):
        """Download (or reuse) ONE of Intel's official RST installers listed in config/intel-rst.json (IntelRstPackage,
        or the default), check its SHA-256 and extract the VMD storage driver. Returns the driver folder.
        Only one version is ever used: they share the iaStorVD name, and mixed versions make Setup unreliable."""
        p = pick_intel_rst(load_json("intel-rst.json")["packages"], want)
        ver = p["version"]
        dest = work / "intel-rst" / ver / "driver"
        # .complete marks a folder extracted by the current code. Older .one-zip folders lack files the .inf needs.
        if (dest / ".complete").is_file() and any(dest.glob("*.inf")):
            self.log(f"  Intel RST/VMD {ver} ({p['name']}): cached")
            return dest
        data = None
        local_dir = ROOT / "tools" / "intel-rst"
        for f in (local_dir.glob("*.exe") if local_dir.is_dir() else []):
            b = f.read_bytes()
            if hashlib.sha256(b).hexdigest() == p["sha256"]:
                self.log(f"  Intel RST/VMD {ver}: using {f}")
                data = b
                break
        if data is None:
            self.log(f"  downloading Intel RST/VMD {ver} ({p['name']}) from {p['url']}")
            try:
                req = urllib.request.Request(p["url"], headers={"User-Agent": "Mozilla/5.0 (Win11Forge)"})
                with urllib.request.urlopen(req, timeout=120) as r:
                    data = r.read()
            except OSError as e:
                raise ForgeError(f"Could not download the Intel RST/VMD driver {ver}: {e}\n"
                                 f"Download SetupRST.exe from {p['page']} into tools/intel-rst/, or turn the Intel RST/VMD option off.")
            got = hashlib.sha256(data).hexdigest()
            if got != p["sha256"]:
                raise ForgeError(f"Intel RST/VMD {ver}: SHA-256 mismatch (got {got}, expected {p['sha256']}). Not using it.")
        if dest.exists():
            shutil.rmtree(dest)
        n = extract_intel_rst(data, dest)
        if n == 0:
            raise ForgeError(f"Intel RST/VMD {ver}: no complete iaStorVD driver (the .inf and every file it lists) found inside SetupRST.exe.")
        (dest / ".complete").write_text(ver)
        self.log(f"  Intel RST/VMD {ver} ({p['name']}): {n} file(s) extracted")
        return dest

    # ------------------------------------------------------------------ laptop driver folders
    def laptop_drivers(self, work, lp):
        """Folders with the extracted drivers of one laptop: the laptop folder itself when it holds .inf files, plus
        each .exe (Inno Setup packs such as Lenovo's SCCM packages, unpacked with innoextract, nothing is run) and
        .zip dropped in it, unpacked once into the work folder."""
        folder = Path(lp["path"])
        dirs = []
        if loose_infs(folder):
            dirs.append(folder)
        for pack in driver_packs(folder):
            st = pack.stat()
            stamp = f"{st.st_size}:{int(st.st_mtime)}"
            dest = work / "laptops" / lp["id"] / re.sub(r"[^\w.-]", "_", pack.stem)
            mark = dest / ".win11forge-extracted"
            if not (mark.is_file() and mark.read_text() == stamp):
                if dest.exists():
                    shutil.rmtree(dest)
                dest.mkdir(parents=True)
                self.log(f"  unpacking {pack.name}")
                if pack.suffix.lower() == ".zip":
                    try:
                        with zipfile.ZipFile(pack) as z:
                            z.extractall(dest)   # extractall drops absolute paths and '..'
                    except zipfile.BadZipFile as e:
                        raise ForgeError(f"{pack} is not a valid zip: {e}")
                else:
                    if not shutil.which("innoextract"):
                        raise ForgeError(f"{pack.name} needs innoextract to unpack on Linux (sudo apt install innoextract),"
                                         " or unpack it on Windows and put the extracted folder in " + str(folder))
                    p = subprocess.run(["innoextract", "--silent", "--extract", "--output-dir", str(dest), str(pack)],
                                       capture_output=True, text=True)
                    if p.returncode != 0:
                        raise ForgeError(f"Could not unpack {pack.name} with innoextract (it may not be an Inno Setup "
                                         f"package). Unpack it yourself and put the folder in {folder}.\n"
                                         + (p.stdout + p.stderr)[-800:])
                mark.write_text(stamp)
            if not loose_infs(dest):
                self.log(f"  {pack.name}: no drivers (.inf) inside, skipped")
                continue
            dirs.append(dest)
        if not dirs:
            page = next((d.get("page") for d in lp.get("downloads", []) if d.get("page")), "")
            raise ForgeError(f"The {lp['name']} folder has no drivers yet ({folder}).\n"
                             "Download the driver pack into it" + (f" from {page}" if page else "") +
                             " (the .exe as it comes, or extracted folders).")
        return dirs

    def laptop_cmds(self, work, lp, skip_rst):
        """wimlib update commands that put a laptop's drivers in C:\\Windows\\Setup\\Drivers\\laptopN, where the answer
        file's pnputil step installs them. With skip_rst, the laptop's own Intel RST/VMD .inf files are left out."""
        cmds = []
        q = lambda s: '"' + str(s).replace('"', '') + '"'
        # Into the Windows image only (installed by pnputil before the first desktop), not into Setup's $WinPEDriver$.
        for i, d in enumerate(self.laptop_drivers(work, lp)):
            tgt = f"/Windows/Setup/Drivers/laptop{i}"
            n = len(loose_infs(d))
            cmds.append(f"add {q(d)} {q(tgt)}")
            cmds.append(f"delete --force {q(tgt + '/.win11forge-extracted')}")
            if Path(d) == Path(lp["path"]):  # the laptop folder itself: leave its packs and notes out of the image
                for extra in [*driver_packs(d), d / "laptop.json", d / "README.md"]:
                    if extra.is_file():
                        cmds.append(f"delete --force {q(tgt + '/' + extra.name)}")
            skip = rst_infs(d) if skip_rst else []
            for rel in skip:  # one Intel RST/VMD version per build: the one chosen above wins
                cmds.append(f"delete --force {q(tgt + '/' + rel.as_posix())}")
            if skip:
                self.log(f"  left out the laptop's own Intel RST/VMD driver ({', '.join(r.name for r in skip)}): "
                         "this build already has one, and two versions make the disk show up only some of the time")
            self.log(f"  {lp['name']}: staging {n - len(skip)} driver(s) from {d}")
        return cmds

    # ------------------------------------------------------------------ build
    def build(self, o):
        o = dict(o)
        o.setdefault("AutoLogon", True)
        lp0 = find_laptop(o.get("Laptop"))  # fail early on a wrong name
        if lp0 and lp0.get("IntelRstPackage") and not o.get("IntelRstPackage"):
            o["IntelRstPackage"] = lp0["IntelRstPackage"]
        o.setdefault("RemoveApps", [a["match"] for a in load_json("apps.json")["apps"] if a["remove"]])
        if not o.get("UserName"):
            raise ForgeError("A user name is required.")
        if re.search(r'[\\/\[\]:;|=,+*?<>"@]', o["UserName"]):
            raise ForgeError("User name has characters Windows does not allow.")
        if o["UserName"].lower() in ("administrator", "guest", "defaultaccount", "wdagutilityaccount"):
            raise ForgeError(f"Pick a different user name; '{o['UserName']}' is reserved.")
        miss = self.missing_tools(o["Mode"])
        if miss:
            raise ForgeError("Missing tools: " + ", ".join(miss) + "\n" + INSTALL_HINT)
        if o["Mode"] == "WTG" and os.geteuid() != 0:
            raise ForgeError("Windows To Go needs root (run with sudo).")

        work = Path(o.get("WorkDir") or (Path.home() / "win11forge-work"))
        work.mkdir(parents=True, exist_ok=True)
        free = shutil.disk_usage(work).free
        if free < 25 * 1024 ** 3:
            raise ForgeError(f"Work folder needs about 25 GB free (has {free / 1024 ** 3:.0f} GB).")
        t0 = time.time()

        media = work / "media"
        if media.exists():
            shutil.rmtree(media)
        self.log("Step 1/6  Unpacking the ISO")
        if Path(o["IsoPath"]).is_dir():
            shutil.copytree(o["IsoPath"], media)
        else:
            self.iso_extract(o["IsoPath"], media)
        self.run(["chmod", "-R", "u+w", media], quiet=True)
        src = self.find_install(media)
        eds = {e["Index"]: e for e in self.parse_info(self.run(["wimlib-imagex", "info", src], capture=True, quiet=True))}
        idx = int(o["ImageIndex"])
        if idx not in eds:
            raise ForgeError(f"Edition index {idx} not in this ISO.")
        o["EditionId"] = eds[idx]["EditionId"]
        self.log(f"Source: {eds[idx]['Name']}  build {eds[idx]['Build']}  ({o['EditionId']})")

        stage = work / "stage.wim"
        if stage.exists():
            stage.unlink()
        self.log("Step 2/6  Extracting edition")
        self.run(["wimlib-imagex", "export", src, idx, stage, "--compress=LZX"])
        src.unlink()

        self.log("Step 3/6  Debloat and registry")
        folders = self.provisioned_apps(stage)
        fams = self.families_to_block(folders, o.get("RemoveApps") or [])
        hives = work / "hives"
        if hives.exists():
            shutil.rmtree(hives)
        hives.mkdir()
        self.run(["wimlib-imagex", "extract", stage, "1", *HIVE_WIM_PATH.values(), f"--dest-dir={hives}", "--no-acls", "--nullglob"], quiet=True)
        edited = self.edit_hives(hives, o, fams)

        self.log("Step 4/6  Drivers, scripts and answer file")
        lp = find_laptop(o.get("Laptop"))
        if lp:
            self.log(f"Laptop: {lp['name']}")
        cmds = []
        q = lambda s: '"' + str(s).replace('"', '') + '"'
        for h in edited:
            cmds.append(f"add {q(hives / HIVE_FILE[h])} {q(HIVE_WIM_PATH[h])}")
            for ext in (".LOG1", ".LOG2"):
                cmds.append(f"delete --force {q(HIVE_WIM_PATH[h] + ext)}")
        sc = work / "scripts"
        if sc.exists():
            shutil.rmtree(sc)
        sc.mkdir()
        shutil.copy(ROOT / "scripts" / "firstlogon.ps1", sc / "firstlogon.ps1")
        (sc / "firstlogon.json").write_text(json.dumps({
            "UserName": o["UserName"], "PermanentAutoLogon": bool(o["AutoLogon"]),
            "DisableHibernate": o["Mode"] == "WTG", "AppPatterns": o.get("RemoveApps") or []}, indent=1), encoding="utf-8")
        cmds.append(f"add {q(sc)} \"/Windows/Setup/Scripts\"")
        drivers = [d for d in (o.get("DriverDirs") or []) if d and Path(d).is_dir()]
        if o.get("IncludeIntelRst"):
            drivers.append(str(self.intel_rst(work, o.get("IntelRstPackage"))))
        for i, d in enumerate(drivers):
            n = len(find_infs(d))
            if n == 0:
                self.log(f"  no .inf files in {d} (extract .exe/.zip driver packs first)")
                continue
            self.log(f"  staging {n} driver(s) from {d}")
            cmds.append(f"add {q(d)} \"/Windows/Setup/Drivers/pack{i}\"")
        if lp:
            cmds += self.laptop_cmds(work, lp, bool(o.get("IncludeIntelRst")))
        if o.get("IncludeHostDrivers"):
            self.log("  (\"this PC's drivers\" only applies on Windows; ignored on Linux)")
        if o["Mode"] == "WTG":
            ua = work / "unattend.xml"
            ua.write_text(self.unattend(o), encoding="utf-8")
            tag = work / "forge-windows.tag"
            tag.write_text("win11forge\r\n")
            cmds.append(f"add {q(ua)} \"/Windows/Panther/unattend.xml\"")
            cmds.append(f"add {q(tag)} \"/forge-windows.tag\"")
        self.wim_update(stage, cmds)

        if o["Mode"] == "ISO":
            self.make_iso(o, media, work, stage, drivers)
        else:
            self.make_wtg(o, media, work, stage)
        self.log(f"Done in {(time.time() - t0) / 60:.0f} minutes.")

    def wim_update(self, wim, cmds, index="1"):
        with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False, encoding="utf-8") as f:
            f.write("\n".join(cmds) + "\n")
            name = f.name
        try:
            with open(name) as fh:
                p = subprocess.run(["wimlib-imagex", "update", str(wim), index], stdin=fh, capture_output=True, text=True)
            if p.returncode != 0:
                raise ForgeError("wimlib-imagex update failed:\n" + (p.stdout + p.stderr)[-1500:])
        finally:
            os.unlink(name)

    def winpe_driver_hook(self, media, work, drivers):
        """Load the extra drivers (Intel RST/VMD above all) into the running Windows Setup before it lists the disks.
        The Windows engine adds them to boot.wim with DISM; Linux has no DISM, and $WinPEDriver$ alone did not bring
        up NVMe drives behind Intel VMD (seen on a ThinkBook 15 G2 ITL booted through Ventoy). So Setup's boot.wim
        (index 2) gets the drivers in X:\\Win11Forge\\drivers and its start command (HKLM\\SYSTEM\\Setup CmdLine) runs
        drvload on each .inf first, then starts Setup as before."""
        boot = media / "sources" / "boot.wim"
        if not drivers or not boot.is_file():
            return
        count = sum(1 for _ in self.parse_info(self.run(["wimlib-imagex", "info", boot], capture=True, quiet=True)))
        index = "2" if count >= 2 else "1"
        hw = work / "boot-hive"
        if hw.exists():
            shutil.rmtree(hw)
        hw.mkdir()
        self.run(["wimlib-imagex", "extract", boot, index, HIVE_WIM_PATH["SYS"], f"--dest-dir={hw}", "--no-acls"], quiet=True)
        hive = hw / "SYSTEM"
        orig = ""
        if shutil.which("hivexget"):
            p = subprocess.run(["hivexget", str(hive), "\\Setup", "CmdLine"], capture_output=True, text=True)
            orig = p.stdout.strip() if p.returncode == 0 else ""
        if "win11forge" in orig.lower():
            return  # already hooked (re-run on the same media)
        orig = orig or r"X:\sources\setup.exe"
        cmd = hw / "load-drivers.cmd"
        cmd.write_text("@echo off\r\n"
                       "rem Win11Forge: load storage/extra drivers before Windows Setup lists the disks\r\n"
                       "for /r X:\\Win11Forge\\drivers %%i in (*.inf) do drvload \"%%i\"\r\n"
                       f"{orig}\r\n", encoding="ascii")
        esc = r"cmd.exe /c X:\Win11Forge\load-drivers.cmd".replace("\\", "\\\\")
        self.merge_reg(hive, "SYS", f'Windows Registry Editor Version 5.00\n\n[{HIVE_PREFIX["SYS"]}\\Setup]\n"CmdLine"="{esc}"\n')
        q = lambda x: '"' + str(x).replace('"', '') + '"'
        cmds = [f"add {q(hive)} {q(HIVE_WIM_PATH['SYS'])}",
                f"delete --force {q(HIVE_WIM_PATH['SYS'] + '.LOG1')}", f"delete --force {q(HIVE_WIM_PATH['SYS'] + '.LOG2')}",
                f"add {q(cmd)} \"/Win11Forge/load-drivers.cmd\""]
        for i, d in enumerate(drivers):
            cmds.append(f"add {q(d)} \"/Win11Forge/drivers/pack{i}\"")
            cmds.append(f"delete --force \"/Win11Forge/drivers/pack{i}/.complete\"")
        self.wim_update(boot, cmds, index=index)
        shutil.rmtree(hw, ignore_errors=True)
        self.log(f"  Windows Setup (boot.wim index {index}) loads {len(drivers)} driver folder(s) with drvload before it starts")

    # ------------------------------------------------------------------ outputs
    def make_iso(self, o, media, work, stage, drivers):
        self.log("Step 5/6  Compressing image")
        sources = media / "sources"
        if o.get("UseEsd"):
            dst = sources / "install.esd"
            self.run(["wimlib-imagex", "export", stage, "1", dst, "--solid"])
        else:
            dst = sources / "install.wim"
            self.run(["wimlib-imagex", "export", stage, "1", dst, "--compress=LZX"])
        stage.unlink()
        if dst.stat().st_size > SPLIT_LIMIT:
            self.log("  image is over 4 GB, splitting into install.swm parts for FAT32/ISO9660 compatibility")
            if dst.suffix == ".esd":
                wim = sources / "install.wim"
                self.run(["wimlib-imagex", "export", dst, "1", wim, "--compress=LZX"])
                dst.unlink()
                dst = wim
            self.run(["wimlib-imagex", "split", dst, sources / "install.swm", "3800"])
            dst.unlink()
        for i, d in enumerate(drivers):
            shutil.copytree(d, media / "$WinPEDriver$" / f"pack{i}", dirs_exist_ok=True)
        self.winpe_driver_hook(media, work, drivers)
        if o.get("WipeDisk0"):  # finds the internal disk for the answer file's wipe step
            (media / "Win11Forge").mkdir(exist_ok=True)
            shutil.copy(ROOT / "scripts" / "pick-disk.cmd", media / "Win11Forge" / "pick-disk.cmd")
        (media / "autounattend.xml").write_text(self.unattend(o), encoding="utf-8")

        self.log("Step 6/6  Writing ISO")
        out = Path(o["OutputIso"]).expanduser()
        out.parent.mkdir(parents=True, exist_ok=True)
        if out.exists():
            out.unlink()
        efi = "efi/microsoft/boot/efisys_noprompt.bin"
        if not (media / efi).exists():
            efi = "efi/microsoft/boot/efisys.bin"
        args = ["xorriso", "-as", "mkisofs", "-iso-level", "3", "-full-iso9660-filenames", "-J", "-joliet-long",
                "-V", "WIN11_FORGE", "-o", out]
        if (media / "boot" / "etfsboot.com").exists():
            args += ["-b", "boot/etfsboot.com", "-no-emul-boot", "-boot-load-size", "8", "-c", "boot.catalog", "-hide", "boot.catalog",
                     "-eltorito-alt-boot"]
        args += ["-e", efi, "-no-emul-boot", media]
        self.run(args)
        shutil.rmtree(media, ignore_errors=True)
        self.log(f"ISO ready: {out} ({out.stat().st_size / 1024 ** 3:.1f} GB)")

    def make_wtg(self, o, media, work, stage):
        dev = o["Disk"]
        info = {d["path"]: d for d in self.usb_disks()}
        if dev not in info and not o.get("AllowNonUsb"):
            raise ForgeError(f"{dev} is not a USB disk (or it is the disk Linux runs from). Refusing.")
        if dev in info and info[dev]["size"] < 32 * 1000 ** 3:
            raise ForgeError(f"{dev} is smaller than 32 GB - too small for Windows 11.")

        self.log(f"Step 5/6  Wiping and partitioning {dev}")
        for line in self.run(["lsblk", "-lnpo", "NAME,MOUNTPOINT", dev], capture=True, quiet=True).splitlines():
            parts = line.split(None, 1)
            if len(parts) == 2 and parts[1].strip():
                self.run(["umount", parts[0]], ok=(0, 32))
        self.run(["wipefs", "-a", dev])
        # MBR + FAT32 first partition: boots on UEFI from both "removable" sticks and external SSDs.
        self.run(["parted", "-s", dev, "mklabel", "msdos", "mkpart", "primary", "fat32", "1MiB", "1025MiB",
                  "set", "1", "boot", "on", "mkpart", "primary", "ntfs", "1025MiB", "100%"])
        quiet_run(["partprobe", dev])
        quiet_run(["udevadm", "settle"])
        time.sleep(2)
        parts = self.partitions(dev)
        if len(parts) < 2:
            raise ForgeError("Partitions did not appear after partitioning.")
        esp, winp = parts[0], parts[1]
        self.run(["mkfs.vfat", "-F", "32", "-n", "SYSTEM", esp])
        self.run(["mkfs.ntfs", "-Q", "-L", "Windows", winp])

        self.log("Applying Windows (this is the long part on a flash drive)")
        self.run(["wimlib-imagex", "apply", stage, "1", winp])

        self.log("Step 6/6  Boot files")
        bootwim = work / "finish-boot.wim"
        if bootwim.exists():
            bootwim.unlink()
        self.run(["wimlib-imagex", "export", media / "sources" / "boot.wim", "1", bootwim, "--boot"])
        fin = ROOT / "winpe-finish"
        self.wim_update(bootwim, [
            f'add "{fin / "winpeshl.ini"}" "/Windows/System32/winpeshl.ini"',
            f'add "{fin / "forge-finish.cmd"}" "/Windows/System32/forge-finish.cmd"',
        ])
        mnt = Path(tempfile.mkdtemp(prefix="forge-esp-"))
        self.run(["mount", esp, mnt])
        try:
            shutil.copytree(media / "efi", mnt / "efi", dirs_exist_ok=True)
            if (media / "boot").exists():
                shutil.copytree(media / "boot", mnt / "boot", dirs_exist_ok=True)
            for f in ("bootmgr", "bootmgr.efi"):
                if (media / f).exists():
                    shutil.copy(media / f, mnt / f)
            (mnt / "sources").mkdir(exist_ok=True)
            shutil.copy(bootwim, mnt / "sources" / "boot.wim")
            (mnt / "forge-esp.tag").write_text("win11forge\r\n")
        finally:
            subprocess.run(["sync"])
            self.run(["umount", mnt])
            mnt.rmdir()
        bootwim.unlink()
        if not o.get("KeepImage"):
            stage.unlink()
        shutil.rmtree(media, ignore_errors=True)
        self.log("Windows To Go drive is ready (UEFI). On its first boot it spends ~30 seconds finishing")
        self.log("its boot files, restarts by itself, then goes straight to the desktop.")


    # ------------------------------------------------------------------ write a finished ISO to a USB stick
    def write_usb(self, iso, dev, allow_non_usb=False, layout="exfat"):
        """Erase a USB drive and turn it into a bootable Windows installer from a Windows ISO.

        layout="exfat" (default): a small FAT32 boot partition (UEFI boot files + sources/boot.wim) and an
        exFAT partition with the whole ISO, install.wim unsplit, that fills the rest of the drive and takes
        files over 4 GB. The firmware boots Microsoft's own signed bootloader from FAT32, so Secure Boot
        stays on; Windows Setup then finds sources/install.wim on the exFAT partition by itself.

        layout="fat32": one FAT32 partition with the ISO's files, a >4 GB install.wim split into
        install.swm parts. The classic layout, for old firmware or when only one partition is wanted.
        (Plain `dd` of a Windows ISO does not boot from USB.)"""
        layout = (layout or "exfat").lower()
        if layout not in USB_LAYOUTS:
            raise ForgeError(f"Unknown USB format '{layout}'. Use one of: {', '.join(USB_LAYOUTS)}.")
        iso = Path(iso).expanduser().resolve()
        if not iso.is_file():
            raise ForgeError(f"ISO not found: {iso}")
        miss = self.missing_tools("USB") + (["mkfs.exfat"] if layout == "exfat" and not shutil.which("mkfs.exfat") else [])
        if miss:
            raise ForgeError("Missing tools: " + ", ".join(miss) + "\n" + INSTALL_HINT)
        if os.geteuid() != 0:
            raise ForgeError("Writing a USB drive needs root (run with sudo).")
        info = {d["path"]: d for d in self.usb_disks()}
        if dev not in info and not allow_non_usb:
            raise ForgeError(f"{dev} is not a removable USB drive (or it holds the running system). Refusing.")
        if self.disk_of(iso) == dev:
            raise ForgeError(f"The ISO is stored on {dev} itself. Copy it somewhere else first.")
        size = info[dev]["size"] if dev in info else int(self.run(["lsblk", "-bdno", "SIZE", dev], capture=True, quiet=True).strip() or 0)

        t0 = time.time()
        src = Path(tempfile.mkdtemp(prefix="forge-iso-"))
        mnts = []  # mounted paths, unmounted in reverse order
        try:
            root = self._open_iso(iso, src, mnts)
            files = [p for p in root.rglob("*") if p.is_file()]
            total = sum(p.stat().st_size for p in files)
            if layout == "exfat":
                boot_files = [p for p in files if self._on_boot_partition(p.relative_to(root))]
                boot_mib = max(1024, int(sum(p.stat().st_size for p in boot_files) * 1.1 / 1024 ** 2) + 128)
                need = (boot_mib + 2) * 1024 ** 2 + total + 64 * 1024 ** 2
            else:
                need = total + 64 * 1024 ** 2
            if size and size < need:
                raise ForgeError(f"{dev} is too small ({size / 1e9:.1f} GB) for this ISO (needs {need / 1e9:.1f} GB).")

            self.log("Step 1/3  Erasing and partitioning " + dev)
            for line in self.run(["lsblk", "-lnpo", "NAME,MOUNTPOINT", dev], capture=True, quiet=True).splitlines():
                parts = line.split(None, 1)
                if len(parts) == 2 and parts[1].strip():
                    self.run(["umount", parts[0]], ok=(0, 32))
            self.run(["wipefs", "-a", dev])
            if layout == "fat32":
                self.run(["parted", "-s", dev, "mklabel", "msdos", "mkpart", "primary", "fat32", "1MiB", "100%",
                          "set", "1", "boot", "on", "set", "1", "lba", "on"])
            elif size and size >= 2 * 1024 ** 4:  # MBR cannot address past 2 TiB
                self.run(["parted", "-s", dev, "mklabel", "gpt",
                          "mkpart", "FORGEBOOT", "fat32", "1MiB", f"{boot_mib + 1}MiB",
                          "mkpart", "WIN11FORGE", "ntfs", f"{boot_mib + 1}MiB", "100%",
                          "set", "1", "msftdata", "on", "set", "2", "msftdata", "on"])
            else:
                # MBR: type 0x0c (FAT32 LBA) for boot, 0x07 for the exFAT data partition.
                self.run(["parted", "-s", dev, "mklabel", "msdos",
                          "mkpart", "primary", "fat32", "1MiB", f"{boot_mib + 1}MiB",
                          "mkpart", "primary", "ntfs", f"{boot_mib + 1}MiB", "100%",
                          "set", "1", "boot", "on", "set", "1", "lba", "on"])
            parts = self._wait_partitions(dev, 1 if layout == "fat32" else 2)
            self.run(["mkfs.vfat", "-F", "32", "-n", "WIN11FORGE" if layout == "fat32" else "FORGEBOOT", parts[0]])
            if layout == "exfat":
                self.run(["mkfs.exfat", "-L", "WIN11FORGE", parts[1]])

            self.log("Step 2/3  Copying Windows installer files")
            jobs, split, swm = [], [], []
            boot = Path(tempfile.mkdtemp(prefix="forge-usb-"))
            self.run(["mount", "-o", "flush", parts[0], boot])
            mnts.append(boot)
            if layout == "fat32":
                for p in files:
                    rel = p.relative_to(root)
                    if p.stat().st_size > FAT32_MAX:
                        if rel.as_posix().lower() not in ("sources/install.wim", "sources/install.esd"):
                            raise ForgeError(f"{rel} is over 4 GB and cannot go on a FAT32 drive. Pick exFAT instead.")
                        split.append(p)
                    else:
                        jobs.append((p, boot / rel))
            else:
                data = Path(tempfile.mkdtemp(prefix="forge-usb-"))
                self.run(["mount", parts[1], data])
                mnts.append(data)
                jobs = [(p, boot / p.relative_to(root)) for p in boot_files]
                # A Win11Forge ISO stores a big image as install.swm parts (ISO9660 4 GB limit). exFAT does not
                # need them, so they are joined back into one sources/install.wim.
                swm = sorted((p for p in files if re.fullmatch(r"sources/install\d*\.swm", p.relative_to(root).as_posix().lower())),
                             key=lambda p: (len(p.name), p.name.lower()))
                jobs += [(p, data / p.relative_to(root)) for p in files if p not in swm]
            self.copy_files_progress(jobs, extra=sum(p.stat().st_size for p in split + swm))
            if swm:
                self.log(f"  joining {len(swm)} install.swm parts back into one install.wim")
                (data / "sources").mkdir(exist_ok=True)
                self.run(["wimlib-imagex", "join", data / "sources" / "install.wim", *swm], quiet=True)
            for p in split:
                self.log(f"  {p.name} is over 4 GB, splitting it into install.swm parts for FAT32")
                (boot / "sources").mkdir(exist_ok=True)
                self.run(["wimlib-imagex", "split", p, boot / "sources" / "install.swm", "3800"], quiet=True)
            if self.progress:
                self.progress(100)
            if not (boot / "efi" / "boot" / "bootx64.efi").exists():  # vfat lookups ignore case
                self.log("  warning: no efi/boot/bootx64.efi on the ISO, the drive may not boot on UEFI")
            self.log("Step 3/3  Flushing data to the drive (do not unplug)")
        finally:
            subprocess.run(["sync"])
            for m in reversed(mnts):
                subprocess.run(["umount", str(m)], capture_output=True)
                if m != src:
                    try:
                        m.rmdir()
                    except OSError:
                        pass
            shutil.rmtree(src, ignore_errors=True)
        if layout == "exfat":
            free = max(size - need, 0) / 1e9
            self.log(f"USB drive is ready: {dev}. The big WIN11FORGE (exFAT) partition has about {free:.0f} GB free "
                     "for your own files, including files over 4 GB.")
        else:
            self.log(f"USB drive is ready: {dev}.")
        self.log("Boot the laptop from it (F12 / F9 / Esc boot menu, UEFI).")
        self.log(f"Done in {(time.time() - t0) / 60:.0f} minutes.")

    @staticmethod
    def _on_boot_partition(rel):
        """Files the FAT32 boot partition of the exFAT layout gets: everything outside sources/ (bootmgr,
        efi/, boot/, autounattend.xml...) plus sources/boot.wim. With no install image next to it, the
        Windows Setup inside boot.wim looks on the other drives and finds sources/install.wim on exFAT."""
        parts = [x.lower() for x in rel.parts]
        return parts[0] != "sources" or parts == ["sources", "boot.wim"]

    def _open_iso(self, iso, src, mnts):
        """Loop-mount the ISO read-only (UDF if needed) or, failing that, extract it with 7-Zip. Returns the tree."""
        try:
            self.run(["mount", "-o", "loop,ro", iso, src], quiet=True)
            mnts.append(src)
            if not (src / "sources").is_dir():  # the ISO9660 view of a UDF-only image: just a README
                self.run(["umount", src], quiet=True)
                mnts.remove(src)
                self.run(["mount", "-t", "udf", "-o", "loop,ro", iso, src], quiet=True)
                mnts.append(src)
        except ForgeError:
            pass
        if src in mnts and (src / "sources").is_dir():
            return src
        self.log("  cannot loop-mount the ISO here, extracting it with 7-Zip instead")
        if src in mnts:
            self.run(["umount", src], quiet=True)
            mnts.remove(src)
        stage = src / "x"
        self.iso_extract(iso, stage)
        return stage

    def _wait_partitions(self, dev, n):
        quiet_run(["partprobe", dev])
        quiet_run(["udevadm", "settle"])
        for _ in range(20):
            parts = self.partitions(dev)
            if len(parts) >= n and all(Path(x).exists() for x in parts[:n]):
                return parts[:n]
            time.sleep(0.5)
        raise ForgeError("The new partitions did not appear after partitioning.")

    def copy_files_progress(self, jobs, extra=0):
        """Copy (source, destination) file pairs with real progress (data is flushed as it goes, so the
        percentage tracks what is actually on the drive, not what sits in the page cache)."""
        total = (sum(s.stat().st_size for s, _ in jobs) + extra) or 1
        done, last = 0, -1
        chunk = 8 * 1024 * 1024
        for s, out in jobs:
            out.parent.mkdir(parents=True, exist_ok=True)
            with open(s, "rb") as fi, open(out, "wb") as fo:
                since_sync = 0
                while True:
                    b = fi.read(chunk)
                    if not b:
                        break
                    fo.write(b)
                    done += len(b)
                    since_sync += len(b)
                    if since_sync >= 64 * 1024 * 1024:
                        fo.flush()
                        os.fdatasync(fo.fileno())
                        since_sync = 0
                    pct = int(done * 100 / total)
                    if pct != last:
                        last = pct
                        if self.progress:
                            self.progress(pct)
                        if pct % 10 == 0 and pct:
                            self.log(f"  copied {pct}% ({done / 1024 ** 3:.1f} of {total / 1024 ** 3:.1f} GB)")
                fo.flush()
                os.fsync(fo.fileno())


def host_defaults():
    lang = (os.environ.get("LANG") or "en_US.UTF-8").split(".")[0].replace("_", "-")
    if not re.match(r"^[a-z]{2,3}-[A-Z]{2}$", lang):
        lang = "en-US"
    tz = "UTC"
    try:
        z = Path("/etc/timezone").read_text().strip() if Path("/etc/timezone").exists() else os.path.realpath("/etc/localtime").split("zoneinfo/")[-1]
        tz = TZ_MAP.get(z, "UTC")
    except Exception:
        pass
    return {"Locale": lang, "Keyboard": LCID_KEYBOARDS.get(lang, "0409:00000409"), "TimeZone": tz}
