% SB(1) MiniOS Live Manual

## NAME
**sb** - A utility for managing MiniOS bundles.

## SYNOPSIS
`sb COMMAND [OPTIONS]`

## DESCRIPTION
**sb** manages active MiniOS bundles and dispatches to the converter and
session-capture tools.

## COMMANDS

* `activate BUNDLE`
  Mounts a readable bundle and adds it to the AUFS root union. If the invoking
  desktop user has an Xfce panel running, `sb` restarts the panel in the same
  user session after the module is attached so application menus and panel
  plugins immediately see the changed runtime filesystem.

* `deactivate BUNDLE`
  Removes an active bundle from the AUFS root union and unmounts it. If the
  invoking desktop user has an Xfce panel running, `sb` temporarily stops the
  panel and its plugin processes before removing the AUFS branch, then restores
  the panel in the same user session. This releases application-menu watches
  that can otherwise keep files in the module busy.
  On MiniOS 5 bases, simple mode leaves dpkg status to the root union; a writable
  status file continues to take precedence over module status. Merged mode
  uses the installed MiniOS Live Config merger.

* `list [--json]`
  Lists the bundles that actually compose the running AUFS or OverlayFS root,
  from lowest to highest priority. `list` keeps the historical tab-separated
  mountpoint/backing-file output. `list --json` emits one machine-readable
  result containing the union backend and ordered module records. A backing
  source that cannot be read without privilege is reported as `null` rather
  than hiding the active module.

* `next-boot [--json]`
  Lists the module composition selected by the current MiniOS boot rules. It
   reads the effective MiniOS data tree and its `modules/` tree. When the store
   at `/run/initramfs/memory/perch` is on a different block device from the
   selected tree, its `minios/` system modules and `minios/modules/` are included
   independently of persistence activation.
  The session directory is not used as a partition root. Current `bext`, `load`,
  and `noload` parameters are applied. Later
  sources replace an earlier module with the same basename before final layer
  ordering. JSON additionally reports whether a durable writable add target is
  available and whether each selected module can be disabled. The JSON result
  returns excluded modules separately in `disabled_modules`.

* `next-boot add FILE [--json]`
  Adds a valid SquashFS module to durable next-boot storage. A separate durable
  writable persistence store is preferred; otherwise the effective MiniOS
  `modules/` directory is used only when it is itself durable and writable.
  The module must match the current `bext`, `load`, and `noload` rules. Copying
  is staged under a non-module name, validated, fsynced, and atomically
  published without replacing an existing module. The package-state format
  must match the next-boot chain. Format-1 validation extracts only dpkg
  package metadata from the staged archive. Requires root.

* `next-boot disable NAME [--json]`
  Atomically moves the selected user module from `modules/` to the sibling
  `modules-disabled/` store. The file is preserved but excluded from future
  boots. Base modules and modules on read-only or volatile sources are refused.
  The resulting selection must have compatible package-state formats. If
  the moved module overrode a lower-priority module with the same name, that
  module is included in the check when selected by the boot filters.
  `next-boot remove` is retained as an alias with the same safe behavior.
  With a tools-only upgrade on MiniOS 5.1.1, the original merged-mode updater
  can leave a package listed as installed after reboot even when the module is
  absent. Removing that stale record requires an updated MiniOS Live Config.
  Legacy modules do not need `minios-dpkg-state` for this.
  Requires root.

* `next-boot enable NAME [--json]`
  Validates the module from `modules-disabled/` with the same checks as `add`,
  then moves it to `modules/` in a single rename without replacing an existing
  file. Both directories must be on the same filesystem. Requires root.

* `next-boot delete NAME [--json]`
  Permanently deletes a module from writable `modules-disabled/` storage. The
  command refuses active modules, read-only stores, and unsafe names. Disable a
  module first and verify the next-boot composition before deleting it.
  Requires root.

* `inspect FILE [--json]`
  Lists a SquashFS module without extracting it. The command is rootless and
  does not require a running MiniOS live session. `--json` returns the absolute
  input path, compressed file size, entry count, and ordered relative paths.
  Invalid or ambiguous listings fail without publishing a JSON result.

* `savechanges`
  Runs **savechanges** with the remaining arguments.

* `rm DIR` or `rmdir DIR`
  Always refuses. It does not load MiniOS configuration, require root, unmount,
  or remove the supplied path.

* `conv SOURCE TARGET`
  If *SOURCE* is a directory, runs **dir2sb**; otherwise it runs **sb2dir**.
  The arguments are passed to that converter.

* `help`
  Displays the script usage help.

* `version`
  Displays version information of the script.

## USAGE NOTES

1. `list`, the read-only `next-boot` query, `inspect`, `help`, and `version`
   do not require root. The `next-boot` mutations `add`, `disable`, `remove`,
   `enable`, and `delete` require root.
   `activate`, `deactivate`, `savechanges`, and the compatibility `conv`
   dispatcher retain their privilege requirements. Run privileged commands as
   root, for example with `sudo` when configured.
2. Native MiniOS runtime state is read from `/run/initramfs/memory`. The Debian
   live-boot `/lib/live/mount` layout remains a compatibility fallback.
3. `activate` and `deactivate` are available only when `/` is actually mounted
   as AUFS. Merely having AUFS support in the kernel is not sufficient.
4. JSON query modes write no result to stdout when their authoritative state
   cannot be determined or inspected. An empty module list is emitted only
   after successful inspection.
5. The `conv` command checks that its first argument is readable before
   dispatching; provide both converter operands.

## EXAMPLES

- `sb activate example_bundle.sb`
- `sb deactivate example_bundle.sb`
- `sb list`
- `sb list --json`
- `sb next-boot`
- `sb next-boot --json`
- `sudo sb next-boot add 50-extra.sb`
- `sudo sb next-boot disable 50-extra.sb`
- `sudo sb next-boot enable 50-extra.sb`
- `sudo sb next-boot disable 50-extra.sb`
- `sudo sb next-boot delete 50-extra.sb`
- `sb savechanges session.sb`
- `sb rm example_directory`
- `sb conv example_directory example.sb`
- `sb conv example.sb example_directory`

## SEE ALSO

[rmsbdir(1)](man:rmsbdir.1)

[sb2dir(1)](man:sb2dir.1)

[dir2sb(1)](man:dir2sb.1)
