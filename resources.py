import os
from pathlib import Path


MIB = 1024 ** 2
GIB = 1024 ** 3
MIN_MEMORY = 4_000_000_000
MIN_VOLUME = 4_500_000_000
MIN_FREE = 768 * MIB
GRACE_SECONDS = 600


def memory_limit(root=Path('/sys/fs/cgroup'), membership=Path('/proc/self/cgroup')):
    candidates = {root / 'memory.max', root / 'memory/memory.limit_in_bytes'}
    try:
        for entry in membership.read_text().splitlines():
            _, controllers, group = entry.split(':', 2)
            if '..' in Path(group).parts:
                continue
            if not controllers:
                base, filename = root, 'memory.max'
            elif 'memory' in controllers.split(','):
                base, filename = root / 'memory', 'memory.limit_in_bytes'
            else:
                continue
            directory = base / group.lstrip('/')
            while directory != base:
                candidates.add(directory / filename)
                directory = directory.parent
    except (OSError, ValueError):
        pass

    limits = []
    for path in candidates:
        try:
            value = int(path.read_text().strip())
            if 0 < value < 1 << 60:
                limits.append(value)
        except (OSError, ValueError):
            pass
    return min(limits, default=None)


def preflight(storage, disk, environ=os.environ):
    problems = []
    ram = 4096
    cpus = 3
    disk_mib = 8192
    limit = memory_limit()

    try:
        ram = int(environ.get('ANDROID_RAM_MB', ram))
        cpus = int(environ.get('ANDROID_VCPUS', cpus))
        if not (2048 <= ram <= 16384 and 1 <= cpus <= 8):
            raise ValueError
    except ValueError:
        problems.append('Set ANDROID_RAM_MB between 2048 and 16384 and ANDROID_VCPUS between 1 and 8.')
    if limit is not None and limit < MIN_MEMORY:
        problems.append(f'The service has {limit / 1e9:.2f} GB of RAM. Android Cloud needs a 4 GB service limit or higher.')
    elif limit is not None:
        ram = min(ram, ((limit - 1536 * MIB) // (128 * MIB)) * 128)

    if environ.get('RAILWAY_ENVIRONMENT_ID') and environ.get('RAILWAY_VOLUME_MOUNT_PATH') != '/storage':
        problems.append('Attach a persistent Railway volume at /storage.')
    else:
        try:
            stats = os.statvfs(storage)
            capacity = stats.f_blocks * stats.f_frsize
            available = stats.f_bavail * stats.f_frsize
            if stats.f_flag & os.ST_RDONLY or not os.access(storage, os.W_OK):
                problems.append('The volume is read-only. Attach a writable volume at /storage.')
            elif capacity < MIN_VOLUME:
                problems.append(f'The volume has {capacity / 1e9:.2f} GB of capacity. Use a Railway volume of at least 5 GB.')
            elif available < MIN_FREE:
                problems.append('The volume is nearly full. Leave at least 768 MiB free in Railway Volume Settings.')
            elif not disk.exists():
                disk_mib = min(disk_mib, ((capacity - GIB) // (128 * MIB)) * 128)
        except OSError:
            problems.append('Check that the volume at /storage is attached and writable.')
    return problems, ram, cpus, disk_mib, limit
