#!/usr/bin/env python3
"""Reject archive members that could escape the restore directory and
validate backup manifests before a restore is attempted."""
import json
import os
import re
import sys
import tarfile
from pathlib import PurePosixPath

# Manifest schema versions this validator understands. Restores must reject
# anything outside this set before touching the database.
SUPPORTED_SCHEMA_VERSIONS = (1,)

# Default budgets for archive expansion. These bound the work a restore can
# trigger before any member is extracted.
DEFAULT_MAX_MEMBERS = 10000
DEFAULT_MAX_UNCOMPRESSED_BYTES = 10 * 1024 * 1024 * 1024  # 10 GiB

ENV_MAX_MEMBERS = 'RESTORE_MAX_MEMBERS'
ENV_MAX_UNCOMPRESSED_BYTES = 'RESTORE_MAX_UNCOMPRESSED_BYTES'

SHA256_HEX = re.compile(r'^[0-9a-f]{64}$')

REQUIRED_STRING_FIELDS = (
    'name',
    'timestamp',
    'encryption',
    'storage',
    'source',
    'postgresServerVersion',
    'pgDumpVersion',
)

REQUIRED_COMPONENTS = ('database', 'contracts')

# Component combinations that support a full restore. A backup is only
# restorable as a full backup when every component in this tuple is present
# and carries a valid checksum. Partial exports (for example when
# BACKUP_SKIP_DB=1 or BACKUP_SKIP_CONTRACTS=1 is used) are not full backups and
# must be marked as partial so automatic full-restore selection skips them.
FULL_RESTORE_COMPONENTS = REQUIRED_COMPONENTS

# Manifest field identifying the backup kind. Full backups may omit it for
# backward compatibility; partial exports must set it to 'partial'.
BACKUP_KIND_FIELD = 'backupKind'
BACKUP_KIND_FULL = 'full'
BACKUP_KIND_PARTIAL = 'partial'
SUPPORTED_BACKUP_KINDS = (BACKUP_KIND_FULL, BACKUP_KIND_PARTIAL)

# Top-level entries a restore bundle may contain. Anything else is rejected so
# unexplained executables or unrelated files cannot ride along with a restore.
ALLOWED_TOP_LEVEL = frozenset({
    'database.sql.gz',
    'tables.txt',
    'contracts',
    'contracts.tar.gz',
    'manifest.json',
})

# Optional metadata files that may appear at the top level but are not required.
OPTIONAL_METADATA = frozenset({
    'README',
    'README.md',
    'metadata.json',
})

# Top-level components that must be present for a bundle to be restorable.
REQUIRED_TOP_LEVEL = frozenset({
    'database.sql.gz',
    'contracts',
})


def _top_level(name):
    """Return the first path component of an archive member name."""
    parts = PurePosixPath(name).parts
    return parts[0] if parts else ''


def validate_components(names):
    """Validate the set of archive member names against the component allowlist.

    Rejects unknown top-level entries and fails closed when a required
    top-level component is missing.
    """
    present = set()
    for name in names:
        top = _top_level(name)
        if not top:
            raise ValueError(f'unsupported archive member: {name}')
        if top not in ALLOWED_TOP_LEVEL and top not in OPTIONAL_METADATA:
            raise ValueError(f'unexpected top-level archive entry: {top}')
        if top != 'contracts' and len(PurePosixPath(name).parts) != 1:
            raise ValueError(f'unexpected nested path: {name}')
        present.add('contracts' if top == 'contracts.tar.gz' else top)

    missing = sorted(REQUIRED_TOP_LEVEL - present)
    if missing:
        raise ValueError(
            'archive missing required top-level component(s): ' + ', '.join(missing)
        )
    return present

# Archive members a restore plan reports on. These are informational: plan mode
# lists which are present without requiring any particular one.
KNOWN_ARCHIVE_COMPONENTS = ('database.sql.gz', 'tables.txt', 'contracts/')

# Optional, backward-compatible status fields. Older manifests omit them; when
# present they must be non-empty strings so plan mode can report them.
OPTIONAL_STATUS_FIELDS = ('upload_status', 'retention_status')


def _member_path(member):
    return PurePosixPath(member.name)


def _check_member(member):
    path = _member_path(member)
    if path.is_absolute() or '..' in path.parts:
        raise ValueError(f'unsafe archive path: {member.name}')
    if not (member.isfile() or member.isdir()):
        raise ValueError(f'unsupported archive member: {member.name}')


