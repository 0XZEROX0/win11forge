# Lenovo ThinkBook 15 G2 ITL (machine type 20VE)

1. Download Lenovo's **SCCM Package for Windows 11 (64-bit)** for this laptop:
   https://pcsupport.lenovo.com/downloads/DS556659
   (direct file: https://download.lenovo.com/consumer/mobiles/thinkbook_14itu_15itu_w1164_v2.exe, 1.32 GB,
   SHA-256 e8c370103364198136752249ba590822ba7b4b9c0fe4048308f7e6a83f89e644)
2. Put the downloaded `.exe` in this folder, as it comes. (Already-extracted driver folders work too.)
3. In Win11Forge pick **Laptop: Lenovo ThinkBook 15 G2 ITL** and build.

Win11Forge unpacks the pack and installs the drivers into the Windows image, so they are already
installed when Windows reaches the desktop. Intel RST/VMD is set to the 10th/11th Gen package for this
laptop; the RST driver inside Lenovo's pack is left out so the build has only one version.

Files you put here are not committed to git (only this README and laptop.json are).
