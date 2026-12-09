# gateway-1 Windows golden image

`gateway-1` PXE boots from the netboot stack and shows a menu:

| Entry | Action |
| --- | --- |
| `talos` | Boot the installed Talos on `nvme2n1` (default) |
| `windows` | Boot the Windows 11 golden image from Ceph over iSCSI |
| `install` | Boot WinPE and install Windows directly onto the Ceph LUN |
| `live` | Boot WinPE for recovery without installing |
| `talos-net` | Boot the Talos Image Factory installer for reinstall |

## Ceph target

- Target IQN: `iqn.2026-12.k8s.homelab:gateway1-win11`
- Host: `work-00`, `192.168.1.211`, port `3260`
- LUN 0: tgt controller (reserved)
- LUN 1: `gateway1-win-disk`, 200 GiB block PVC on `ceph-nvme-retain`
- LUN 2: the Windows 11 ISO as a read-only CD
- LUN 3: the tools ISO as a read-only CD
- ACL: `192.168.1.202` (the current `gateway-1` address)
- HTTP: `http://192.168.1.211:8080` for `wimboot`, `boot.wim`, and `startnet.cmd`

The 4 TB `nvme0n1` NTFS volume is a game/data drive, not a Windows boot target.
The Ceph LUN is the only Windows system disk. If the Ceph target is unavailable,
boot Talos and repair Ceph; Windows will not be bootable until the iSCSI target
is back.

## First install

1. Populate the media PVC (`gateway1-win-media` in `netboot`) with
   `Win11.iso`. Microsoft generates the ISO link on demand and it expires
   after 24 hours, so either:
   - open `https://www.microsoft.com/en-us/software-download/windows11`,
     choose the x64 multi-edition ISO, and copy the resulting URL into
     `WIN11_ISO_URL`; or
   - run `Fido.ps1 -Win 11 -Ed Pro -Lang English -Arch x64 -GetUrl` from
     `https://github.com/pbatard/Fido` and use that URL; or
   - download the ISO and copy it into the PVC directly.

   Set `WIN11_ISO_SIZE` to the ISO's exact byte length and `WIN11_ISO_SHA256`
   to its SHA-256. The Job resumes partial downloads with `aria2c`, verifies
   the size, then verifies the hash. The current English x64 SHA256 is
   `BD4307DF32BC8AF33B39CCECB1174AEB345386630F89A2B86C7A4E36B55EA650`.

2. The Job sets `NIC_DRIVER_URL` to the Microsoft Update Catalog Realtek
   `rt640x64` package for the RTL8125. The same files are put on the tools ISO
   (for the installed image) and injected into WinPE, where `startnet.cmd`
   runs `drvload` before `wpeinit`. `deploy.ps1` marks the Realtek service
   boot-critical so Windows can start from iSCSI. Change the URL only if you
   need a different NIC driver.
3. Let Flux replace the Job after changing the manifest. It extracts
   `boot/BCD`, `boot/boot.sdi`, and `sources/boot.wim`, downloads `wimboot`,
   renders `unattend.xml` with the SOPS admin password, and builds `tools.iso`
   with `deploy.ps1`, `setup.ps1`, and the drivers.
4. PXE boot `gateway-1` and choose `install`. `deploy.ps1` finds the disk by
   `BusType -eq iSCSI`, offlines every other disk, partitions GPT/ESP/MSR/NTFS,
   applies the Windows image, injects the Intel NIC driver, runs `bcdboot`,
   disables the page file and crash dump, and reboots.
5. The menu defaults to Talos after 30 seconds. Choose `windows` to finish
   OOBE. `setup.ps1` installs the NVIDIA driver, Steam, and Discord, disables
   hibernation and NIC power management, and pins the driver-update policy.
6. After the first clean boot, snapshot the golden image:

   ```sh
   kubectl -n rook-ceph exec deploy/rook-ceph-tools -- \
     rbd snap create ceph-blockpool-nvme/<image>@golden-$(date +%Y%m%d)
   ```

   The CSI image name is in the `gateway1-win-disk` PV's
   `spec.csi.volumeAttributes.imageName`.

## Normal use

- **Kubernetes node:** `talos` (default), 30-second timeout.
- **Gaming:** `windows` boots the Ceph LUN. There is no local Windows fallback;
  if the Ceph target is down, fix Ceph first.
- **Rebuild:** `install` wipes the Ceph LUN and reinstalls; `live` is the
  recovery shell.

## Restore

Roll the LUN back to the `golden-*` snapshot (or a `VolumeSnapshot`) and boot
`windows`. The page file is disabled on the iSCSI disk; do not re-enable
hibernation or fast startup.
