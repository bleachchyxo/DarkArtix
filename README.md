DarkArtix
=========

A minimal Artix Linux installer built around runit, dwm, st and dmenu.

**Warning:** the installer erases the disk you choose, including `/home`.
Back up anything you care about first.

Features
--------

- Artix Linux with runit, UEFI or BIOS
- Optional graphical environment: Xorg, dwm, st, dmenu, dunst and ALSA
- NetworkManager
- Keeps existing Linux software RAID (`mdadm`) and mounts it on the new system
- Asks before erasing a disk that holds data or belongs to a RAID

Requirements
------------

- The Artix Linux runit ISO on a USB drive (or attached to a VM)
- An internet connection
- A target disk of at least 8 GB (40 GB or more for the graphical environment)

Installation
------------

Boot the ISO, then run:

    sudo pacman -Sy git
    git clone https://github.com/bleachchyxo/DarkArtix.git
    cd DarkArtix
    sudo bash install.sh

Choose option `2` to include the graphical environment. When the installer
finishes, reboot and remove the installation media.

To add the graphical environment to an existing base system, run this from a
clone of the repository:

    sudo bash graphical.sh

It upgrades the system and replaces your `~/.xinitrc`.

Disks and RAID
--------------

The installer suggests a disk when it finds a likely one. **Check its size and
model before confirming**, especially on dual-boot machines.

| Selected disk | Confirmation       |
|---------------|--------------------|
| Blank         | `y`                |
| Has data      | `ERASE sda`        |
| RAID member   | `ERASE RAID sda`   |

The new system is split into boot, root and `/home` partitions.

ext2, ext3, ext4, XFS, Btrfs, exFAT and NTFS filesystems are detected. Those
on a RAID are mounted automatically at `/mnt/<label>` (`/mnt/raid-<id>` without
a label). For other data disks, the installer asks where to mount them (`-`
skips).

### Degraded arrays

If an array is missing a disk, the installer asks whether to start it. The
default is no. Starting it does not repair it.

To return an outdated disk to a RAID1 array, check the names with `lsblk` and
`sudo mdadm --detail /dev/mdX`, then run:

    sudo mdadm --add /dev/mdX /dev/sdY

**This overwrites the added disk with the array's data.** A connected spare
disk may also start rebuilding on its own after reboot.

Tested
------

Tested in QEMU virtual machines, not yet on physical hardware:

- UEFI and BIOS installation
- RAID1 on whole disks and on partitions, healthy and degraded
- RAID6 with six disks
- Deliberate RAID erasure
- Manual recovery of an outdated RAID1 member

Not supported
-------------

- Installing the operating system onto a RAID
- Setting up LVM, encrypted volumes, ZFS or motherboard RAID

Repository structure
--------------------

    .
    ├── install.sh      base system
    ├── graphical.sh    graphical environment
    ├── Files/          configuration files
    └── README.md
