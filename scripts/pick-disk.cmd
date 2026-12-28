@echo off
rem Win11Forge: used by the "wipe" option of the ISO / USB installer. Windows Setup runs this from the answer file
rem before it installs. It finds the laptop's first INTERNAL disk and partitions it (EFI + MSR + Windows), and
rem Setup then installs onto that new Windows partition (InstallToAvailablePartition).
rem
rem Why not just "Disk 0": when the storage driver is added from the install media ($WinPEDriver$, needed for
rem Intel VMD), the internal disk appears after the USB stick, so Disk 0 is the USB stick Setup is running from.
rem
rem A disk is skipped if diskpart says its type is USB or SD, or if it holds the drive this script runs from.
rem If no internal disk shows up within about a minute, nothing is touched and Setup asks where to install.
setlocal enabledelayedexpansion
set "ME=%~d0"
set "ME=%ME:~0,1%"
set "W=%TEMP%\win11forge"
md "%W%" 2>nul
set "LOG=%W%\pick-disk.log"
echo Win11Forge pick-disk, running from %ME%: > "%LOG%"

set TARGET=
for /l %%t in (1,1,12) do (
    if not defined TARGET (
        for /l %%n in (0,1,15) do if not defined TARGET call :check %%n
        if not defined TARGET (
            echo   no internal disk yet, waiting ^(try %%t of 12^) >> "%LOG%"
            ping -n 6 127.0.0.1 >nul
        )
    )
)
if not defined TARGET (
    echo No internal disk found. Leaving all disks alone so Setup asks. >> "%LOG%"
    exit /b 0
)

echo Partitioning disk %TARGET% >> "%LOG%"
(
    echo select disk %TARGET%
    echo clean
    echo convert gpt
    echo create partition efi size=300
    echo format quick fs=fat32 label=System
    echo create partition msr size=16
    echo create partition primary
    echo format quick fs=ntfs label=Windows
) > "%W%\part.txt"
diskpart /s "%W%\part.txt" >> "%LOG%" 2>&1
exit /b 0

:check
rem %1 = disk number. Sets TARGET when the disk exists, is not USB and is not the disk this script is on.
(
    echo select disk %1
    echo detail disk
) > "%W%\detail.txt"
diskpart /s "%W%\detail.txt" > "%W%\detail.out" 2>&1
rem "select disk" fails for a disk that does not exist; then there is no "Disk ID" / volume list to read
findstr /r /c:"^Type *: " "%W%\detail.out" >nul || exit /b 0
findstr /r /i /c:"^Type *: *USB" "%W%\detail.out" >nul && (echo   disk %1: USB, skipped >> "%LOG%" & exit /b 0)
rem SD = a card in the card reader (eMMC laptop storage reports as MMC and is still used)
findstr /r /i /c:"^Type *: *SD *$" "%W%\detail.out" >nul && (echo   disk %1: SD card, skipped >> "%LOG%" & exit /b 0)
rem volume lines look like "  Volume 3     E   LABEL   FAT32 ..."; the drive letter stands alone between spaces
findstr /r /c:"^  [^ ].* %ME% " "%W%\detail.out" >nul && (echo   disk %1: holds %ME%:, skipped >> "%LOG%" & exit /b 0)
echo   disk %1: internal, using it >> "%LOG%"
set TARGET=%1
exit /b 0
