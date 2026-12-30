# Booting the live ISO over the network

The live ISO boots over a wired network with [iPXE](https://ipxe.org), unmodified,
from any web server. The machine needs enough memory to hold the ISO plus
768 MB, because `/init` downloads the ISO to memory.

1. The firmware's PXE client asks DHCP, and gets iPXE over TFTP.
2. iPXE asks DHCP again, and boots the ISO named by the `root-path` option.
3. The kernel can't see the disc iPXE emulated, so the ISO's `/init` asks DHCP
   for the same `root-path` and downloads the ISO. From there the boot is the
   same as from a USB stick.

All three send their architecture (DHCP option 93), so one rule gives each
machine the ISO that fits it. A dnsmasq configuration that does all of this:

```
interface=eth0
dhcp-range=192.168.1.100,192.168.1.200,12h
enable-tftp
tftp-root=/srv/tftp

dhcp-match=set:ipxe,175
dhcp-match=set:efi64,option:client-arch,7
dhcp-match=set:efi64,option:client-arch,9
dhcp-match=set:arm64,option:client-arch,11

# iPXE itself, only for firmware that isn't iPXE already
dhcp-boot=tag:!ipxe,tag:efi64,ipxe.efi
dhcp-boot=tag:!ipxe,tag:arm64,ipxe-arm64.efi
dhcp-boot=tag:!ipxe,tag:!efi64,tag:!arm64,undionly.kpxe

# the ISO
dhcp-option=tag:!arm64,option:root-path,http://192.168.1.1/NextBSD-amd64.iso
dhcp-option=tag:arm64,option:root-path,http://192.168.1.1/NextBSD-arm64.iso
```

- Leave the router's DHCP off with this configuration: a network has one DHCP
  server. dnsmasq's own proxy-DHCP mode does not deliver `root-path`, and `/init`
  then says "DHCP gave no root-path".
- To keep the router's DHCP, use a boot server that can work next to it.
  `/init` asks a second time, with user class `NextBSD` and the address it
  already has, when the first answer has no `root-path`. Such a server answers
  that request with the same address and a `root-path`.
- iPXE for x86 is in Debian's and Ubuntu's `ipxe` package; for arm64, use
  <https://boot.ipxe.org/arm64-efi/ipxe.efi>.
- The web server must support range requests; nginx and Apache do.
- The URL must be `http://`. The download is not authenticated, so use this only
  on a network you trust.
- Secure Boot must be off, unless your iPXE is signed.
- Network cards that work: those of the `em`/`igb`, `igc`, `ix`, `ixl`, `re`,
  `bge`, `alc` and `vmx` drivers where the architecture has them, and `vtnet`.
  Wi-Fi and USB adapters do not.
- `/init` looks for a local disc or stick for 15 seconds first. To name the URL
  by hand and skip that, enter `set nextbsd.netroot=http://...` and `boot` at the
  loader prompt.
- On a UEFI machine with a serial port, `/init` may print its messages there
  and not on the screen. In QEMU, `-serial none` puts them on the screen.