def normalize_member_name(name):
    """Return a canonical member path for duplicate detection.

    Strips leading './', collapses redundant slashes and resolves '.' segments
    so that equivalent spellings map to the same normalized name.
    """
    parts = []
    for part in name.split('/'):
        if part in ('', '.'):
            continue
        parts.append(part)
    return '/'.join(parts)


def _resolve_budget(explicit, env_name, default, label):
    if explicit is not None:
        value = explicit
    elif os.environ.get(env_name):
        raw = os.environ[env_name]
        try:
            value = int(raw)
        except ValueError:
            raise ValueError(f'{env_name} must be an integer, got: {raw!r}')
    else:
        value = default
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        raise ValueError(f'{label} must be a non-negative integer')
    return value


def validate(archive, max_members=None, max_uncompressed_bytes=None, *, max_bytes=None, require_components=True):
    if max_bytes is not None:
        if max_uncompressed_bytes is not None:
            raise ValueError("conflicting size limits")
        max_uncompressed_bytes = max_bytes
    max_members = _resolve_budget(
        max_members, ENV_MAX_MEMBERS, DEFAULT_MAX_MEMBERS, 'max_members'
    )
    max_uncompressed_bytes = _resolve_budget(
        max_uncompressed_bytes,
        ENV_MAX_UNCOMPRESSED_BYTES,
        DEFAULT_MAX_UNCOMPRESSED_BYTES,
        'max_uncompressed_bytes',
    )

    seen = set()
    member_count = 0
    total_size = 0
    with tarfile.open(archive, 'r:gz') as bundle:
        names = []
        for member in bundle:
            _check_member(member)
            if member.isfile() and member.mode & 0o111:
                raise ValueError(f'executable archive member: {member.name}')
            if not (member.isdir() and member.name in ('.', './')):
                names.append(member.name)
            normalized = normalize_member_name(member.name)
            if normalized in seen:
                raise ValueError(f'duplicate archive member: {member.name}')
            seen.add(normalized)

            member_count += 1
            if member_count > max_members:
                raise ValueError(
                    f'archive exceeds member budget of {max_members}'
                )
            total_size += member.size
            if total_size > max_uncompressed_bytes:
                raise ValueError(
                    'archive exceeds uncompressed size budget of '
                    f'{max_uncompressed_bytes} bytes'
                )
        if require_components:
            validate_components(names)


def inspect_archive(archive):
    """Validate archive safety and report its known components.

    Returns a dict mapping each known component name to a boolean indicating
    whether it is present. No database writes or extraction occur.
    """
    present = {name: False for name in KNOWN_ARCHIVE_COMPONENTS}
    with tarfile.open(archive, 'r:gz') as bundle:
        for member in bundle:
            _check_member(member)
            name = member.name
            if name in present:
                present[name] = True
            elif name.startswith('contracts/'):
                present['contracts/'] = True
    return present

def _require(manifest, field):
    if field not in manifest:
        raise ValueError(f'manifest missing required field: {field}')
    return manifest[field]


def _require_string(manifest, field):
    value = _require(manifest, field)
    if not isinstance(value, str) or not value:
        raise ValueError(f'manifest field {field} must be a non-empty string')
    return value


def _validate_checksum(value, label):
    if not isinstance(value, str) or not SHA256_HEX.match(value):
        raise ValueError(
            f'manifest {label} must be a 64-character lowercase hex SHA-256 string'
        )


