#!/usr/bin/env bash
set -euo pipefail
umask 077

binary=/usr/local/bin/sing-box
config=/etc/sing-box/config.json
service=sing-box.service
api=https://api.github.com/repos/SagerNet/sing-box/releases/latest

die() { printf '%s\n' "$*" >&2; exit 1; }
usage() { printf 'Usage: %s [--check | --apply]\n' "${0##*/}"; }

mode=${1:---check}
case "$mode" in
  --help|-h) usage; exit 0 ;;
  --check|--apply) [[ $# -le 1 ]] || die 'Expected one option.' ;;
  *) usage >&2; exit 2 ;;
esac

[[ $(uname -s) == Linux ]] || die 'This updater requires Linux.'
case $(uname -m) in
  x86_64) arch=amd64 ;;
  aarch64) arch=arm64 ;;
  *) die 'Unsupported CPU architecture.' ;;
esac
for tool in curl python3 sort; do
  command -v "$tool" >/dev/null || die "Missing command: $tool"
done
[[ -x $binary && ! -L $binary ]] || die "Expected a regular executable at $binary"

if [[ $mode == --apply ]]; then
  [[ $EUID -eq 0 ]] || die 'Run --apply as root.'
  for tool in flock systemctl runuser sha256sum tar; do
    command -v "$tool" >/dev/null || die "Missing command: $tool"
  done
  exec 9>/run/lock/sing-box-update.lock
  flock -n 9 || die 'Another sing-box update is running.'
fi

version() {
  "$1" version | awk 'NR == 1 { print $3 }'
}

current=$(version "$binary")
[[ $current =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Expected a stable installed version.'
metadata=$(curl --fail --silent --show-error --proto '=https' --connect-timeout 10 --max-time 30 --retry 2 "$api" |
  python3 -c '
import json, re, sys
release = json.load(sys.stdin)
tag = release["tag_name"]
if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag) or release["prerelease"] or release["draft"]:
    sys.exit("Expected an official stable release.")
name = f"sing-box-{tag[1:]}-linux-{sys.argv[1]}.tar.gz"
asset = next((a for a in release["assets"] if a["name"] == name), {})
digest = asset.get("digest") or ""
if not re.fullmatch(r"sha256:[a-f0-9]{64}", digest):
    sys.exit("No SHA-256 digest for the official archive.")
print(tag[1:], name, digest[7:])
' "$arch")
read -r latest archive digest <<<"$metadata"
printf 'Installed: %s\nLatest stable: %s\n' "$current" "$latest"
if [[ $current == "$latest" ]]; then
  printf 'Already up to date.\n'
  exit 0
fi
if [[ $(printf '%s\n' "$current" "$latest" | sort -V | tail -n 1) == "$current" ]]; then
  printf 'Installed version is newer.\n'
  exit 0
fi
[[ $mode == --apply ]] || exit 0

[[ -f $config ]] || die "Missing configuration: $config"
exec_start=$(systemctl show -p ExecStart --value "$service")
[[ $exec_start == *"path=$binary ;"* && $exec_start == *" -c $config ;"* ]] ||
  die 'The systemd unit does not match the expected binary and configuration paths.'
systemctl is-active --quiet "$service" || die 'The current service must be running before upgrade.'
service_user=$(systemctl show -p User --value "$service")
service_dir=$(systemctl show -p WorkingDirectory --value "$service")

work=''
candidate=''
backup=''
replaced=0
cleanup() {
  local status=$?
  trap - EXIT
  set +e
  if (( replaced )); then
    printf 'Upgrade failed. Restoring %s\n' "$backup" >&2
    if cp -p -- "$backup" "$candidate" && mv -fT -- "$candidate" "$binary" &&
       systemctl restart "$service" && systemctl is-active --quiet "$service"; then
      printf 'Previous version restored.\n' >&2
    else
      printf 'Rollback failed. Check systemctl status %s and backup %s\n' "$service" "$backup" >&2
    fi
    status=1
  fi
  [[ -z $candidate ]] || rm -f -- "$candidate"
  [[ -z $work ]] || rm -rf -- "$work"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
work=$(mktemp -d)
candidate=$(mktemp /usr/local/bin/.sing-box-update.XXXXXXXX)

url="https://github.com/SagerNet/sing-box/releases/download/v$latest/$archive"
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
  --connect-timeout 10 --max-time 180 --retry 2 --output "$work/$archive" "$url"
printf '%s  %s\n' "$digest" "$work/$archive" | sha256sum -c -
tar -xOzf "$work/$archive" "sing-box-$latest-linux-$arch/sing-box" >"$candidate"
chmod 0755 "$candidate"
[[ $(version "$candidate") == "$latest" ]] || die 'Downloaded binary version does not match release.'
(
  cd "${service_dir:-/}"
  runuser -u "${service_user:-root}" -- "$candidate" check -c "$config"
)

backup=$(mktemp "$binary.bak.$current.XXXXXXXX")
cp -p -- "$binary" "$backup"
replaced=1
mv -fT -- "$candidate" "$binary"
systemctl restart "$service"
pid=$(systemctl show -p MainPID --value "$service")
sleep 6
systemctl is-active --quiet "$service"
[[ $pid =~ ^[1-9][0-9]*$ && $(systemctl show -p MainPID --value "$service") == "$pid" ]] ||
  die 'Service process did not remain running after restart.'
[[ $(readlink "/proc/$pid/exe") == "$binary" ]] || die 'Service is not running the updated binary.'
replaced=0
printf 'Updated to %s. Backup: %s\n' "$latest" "$backup"
