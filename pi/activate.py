import logging
from pathlib import Path


def activate(root):
    active = root / 'current'
    pending = root / 'pending'
    rollback = root / 'rollback'
    if rollback.is_symlink():
        candidate = active.readlink()
        pending.unlink(missing_ok=True)
        rollback.replace(active)
        if candidate != active.readlink():
            logging.warning('Rolled back unsuccessful OpenRooms update')
            (root / 'failed').write_text((root / candidate / 'VERSION').read_text().strip())
    elif pending.is_symlink():
        rollback.symlink_to(active.readlink())
        pending.replace(active)


if __name__ == '__main__':
    activate(Path(__file__).parent)
