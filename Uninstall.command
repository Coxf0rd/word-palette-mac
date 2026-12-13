#!/bin/zsh -f
set -eu
cd -- "${0:A:h}"
exec /bin/zsh -f ./Install.command --remove "$@"
