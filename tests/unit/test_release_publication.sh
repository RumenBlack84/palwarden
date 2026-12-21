#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -eu
exec python3 -B "$(dirname "$0")/../test_release_publication.py"
