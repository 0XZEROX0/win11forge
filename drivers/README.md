# Laptop driver folders

Each folder here is one laptop. Pick it in Win11Forge (**Laptop** in the Drivers section, or
`"Laptop": "<folder name>"` in a build JSON) and its drivers are **installed** into the Windows image,
not just copied, so Windows opens on the desktop with them already working.

| Folder | Laptop | Driver pack |
|---|---|---|
| `lenovo-thinkbook-15-g2-itl` | Lenovo ThinkBook 15 G2 ITL (20VE) | Lenovo SCCM pack DS556659 |

## What goes in a folder

- `laptop.json` and `README.md` (committed).
- The vendor's driver pack, dropped in as it comes (not committed, too big for git):
  - `.exe` packs built with Inno Setup, such as Lenovo's SCCM packages,
  - `.zip` files,
  - or already-extracted folders with `.inf` files (any depth).

## laptop.json

| Key | Meaning |
|---|---|
| `name` | Name shown in the Laptop list. |
| `IntelRstPackage` | Intel RST/VMD package for this laptop (`gen10-11`, `gen12-15`, `ultra3` from `config/intel-rst.json`). Picked automatically with the laptop. |
| `exeSigner` | On Windows, `.exe` packs are unpacked only if they carry a valid digital signature whose name contains this (for example `Lenovo`). Empty: unpack `.exe` packs yourself. |
| `downloads` | Where to get the driver pack (shown when the folder is still empty). |
| `machineTypes`, `cpu` | Notes. |

## How the drivers get installed

- **Windows host**: DISM `Add-WindowsDriver` puts every driver into the offline image's driver store, the same
  way OEMs preinstall drivers. `.exe` packs are unpacked with their `/VERYSILENT /DIR=... /EXTRACT=YES`
  switches after the signature check.
- **Linux host**: Linux has no DISM, so the drivers are put inside the image (`C:\Windows\Setup\Drivers`) and
  Windows installs them itself with `pnputil /add-driver /install` during setup (the specialize pass), before
  the first desktop. Nothing to run afterwards. `.exe` packs are unpacked with `innoextract` (nothing is run).
- Laptop drivers go into Windows only, not into the installer's `$WinPEDriver$`/`boot.wim`: the installer
  only needs the storage driver, which the Intel RST/VMD option covers.
- Only one Intel RST/VMD driver version per build: when the Intel RST/VMD option is on, any `iaStor*.inf`
  in a laptop pack is left out.

## Adding a laptop

Copy `_template` to a new folder named after the laptop (lowercase, dashes), fill in `laptop.json`, drop the
driver pack in, and it appears in the list.
