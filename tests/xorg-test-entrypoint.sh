#!/usr/bin/env bash
# Disposable test fixture only. Keep Xorg and xrdp synchronous log writes off the
# container overlay filesystem; export Xorg logs before restart and cleanup.
set -euo pipefail
install -d -o browser -g browser -m 0700 /run/xrdp/test-logs
install -d -o root -g root -m 0755 /run/xrdp/daemon-logs
install -m 0640 -o xrdp -g adm /dev/null /run/xrdp/daemon-logs/xrdp.log
install -m 0640 -o root -g adm /dev/null /run/xrdp/daemon-logs/xrdp-sesman.log
ln -sf /run/xrdp/daemon-logs/xrdp.log /var/log/xrdp.log
ln -sf /run/xrdp/daemon-logs/xrdp-sesman.log /var/log/xrdp-sesman.log
sed -i 's|^param=\.xorgxrdp\.%s\.log$|param=/run/xrdp/test-logs/xorg.%s.log|' /etc/xrdp/sesman.ini
grep -Fxq 'param=/run/xrdp/test-logs/xorg.%s.log' /etc/xrdp/sesman.ini
exec /entrypoint.sh "$@"
