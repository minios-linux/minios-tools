% MINIOS-DATA-PATH(1) MiniOS Live Manual

## NAME
**minios-data-path** - Print the effective MiniOS boot data directory.

## SYNOPSIS
`minios-data-path`

## DESCRIPTION
Prints one canonical absolute directory path to standard output. The path
identifies the system data selected by the running initramfs, including a RAM
copy when used. It does not identify the persistence store or imply that the
directory is writable.

The command uses `/run/initramfs/minios-data-path` when present. Older initrds
are supported through their `from.log`, RAM copy location, or standard `minios`
directory under the initramfs data or ISO mount. Boot records and the
directories containing them must be root-owned and not writable by other
users. The command itself does not require root. Invalid recorded state is
never replaced by a search of other storage.

## EXIT STATUS
* `0`: The selected directory was printed.
* `1`: No MiniOS boot data directory was found.
* `2`: The runtime state could not be validated (or an argument was supplied).

No path is printed on failure.
