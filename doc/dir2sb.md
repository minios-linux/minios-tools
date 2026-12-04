% DIR2SB(1) MiniOS Live Manual

## NAME
**dir2sb** - Convert a directory tree into a compressed .sb module.

## SYNOPSIS
`dir2sb [OPTIONS] SOURCE_DIRECTORY TARGET`

## DESCRIPTION
**dir2sb** packages the contents of *SOURCE_DIRECTORY* into a compressed
SquashFS module with **mksquashfs**. The contents of the source become the
module root; the module does not gain an extra top-level directory named after
the source. The command does not require a particular filename extension;
**.sb** is the usual extension.

The conversion is rootless and non-destructive by default. The source tree is
opened before compression, so replacing its pathname cannot redirect the
compressor. An existing *TARGET* is never overwritten. The module is built in
a mode-0700 private workspace on the destination filesystem and published
atomically without replacement. Cleanup verifies the workspace identity;
publication failures remove only the converter-owned output inode.

## OPTIONS
* **-c, --comp** *TYPE*: Compression type: zstd (default), gzip, lzo, lz4, xz.
* **-b, --bext** *EXT*: Bundle extension displayed in help text (default: sb).
* **--keep-ownership**: Preserve all source owners and groups instead of applying
  the module ownership rules below. Requires privilege.
* **--allow-special**: Permit device nodes, sockets, and FIFOs in the source.
  Requires privilege.
* **--json**: Write pure NDJSON phase objects for prepare, compress, verify,
  publish, and complete, followed by a JSON result with the output path, device,
  inode, size, SHA-256 digest, and compression.
* **--no-color**: Disable colored diagnostics.
* **--cancel-file** *PATH*: Cancel when the caller creates this marker at an
  absolute path. GUI callers use a private directory so cancellation works
  across the PolicyKit privilege boundary. The backend never writes the marker.
* **--help**: Display help and exit.
* **--version**: Display version information and exit.

## ARGUMENTS
* **SOURCE_DIRECTORY**: The directory whose contents become the module root.
  Required.
* **TARGET**: The output module path. It must not already exist; its parent
  directory must already exist. Required.

## EXIT STATUS
* **0**: Success.
* **1**: Usage, option, privilege, or required-tool error.
* **2**: The source is not a directory, or the target directory is missing.
* **3**: Special-object scanning or source-tree validation failed.
* **4**: The target already exists, or private staging cannot be reserved.
* **5**: The module could not be built, staged, or published.
* **130**: Interrupted by SIGINT or SIGTERM.

## USAGE NOTES
Folders extracted by **sb2dir** carry **.minios-module-origin.json**. When this
record confirms privileged extraction, **dir2sb** automatically preserves all
owners, modes, extended attributes and special objects, and requires root.
It does not apply the new-folder normalization rules to an extracted module.
The origin record is excluded from the resulting module. Keep it with the tree
when moving or copying the extracted folder, and preserve the tree's metadata.
An invalid record or a record of unprivileged extraction blocks repackaging;
re-extract the original module with **sb2dir --keep-ownership** as root.

When the origin record includes the original dpkg format, **dir2sb** verifies
that the tree and resulting archive retain that format. It can repackage a
legacy module this way without a running MiniOS base or `minios-dpkg-state`.
Format-1 records are still validated with `minios-dpkg-state`. Older origin
records without a format use the same live-base checks as a new folder.

For a newly created folder without an origin record:

1. Root privileges are not required for an ordinary rootless conversion.
   Inside the module, ordinary user and group IDs (1000–60000, inclusive) are
   replaced with root outside **/home** and **/opt**. These two trees retain the
   ownership of their contents. System IDs, including nobody and dynamic system
   users, are preserved. UID and GID are handled independently, so a root-owned
   file can retain its service group. The module root and the standard top-level
   directories (**/bin**, **/boot**, **/dev**, **/etc**, **/home**, **/lib**,
   **/lib32**, **/lib64**, **/libx32**, **/media**, **/mnt**, **/opt**, **/proc**,
   **/root**, **/run**, **/sbin**, **/srv**, **/sys**, **/tmp**, **/usr**, **/var**)
   are root:root; merged-/usr symlinks at these paths are handled the same way.
   Source ownership and permission bits are not changed. **--keep-ownership**
   bypasses these rules entirely.
2. Device nodes, sockets, and FIFOs cannot round-trip rootlessly and are
   rejected unless **--allow-special** is given with sufficient privilege.
3. Regular files, permission bits, symbolic links, empty directories, and user
   extended attributes are supported by the converter pair when the installed
   SquashFS tools and destination filesystem support them.
4. The staged module must pass **unsquashfs -s** before publication. A tool
   process group that leaves descendants is terminated and treated as failure.
5. Hard links are preserved unless linked paths require different owners under
   these rules. For such a source, hard links are stored as independent inodes
   so normalization cannot change ownership of data in **/home** or **/opt**.
   SquashFS still deduplicates identical file contents.
6. These rules cannot recover ownership already lost during unprivileged
   extraction. For an older extracted tree without an origin record, use
   privileged **dir2sb --keep-ownership** only if it was extracted with its
   original owners. Merely containing **usr** or **etc** does not identify an
   extracted module.

## OUTPUT

Without **--json**, a successful conversion writes `Created: PATH` to standard
output. Frontend diagnostics use the `E:` prefix on standard error; raw
**mksquashfs** diagnostics may precede them on failure. Colors are used only
when enabled.

File publication uses `renameat2(RENAME_NOREPLACE)` where available. If that
operation is unavailable for a regular file, **dir2sb** uses an atomic
no-replace hard-link publication fallback. It never replaces an existing path.

## EXAMPLES
* Package the contents of `my-app` into `my-app.sb`:
   `dir2sb my-app my-app.sb`

* Package with xz compression and a machine-readable result:
   `dir2sb --comp xz --json my-app my-app.sb`

## SEE ALSO

[sb2dir(1)](man:sb2dir.1)

[sb(1)](man:sb.1)
