# Kernarium Roadmap

## Now
- Guest switch stability
- Docker command input, LXC tar.xz, rootfs folder import
- Boot-base rebuild

## Next
- Snapshot/backup, guest library (implemented: overlay snapshots with restore safety copy, search/sort/pin/duplicate, storage summary with real allocated on-disk usage, sparse virtual size shown as capacity)
- GPU/Steam tuning (implemented: 256 MiB Mesa shader cache, Gaming preset in Settings)
- Clipboard, resize, persistence polish (implemented: selection Copy, capped pending console output, partial-write resize forwarding, overlay fsync on grow)

## Later
- Tier 1 containers inside the guest (implemented: `kernarium-container` helper installed by boot /init, boot-menu Containers sheet; needs rebuilt boot base), JIT stated per start with visible on/off badge (implemented; was silently gadgets)
- Dual guest research ([research](dual-running-and-native-performance.md): hibernate-swap measurement implemented — quiesce, confirmed settled storage, clean power-off, boot other guest, timed legs and swap-back record; RAM is not yet resident across the swap, two live kernels is a redesign), app distribution (implemented: opt-in publish_release workflow input creates a GitHub Release with the unsigned IPA and an AltStore source JSON), copy-diagnostics for bug reports (implemented: build/JIT/storage/guest list, no device identifier), log export for debugging (implemented: rotating Documents/Logs file with timestamped app events and ANSI-stripped guest console, boot-menu Export log with diagnostics header, share and clear)