def validate_manifest(manifest):
    """Validate a parsed manifest dict against the supported schema."""
    if not isinstance(manifest, dict):
        raise ValueError('manifest must be a JSON object')

    version = _require(manifest, 'schemaVersion')
    if isinstance(version, bool) or not isinstance(version, int):
        raise ValueError('manifest schemaVersion must be an integer')
    if version not in SUPPORTED_SCHEMA_VERSIONS:
        supported = ', '.join(str(v) for v in SUPPORTED_SCHEMA_VERSIONS)
        raise ValueError(
            f'unsupported manifest schemaVersion {version}; supported: {supported}'
        )

    for field in ('name', 'timestamp'):
        _require_string(manifest, field)
    for field, key in [('encryption', 'method'), ('storage', 'provider'), ('source', 'hostname')]:
        section = _require(manifest, field)
        if isinstance(section, dict):
            _require_string(section, key)
        else:
            _require_string(manifest, field)
    if 'versions' in manifest:
        versions = manifest['versions']
        if not isinstance(versions, dict):
            raise ValueError('invalid versions object')
        for key in ('postgresServer', 'pgDumpClient'):
            _require_string(versions, key)
    else:
        _require_string(manifest, 'postgresServerVersion')
        _require_string(manifest, 'pgDumpVersion')

    for field in OPTIONAL_STATUS_FIELDS:
        if field in manifest:
            _require_string(manifest, field)

    size = _require(manifest, 'sizeBytes')
    if isinstance(size, bool) or not isinstance(size, int) or size < 0:
        raise ValueError('manifest sizeBytes must be a non-negative integer')

    checksum = _require(manifest, 'checksum')
    if not isinstance(checksum, dict):
        raise ValueError('manifest checksum must be an object')
    algorithm = _require(checksum, 'algorithm')
    if algorithm != 'sha256':
        raise ValueError('manifest checksum.algorithm must be a non-empty string')
    _validate_checksum(_require(checksum, 'value'), 'checksum.value')

    artifacts = _require(manifest, 'artifacts')
    if isinstance(artifacts, dict):
        for key in ('archive', 'encrypted', 'manifest'):
            _require_string(artifacts, key)
    elif not isinstance(artifacts, list):
        raise ValueError('manifest artifacts must be a list')

    kind = manifest.get(BACKUP_KIND_FIELD, BACKUP_KIND_FULL)
    if not isinstance(kind, str) or kind not in SUPPORTED_BACKUP_KINDS:
        raise ValueError(
            f'manifest {BACKUP_KIND_FIELD} must be one of: '
            + ', '.join(SUPPORTED_BACKUP_KINDS)
        )

    components = _require(manifest, 'componentChecksums')
    if not isinstance(components, dict):
        raise ValueError('manifest componentChecksums must be an object')
    unknown = sorted(set(components) - set(REQUIRED_COMPONENTS))
    if unknown:
        raise ValueError(
            'unexpected component checksum keys: ' + ', '.join(unknown)
        )
    if kind == BACKUP_KIND_FULL:
        missing = [c for c in FULL_RESTORE_COMPONENTS if c not in components]
        if missing:
            raise ValueError(
                'full backup manifest componentChecksums missing required '
                'component(s): ' + ', '.join(missing)
            )
    else:
        if not components:
            raise ValueError(
                'partial backup manifest must list at least one component checksum'
            )
    for component, value in components.items():
        _validate_checksum(value, f'componentChecksums.{component}')

    return manifest


def is_full_backup(manifest):
    """Return True when a validated manifest describes a full backup.

    Partial exports are explicitly identified and must never be selected for
    an automatic full restore.
    """
    return manifest.get(BACKUP_KIND_FIELD, BACKUP_KIND_FULL) == BACKUP_KIND_FULL


def _sha256_fileobj(fileobj):
    import hashlib
    digest = hashlib.sha256()
    while True:
        chunk = fileobj.read(1024 * 1024)
        if not chunk:
            break
        digest.update(chunk)
    return digest.hexdigest()


def _archive_component_digests(archive):
    """Compute SHA-256 digests for each component present in the archive.

    Returns a dict mapping component name to hex digest. The database
    component is hashed from 'database.sql.gz'; the contracts component is
    hashed from the concatenated contents of every member under 'contracts/'
    (or from 'contracts.tar.gz' when that is used instead).
    """
    digests = {}
    contracts_digest = None
    with tarfile.open(archive, 'r:gz') as bundle:
        for member in bundle:
            if not member.isfile():
                continue
            name = normalize_member_name(member.name)
            if name == 'database.sql.gz':
                handle = bundle.extractfile(member)
                if handle is None:
                    raise ValueError('unable to read database.sql.gz from archive')
                digests['database'] = _sha256_fileobj(handle)
            elif name == 'contracts.tar.gz':
                handle = bundle.extractfile(member)
                if handle is None:
                    raise ValueError('unable to read contracts.tar.gz from archive')
                digests['contracts'] = _sha256_fileobj(handle)
            elif name.startswith('contracts/'):
                if contracts_digest is None:
                    import hashlib
                    contracts_digest = hashlib.sha256()
                handle = bundle.extractfile(member)
                if handle is None:
                    raise ValueError(f'unable to read {member.name} from archive')
                contracts_digest.update(name.encode('utf-8'))
                contracts_digest.update(b'\0')
                while True:
                    chunk = handle.read(1024 * 1024)
                    if not chunk:
                        break
                    contracts_digest.update(chunk)
    if contracts_digest is not None and 'contracts' not in digests:
        digests['contracts'] = contracts_digest.hexdigest()
    return digests


