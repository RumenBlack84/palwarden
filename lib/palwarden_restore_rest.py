# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
"""Preserve the local REST identity in a pinned, private restore staging tree."""

import os
import re
import secrets
import stat



class RestoreSettingsError(Exception):
    pass


SECTION = '[/Script/Pal.PalGameWorldSettings]'
NAME = 'PalWorldSettings.ini'
LIMIT = 1024 * 1024
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
SETTING = re.compile(r'^OptionSettings\s*=\s*\((.*)\)[ \t]*$', re.MULTILINE | re.IGNORECASE)


def _read(dirfd, name):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dirfd)
    with os.fdopen(fd, 'rb') as stream:
        st = os.fstat(stream.fileno())
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
            raise RestoreSettingsError('staged game settings must be a regular, unlinked file')
        data = stream.read(LIMIT + 1)
    if len(data) > LIMIT:
        raise RestoreSettingsError('staged game settings exceed size limit')
    return data.decode('utf-8-sig')


def _runtime(path):
    # Match the renderer's literal double-quoted assignments without executing
    # a shell as root: the in-container settings file is owned by steam.
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise RestoreSettingsError('invalid runtime REST settings file')
        data = stream.read(LIMIT + 1)
    if len(data) > LIMIT:
        raise RestoreSettingsError('runtime REST settings exceed size limit')
    chosen = {}
    keys = {'REST_API_ENABLED', 'REST_API_HOST', 'REST_API_PORT', 'ADMIN_PASSWORD'}
    for line in data.decode().splitlines():
        key, sep, value = line.strip().removeprefix('export ').partition('=')
        if not sep or key not in keys:
            continue
        if re.fullmatch(r'"(?:[^"\\$`]|\\["\\$`])*"', value):
            value = re.sub(r'\\(["\\$`])', r'\1', value[1:-1])
        elif not re.fullmatch(r'[A-Za-z0-9_.:/-]*', value):
            raise RestoreSettingsError('runtime REST settings require literal values')
        chosen[key] = value
    enabled = chosen.get('REST_API_ENABLED')
    if enabled is None:
        return {}
    if enabled == 'False':
        return {'restapienabled': ('RESTAPIEnabled', 'False')}
    port = chosen.get('REST_API_PORT') or '8212'
    password = chosen.get('ADMIN_PASSWORD', '')
    if (enabled != 'True' or not password or any(ord(c) < 32 or ord(c) == 127 for c in password)
            or (chosen.get('REST_API_HOST') or '127.0.0.1') not in {'127.0.0.1', 'localhost', '::1'}
            or not re.fullmatch(r'[0-9]{1,5}', port) or not 1 <= int(port) <= 65535):
        raise RestoreSettingsError('invalid enabled runtime REST settings')
    escaped = password.replace('\\', '\\\\').replace('"', '\\"')
    return {'restapienabled': ('RESTAPIEnabled', 'True'),
            'restapiport': ('RESTAPIPort', str(int(port))),
            'adminpassword': ('AdminPassword', f'"{escaped}"')}


def _options(text):
    # Pin the single option array to the game section. Do not accept an
    # alternative assignment operator or a second array that can override it.
    sections = re.findall(r'^\s*\[([^\]\n]+)\][ \t]*$', text, re.MULTILINE)
    if sum(s.casefold() == SECTION[1:-1].casefold() for s in sections) != 1:
        raise RestoreSettingsError('missing or duplicate staged game settings section')
    entries = list(SETTING.finditer(text))
    aliases = re.findall(r'^[ \t]*[+.!-]?[ \t]*OptionSettings[ \t]*=', text, re.MULTILINE | re.IGNORECASE)
    if len(entries) != 1 or len(aliases) != 1:
        raise RestoreSettingsError('missing or ambiguous staged OptionSettings')
    match = entries[0]
    heads = re.findall(r'^[ \t]*\[([^\]\n]+)\][ \t]*$', text[:match.start()], re.MULTILINE)
    if not heads or heads[-1].casefold() != SECTION[1:-1].casefold():
        raise RestoreSettingsError('OptionSettings is outside the staged game settings section')
    body = match[1]
    start, depth, quoted, escaped = 0, 0, False, False
    parts = []
    for i, c in enumerate(body):
        if escaped:
            escaped = False
        elif quoted and c == '\\':
            escaped = True
        elif c == '"':
            quoted = not quoted
        elif not quoted:
            if c == '(':
                depth += 1
            elif c == ')':
                depth -= 1
            elif c == ',' and depth == 0:
                parts.append(body[start:i])
                start = i + 1
        if depth < 0:
            raise RestoreSettingsError('malformed staged OptionSettings')
    if depth or quoted or escaped:
        raise RestoreSettingsError('malformed staged OptionSettings')
    if body.strip():
        parts.append(body[start:])
    options = {}
    for i, part in enumerate(parts):
        key, sep, value = part.partition('=')
        k = key.strip().casefold()
        # Palworld itself emits empty values (e.g. DenyTechnologyList=).
        # Preserve them verbatim unless this is one of our managed fields.
        if not sep or not re.fullmatch(r'[a-z][a-z0-9_]*', k) or k in options:
            raise RestoreSettingsError('malformed or duplicate staged option')
        options[k] = (i, value.strip())
    return match, parts, options


def prepare(staging_fd, runtime_path):
    """Apply and verify settings through the already pinned staging directory."""
    fds = []
    temp = None
    try:
        try:
            wanted = _runtime(runtime_path)
        except FileNotFoundError:
            return
        if not wanted:
            return
        directory = staging_fd
        for component in ('Config', 'LinuxServer'):
            try:
                child = os.open(component, DIR_FLAGS, dir_fd=directory)
            except FileNotFoundError:
                os.mkdir(component, 0o700, dir_fd=directory)
                child = os.open(component, DIR_FLAGS, dir_fd=directory)
            fds.append(child)
            directory = child
        try:
            original = _read(directory, NAME)
        except FileNotFoundError:
            original = ''
        if not original.strip():
            original = f'{SECTION}\nOptionSettings=()\n'
        match, parts, options = _options(original)
        for k, (key, value) in wanted.items():
            part = f'{key}={value}'
            if k in options:
                parts[options[k][0]] = part
            else:
                parts.append(part)
        text = original[:match.start(1)] + ','.join(parts) + original[match.end(1):]
        name = f'.rest-{secrets.token_hex(8)}'
        fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=directory)
        temp = name
        with os.fdopen(fd, 'wb') as stream:
            stream.write(text.encode())
        os.replace(temp, NAME, src_dir_fd=directory, dst_dir_fd=directory)
        temp = None
        _, _, verified = _options(_read(directory, NAME))
        if any(k not in verified or verified[k][1] != value for k, (_, value) in wanted.items()):
            raise RestoreSettingsError('staged REST settings did not verify')
    except (OSError, UnicodeError):
        raise RestoreSettingsError('could not safely prepare staged REST settings') from None
    finally:
        if temp is not None:
            os.unlink(temp, dir_fd=directory)
        for fd in reversed(fds):
            os.close(fd)
