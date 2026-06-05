<img width="3841" height="2160" alt="powershell_WGZwwXBywp" src="https://github.com/user-attachments/assets/f98c91ab-def9-454a-8d54-23df90e585db" />
# MassWipe Secure Disk Formatter

PowerShell GUI utility for securely wiping and formatting multiple client hard drives attached to a Windows bench system.

## Run

Right-click `Launch-MassWipe-GUI.bat` and run it, or start manually from an elevated PowerShell session:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\MassWipe-GUI.ps1
```

## Safety model

- Requires Administrator.
- Creates a protected-disk baseline at `C:\ProgramData\MassWipe\protected-disks.json` on first launch.
- Locks baseline, system, boot, clustered, and read-only disks by default.
- Allows USB disks to appear and be selected.
- Protected non-system disks can only be selected after typing `UNLOCK`.
- Starting a wipe requires a warning dialog plus a final typed `FORMAT`.
- Starting a clone requires a warning dialog plus a final typed `CLONE`.
- Logs operations to `C:\ProgramData\MassWipe\MassWipe.log`.
- Stores settings at `C:\ProgramData\MassWipe\settings.json`.
- Stores open/closed project records under `C:\ProgramData\MassWipe\Projects`.
- Exports printable HTML certificates under `C:\ProgramData\MassWipe\Certificates` by default.
- Exports disk health diagnostic reports under `C:\ProgramData\MassWipe\Diagnostics`.

## Projects and certificates

Use `Settings` to enter company details, technician name, certificate output folder, and an optional logo image.

Use `Project management` before wiping client drives. From that window you can create projects, select an open project as the active working project, reopen closed projects, close projects, generate certificates, and open the folder or JSON file where project records are saved.

Each successfully completed drive is appended to the active open project with reported model, serial number, size, bus/media type, method, completion time, and identity notes. This lets you remove a sanitized drive, attach the next one, switch between projects, and keep building the right certificate record over time.

Use `Generate certificate` inside Project Management when a batch is finished. The project is marked closed and a printable HTML Certificate of Data Destruction is generated and opened. Closed projects can be reopened later if more drives need to be added.

USB docks and adapters sometimes report the dock model instead of the bare drive model. MassWipe now reads identity from `Get-Disk`, `Win32_DiskDrive`, and `Get-PhysicalDisk` where available, and marks likely bridge-reported identities on the certificate.

## Disk health reports

Use `Disk health report` to open the disk health diagnostics console. The console lists the currently detected disks, lets you click a disk to review detailed health values, and lets you check which disks should be included in the printable HTML diagnostic report. The report includes Windows disk health status, physical disk health status, SMART predictive failure status where Windows exposes it, SSD/NVMe estimated health from reported wear, total host writes/reads, temperature, power-on hours, power cycles, and available read/write error counters.

MassWipe uses `smartctl.exe` from smartmontools when it is installed or placed next to the script. This gives much better NVMe/SATA SMART detail, including NVMe percentage used and data units read/written. If `smartctl.exe` is not available when you generate a disk health report, MassWipe tries to install smartmontools automatically with `winget` first, then Chocolatey if available. If neither package manager is present, install it manually with `winget install --id smartmontools.smartmontools --exact`.

Not every drive or USB bridge exposes every statistic. HDDs usually do not expose a standardized health percentage through Windows, so MassWipe reports health status, SMART prediction, and error counters when available instead of inventing a percentage.

## Wipe methods

- `Secure zero pass`: overwrites the full physical disk with zeroes, then optionally creates a fresh partition.
- `DoD 5220.22-M 3 pass`: zeroes, ones, cryptographic random data.
- `DoD 5220.22-M 7 pass`: legacy seven-pass overwrite pattern.
- `Full format`: clears partitions, creates one GPT partition, and runs Windows full format.
- `Quick format only`: clears partitions and quick-formats. This is included for convenience, not secure sanitization.

Each disk row can use the bulk wipe/format options panel or its own row-level overrides for method, file system, volume label, and post-overwrite quick-format behavior. Leave a row set to `Use bulk option` to keep the old bulk behavior. Use `Apply bulk to checked` when you want to stamp the current bulk settings onto selected rows, or `Clear checked overrides` to make them follow the bulk panel again.

Overwrite methods are appropriate for conventional HDDs. For SSD/NVMe media, prefer manufacturer secure erase, ATA Secure Erase, NVMe Format/Sanitize, or crypto erase when available.

If a wipe reports a transient write timeout such as `The semaphore timeout period has expired`, MassWipe retries the write with smaller chunks and logs the retry. Repeated timeouts usually point to a drive, cable, USB dock, PCIe/SATA controller, or too many parallel wipes saturating one controller. Try disabling parallel processing, moving the disk to another port/dock, or replacing the cable if retries continue to fail.

## Disk cloning

Use `Clone drive` to open the clone management console. The clone console lists disk number, model, disk size, used space from mounted volumes, bus, volumes, serial number, and lock status. Select exactly one source disk and one or more destination disks, choose a clone mode, then press `Start clone`.

Clone modes:

- `Full disk byte-for-byte clone`: exact physical disk copy, including unused space. Destination disks must be at least as large as the source disk.
- `Used-space data copy`: faster file-level copy for data drives with mounted drive-letter volumes. The destination is erased, formatted as one fresh NTFS data volume, and files are copied with robocopy. This does not preserve boot sectors, partition layout, recovery partitions, or make a bootable exact clone.
- `Windows bootable smart clone`: Windows-native faster bootable clone for attached GPT/UEFI Windows disks with a mounted Windows partition. The destination is erased, a basic EFI/MSR/Windows partition layout is recreated, Windows files are copied with robocopy in backup mode, and boot files are rebuilt with bcdboot. This does not preserve custom partition layouts or recovery partitions.

Clone targets are destructive destinations. They must be non-system disks, unlocked if protected by the baseline, and large enough for the selected clone mode. Destination disks are left offline after cloning to avoid duplicate-signature conflicts when Windows sees the original and cloned disks attached at the same time.

Clone operations are logged, but they are not added to data-destruction certificates because cloning is not a sanitization method.
