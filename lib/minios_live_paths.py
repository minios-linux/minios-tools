"""Access the initramfs-selected live source through the shared resolver."""

import os

from minios_data_path import resolve_data_path


def live_data_path():
    """Use the same in-package authority as the CLI, including its errors."""
    directory = resolve_data_path()
    return None if directory is None else os.fspath(directory)
