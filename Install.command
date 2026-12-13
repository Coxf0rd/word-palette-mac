#!/bin/zsh -f
set -eu
cd -- "${0:A:h}"
if [[ "${1:-}" = "--remove" ]]; then
  shift
  exec /usr/bin/python3 -IB tools/setup.py remove "$@"
fi
if ! /usr/bin/xcode-select -p >/dev/null 2>&1; then
  echo 'Нужны Apple Command Line Tools. См. инструкцию README.md.'
  exit 1
fi
for py in /opt/homebrew/bin/python3 /usr/local/bin/python3 \
    /Library/Frameworks/Python.framework/Versions/{3.15,3.14,3.13,3.12,3.11}/bin/python3 \
    /usr/bin/python3; do
  if [[ -x "$py" ]] && "$py" -IB -c 'import sys,pip; sys.exit(not (sys.implementation.name=="cpython" and (3,11)<=sys.version_info[:2]<=(3,15)))' 2>/dev/null; then
    exec "$py" -IB tools/setup.py install "$@"
  fi
done
echo 'Нужен CPython 3.11–3.15 с pip (python.org или Homebrew). См. README.md.'
exit 1