def validate_manifest_against_archive(manifest, archive):
    """Validate a manifest against the archive it describes.

    Ensures the manifest's declared components match the archive contents and
    that every included component's checksum matches the archive bytes.
    """
    validate_manifest(manifest)
    digests = _archive_component_digests(archive)
    declared = manifest['componentChecksums']
    missing_in_archive = sorted(set(declared) - set(digests))
    if missing_in_archive:
        raise ValueError(
            'manifest declares component(s) absent from archive: '
            + ', '.join(missing_in_archive)
        )
    undeclared = sorted(set(digests) - set(declared))
    if undeclared:
        raise ValueError(
            'archive contains component(s) not declared in manifest: '
            + ', '.join(undeclared)
        )
    for component, expected in declared.items():
        actual = digests[component]
        if actual != expected:
            raise ValueError(
                f'checksum mismatch for component {component}: '
                f'expected {expected}, got {actual}'
            )
    return manifest


def validate_manifest_file(path):
    """Load and validate a manifest JSON file, returning the parsed manifest."""
    with open(path, encoding='utf-8') as handle:
        try:
            manifest = json.load(handle)
        except json.JSONDecodeError as error:
            raise ValueError(f'invalid manifest JSON: {error}') from error
    return validate_manifest(manifest)


def build_status(upload, prune):
    recoverable = upload.get('ok') is True
    return dict(upload=upload, prune=prune, recoverable=recoverable,
                ok=recoverable and prune.get('ok') is True)


def build_dry_run_plan(*, components, destination, retention, credentials=None):
    return dict(dryRun=True, components=components, destination=destination,
                retention=retention, mutations=[])


def render_dry_run_plan(plan):
    return json.dumps(plan, sort_keys=True)


def age_encrypt(source, output, *, recipient_file):
    import subprocess
    subprocess.run(['age', '-R', recipient_file, '-o', output, '--', source], check=True)


def age_decrypt(source, output, *, identity_file):
    import subprocess
    subprocess.run(['age', '-d', '-i', identity_file, '-o', output, '--', source], check=True)


def _parse_args(argv):
    """Parse positional archive/manifest plus optional budget flags."""
    max_members = None
    max_uncompressed_bytes = None
    positional = []
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg == '--max-members':
            index += 1
            if index >= len(argv):
                raise ValueError('--max-members requires a value')
            max_members = argv[index]
        elif arg.startswith('--max-members='):
            max_members = arg.split('=', 1)[1]
        elif arg == '--max-uncompressed-bytes':
            index += 1
            if index >= len(argv):
                raise ValueError('--max-uncompressed-bytes requires a value')
            max_uncompressed_bytes = argv[index]
        elif arg.startswith('--max-uncompressed-bytes='):
            max_uncompressed_bytes = arg.split('=', 1)[1]
        else:
            positional.append(arg)
        index += 1

    if not positional:
        raise ValueError(
            'usage: validate-archive.py [--max-members N] '
            '[--max-uncompressed-bytes N] <archive> [manifest]'
        )
    if len(positional) > 2:
        raise ValueError(
            'usage: validate-archive.py [--max-members N] '
            '[--max-uncompressed-bytes N] <archive> [manifest]'
        )

    def _to_int(value, label):
        if value is None:
            return None
        try:
            return int(value)
        except ValueError:
            raise ValueError(f'{label} must be an integer, got: {value!r}')

    return (
        positional[0],
        positional[1] if len(positional) > 1 else None,
        _to_int(max_members, '--max-members'),
        _to_int(max_uncompressed_bytes, '--max-uncompressed-bytes'),
    )


if __name__ == '__main__':
    try:
        if len(sys.argv) == 3 and sys.argv[1] == '--manifest':
            validate_manifest_file(sys.argv[2])
            sys.exit(0)
        if len(sys.argv) == 3 and sys.argv[1] == '--allowlist':
            validate(sys.argv[2])
            sys.exit(0)
        archive, manifest, max_members, max_uncompressed_bytes = _parse_args(
            sys.argv[1:]
        )
        validate(archive, max_members, max_uncompressed_bytes)
        if manifest is not None:
            manifest_data = validate_manifest_file(manifest)
            validate_manifest_against_archive(manifest_data, archive)
    except (OSError, ValueError, tarfile.TarError) as error:
        sys.exit(str(error))
