I compared this against the fixes we discussed. **This is still essentially your original v1.1** — the unmount handling and `partprobe` haven't been changed.

There are four things I'd fix before running it.

### **1. Disk cleanup can silently fail**

This is the biggest safety issue:

```
lsblk -nrpo NAME "$DISK" | xargs -rn1 umount 2>/dev/null || true
```

It ignores failures, so the installer can wipe a disk even if one of its partitions is still mounted.

Use a dedicated cleanup function that unmounts child partitions first and verifies they are no longer mounted.

### **2. Live USB detection can fail open**

If `/run/artix/bootmnt` doesn't exist, `live_source` becomes empty. Your disk selector then lists every disk, potentially including the USB you're booted from.

I would make the installer refuse to proceed when it cannot identify the live medium, rather than silently showing every disk.

### **3. Timezone selection has a usability bug**

At the initial region selection, `list_entries` includes files as well as directories. That means entries such as `zone.tab` can appear as selectable regions.

Also, timezone aliases can be symlinks, which your `-type f` default search misses.

The selector should distinguish directories from timezone files and symlinks.

### **4. Replace&#x20;**`partprobe`

Use:

```
blockdev --rereadpt "$DISK"
udevadm settle
```

This avoids relying on `parted` being installed in the live environment.

### **My verdict**

| Component              | Status                |
| ---------------------- | --------------------- |
| Bash structure         | Good                  |
| Naming and readability | Good                  |
| BIOS partition layout  | Good                  |
| UEFI partition layout  | Good                  |
| Package selection      | Good starting point   |
| Password handling      | Good                  |
| GRUB fallback          | Good approach         |
| Disk cleanup           | Needs fixing          |
| Live USB detection     | Needs fixing          |
| Timezone selector      | Needs fixing          |
| Boot verification      | Basic, not conclusive |

**I would keep your v1.1 structure rather than rewrite everything.** The installer is already reasonably compact. Adding more complexity isn't the goal; preventing destructive mistakes and making installations repeatable is.

One important distinction: the GRUB fallback mechanism improves UEFI boot compatibility, but we still haven't established the actual cause of your original reinstall/boot issue. Repeated BIOS and UEFI VM tests are necessary before calling that fixed.
