#!/usr/bin/env bash
# Managed command: AA9skillz-BN/sing-box-updater
set -euo pipefail
umask 077

binary=/usr/local/bin/sing-box
config=/etc/sing-box/config.json
service=sing-box.service
api=https://api.github.com/repos/SagerNet/sing-box/releases/latest

die() { printf '%s\n' "$*" >&2; exit 1; }
usage() {
  printf 'Usage: %s [--install-sb | --menu | --check | --apply | --ports | --set-port {reality|hysteria2} PORT | --add-hop PORTS | --set-hop {PORTS|none}]\n' "${0##*/}"
}

install_sb() (
  [[ $EUID -eq 0 && $(uname -s) == Linux ]] || die 'Run --install-sb as root on Linux.'
  local target=/usr/local/bin/sb candidate
  if [[ -L $target ]] || { [[ -e $target ]] &&
       { [[ ! -f $target ]] || ! grep -Fxq '# Managed command: AA9skillz-BN/sing-box-updater' "$target"; }; }; then
    die "$target is already in use by another program."
  fi
  candidate=$(mktemp /usr/local/bin/.sb-install.XXXXXXXX)
  trap 'rm -f -- "$candidate"' EXIT
  install -m 0755 -- "${BASH_SOURCE[0]}" "$candidate"
  bash -n "$candidate"
  mv -fT -- "$candidate" "$target"
  printf '%s\n' '已安装。输入 sb 打开中文菜单。'
)

show_menu() {
  local choice value
  while true; do
    printf '\n%s\n' 'sing-box 管理菜单' \
      '1. 修改 Reality 主端口（TCP）' \
      '2. 修改 Hysteria2 主端口（UDP）' \
      '3. 添加 Hysteria2 跳跃端口（UDP）' \
      '4. 查看当前端口' \
      '5. 替换或清空 Hysteria2 跳跃端口' \
      '6. 检查内核更新' \
      '7. 升级内核' \
      '0. 退出'
    IFS= read -r -p '请选择 [0–7]：' choice || return 0
    case "$choice" in
      1|2) IFS= read -r -p '请输入新端口 [1–65535]：' value || return 0 ;;
      3) IFS= read -r -p '请输入端口，可用逗号组合，如 6325,30000-35000：' value || return 0 ;;
      5) IFS= read -r -p '请输入完整端口列表，或输入 none 清空：' value || return 0 ;;
      0) return 0 ;;
      4|6|7) ;;
      *) printf '%s\n' '请输入菜单中的数字。'; continue ;;
    esac
    case "$choice" in
      1|2|3|5) [[ -n $value ]] || continue ;;
    esac
    local -a command
    case "$choice" in
      1) command=(--set-port reality "$value") ;;
      2) command=(--set-port hysteria2 "$value") ;;
      3) command=(--add-hop "$value") ;;
      4) command=(--ports) ;;
      5) command=(--set-hop "$value") ;;
      6) command=(--check) ;;
      7) command=(--apply) ;;
    esac
    bash "${BASH_SOURCE[0]}" "${command[@]}" || printf '%s\n' '操作失败，请查看上方错误。' >&2
  done
}

manage_ports() {
  local mode=$1 tool
  shift
  [[ $EUID -eq 0 ]] || die 'Run port management as root.'
  for tool in python3 flock nft systemctl runuser; do
    command -v "$tool" >/dev/null || die "Missing command: $tool"
  done
  exec 9>/run/lock/sing-box-update.lock
  flock -n 9 || die 'Another sing-box operation is running.'
  python3 - "$mode" "$binary" "$config" "$service" "$@" <<'PY'
import ipaddress
import json
import os
import re
import signal
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

mode, binary, config_path, service, *args = sys.argv[1:]
config = Path(config_path)
firewall = Path("/etc/nftables.conf")
labels = {"reality": ("vless", "tcp", "VLESS Reality"),
          "hysteria2": ("hysteria2", "udp", "Hysteria2")}

def run(*command, capture=False):
    return subprocess.run(command, check=True, text=True, capture_output=capture).stdout

def property_value(name):
    return run("systemctl", "show", "-p", name, "--value", service, capture=True).strip()

def port(value):
    if not re.fullmatch(r"[0-9]{1,5}", str(value)) or not 1 <= int(value) <= 65535:
        raise ValueError(f"Invalid port: {value}")
    return int(value)

def port_set(value):
    ports = set()
    for entry in value.split(","):
        bounds = entry.strip().split("-", maxsplit=1)
        low, high = port(bounds[0]), port(bounds[-1])
        if low > high:
            raise ValueError(f"Reversed range: {entry}")
        ports.update(range(low, high + 1))
    return ports

def ranges(ports):
    groups = []
    for value in sorted(ports):
        if groups and groups[-1][1] + 1 == value:
            groups[-1][1] = value
        else:
            groups.append([value, value])
    return [str(low) if low == high else f"{low}-{high}" for low, high in groups]

def staged(path, contents):
    meta = path.stat()
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=f".{path.name}.", delete=False) as file:
        try:
            os.fchown(file.fileno(), meta.st_uid, meta.st_gid)
            os.fchmod(file.fileno(), stat.S_IMODE(meta.st_mode))
            file.write(contents)
        except BaseException:
            Path(file.name).unlink(missing_ok=True)
            raise
    return Path(file.name)

def apply(config_data, firewall_data):
    start = property_value("ExecStart")
    if f"path={binary} ;" not in start or f" -c {config} ;" not in start:
        raise ValueError("Unexpected sing-box systemd unit paths.")
    run("systemctl", "is-active", "--quiet", service)
    runtime = run("nft", "list", "ruleset", capture=True)
    if "hy2-acme-temporary" in runtime:
        raise ValueError("Certificate renewal is active. Try again once it finishes.")

    backup = Path(tempfile.mkdtemp(prefix="sing-box-ports-", dir="/var/backups"))
    originals = {config: config.read_bytes(), firewall: firewall.read_bytes()}
    for path, contents in originals.items():
        (backup / path.name).write_bytes(contents)
    snapshot = backup / "running.nft"
    snapshot.write_text("flush ruleset\n" + runtime)
    print(f"Backup: {backup}", flush=True)
    candidates = {}
    installed = []
    restart_attempted = False
    try:
        for path, content in ((config, config_data), (firewall, firewall_data)):
            if content.encode() != originals[path]:
                candidates[path] = staged(path, content.encode())
        user = property_value("User") or "root"
        cwd = property_value("WorkingDirectory") or "/"
        subprocess.run(["runuser", "-u", user, "--", binary, "check", "-c",
                        str(candidates.get(config, config))], cwd=cwd, check=True)
        run("nft", "-c", "-f", str(candidates.get(firewall, firewall)))
        for path, candidate in candidates.items():
            installed.append(path)
            os.replace(candidate, path)
        run("nft", "-f", str(firewall))
        if config_data.encode() != originals[config]:
            restart_attempted = True
            run("systemctl", "restart", service)
            pid = property_value("MainPID")
            time.sleep(6)
            run("systemctl", "is-active", "--quiet", service)
            if pid == "0" or not pid or property_value("MainPID") != pid:
                raise ValueError("sing-box did not remain running after restart.")
    except BaseException:
        if installed:
            print("Apply failed. Restoring previous configuration and rules.", file=sys.stderr)
            try:
                for path in installed:
                    os.replace(staged(path, originals[path]), path)
                run("nft", "-f", str(snapshot))
                if restart_attempted:
                    run("systemctl", "restart", service)
            except (OSError, subprocess.CalledProcessError):
                print(f"Automatic rollback failed. Backups: {backup}", file=sys.stderr)
        raise
    finally:
        for candidate in candidates.values():
            candidate.unlink(missing_ok=True)

def main():
    settings = json.loads(config.read_bytes())
    raw_rules = firewall.read_text()
    if not re.search(r"(?m)^flush ruleset\s*$", raw_rules):
        raise ValueError("Expected the relay's persistent nftables configuration.")
    # The original relay rules are identified by their comments and exact match shape.
    inbounds, rule_matches = {}, {}
    for name, (kind, protocol, label) in labels.items():
        matches = [entry for entry in settings["inbounds"] if entry["type"] == kind
                   and (name != "reality" or entry.get("tls", {}).get("reality", {}).get("enabled"))]
        if len(matches) != 1:
            raise ValueError(f"Expected exactly one {name} inbound on the relay.")
        inbound = inbounds[name] = matches[0]
        address = str(ipaddress.IPv4Address(inbound["listen"]))
        pattern = (r'^\s*iifname "([a-zA-Z0-9_.-]+)" ip daddr ' + re.escape(address)
                   + rf' {protocol} dport ([0-9]+) counter(?: packets [0-9]+ bytes [0-9]+)? accept comment "{label}"[ \t]*$')
        rules = list(re.finditer(pattern, raw_rules, re.M))
        if len(rules) != 1 or int(rules[0][2]) != port(inbound["listen_port"]):
            raise ValueError(f"Expected one matching {label} rule in {firewall}.")
        rule_matches[name] = rules[0]

    hy2 = inbounds["hysteria2"]
    interface = rule_matches["hysteria2"][1]
    address = hy2["listen"]
    original_port = hy2["listen_port"]
    hop_pattern = r"(?m)^table inet hy2_hopping[ \t]*\{\n[\s\S]*?^\}[ \t]*\n?"
    tables = list(re.finditer(hop_pattern, raw_rules))
    if len(tables) > 1 or raw_rules.count("table inet hy2_hopping") != len(tables):
        raise ValueError("Unexpected hy2_hopping table layout.")
    ports = set()
    if tables:
        old = tables[0][0]
        body = (r'table inet hy2_hopping\s*\{\s*chain prerouting\s*\{\s*'
                r'type nat hook prerouting priority (?:dstnat|-100);\s*policy accept;\s*'
                + rf'iifname "{re.escape(interface)}" ip daddr {re.escape(address)} udp dport '
                + r'(\{[\d, \t-]+\}|[\d-]+) counter(?: packets [0-9]+ bytes [0-9]+)?'
                + rf' redirect to\s*:{original_port};?\s*\}}\s*\}}\s*')
        match = re.fullmatch(body, old)
        if not match:
            raise ValueError("Expected one standard redirect in the existing hy2_hopping table.")
        ports = port_set(match[1].strip("{} "))

    old_ports = set(ports)
    new_rules = raw_rules
    config_changed = False
    if mode == "--set-port":
        name, value = args
        new_port = port(value)
        match = rule_matches[name]
        if new_port != inbounds[name]["listen_port"]:
            # Match the protocol separately. TCP and UDP can use the same port.
            for other in settings["inbounds"]:
                if other is not inbounds[name] and other.get("listen_port") == new_port:
                    if other is not inbounds["reality" if name == "hysteria2" else "hysteria2"]:
                        raise ValueError(f"Port {new_port} is already used by another inbound.")
            new_rules = new_rules[:match.start(2)] + str(new_port) + new_rules[match.end(2):]
            inbounds[name]["listen_port"] = new_port
            config_changed = True
    elif mode == "--add-hop":
        ports |= port_set(args[0])
    elif mode == "--set-hop":
        ports = set() if args[0] == "none" else port_set(args[0])

    main_port = hy2["listen_port"]
    ports.discard(main_port)
    hop_changed = ports != old_ports or main_port != original_port
    entries = ranges(ports)
    if mode != "--ports" and (config_changed or hop_changed):
        if hop_changed:
            new_rules = re.sub(hop_pattern, "", new_rules)
            if entries:
                destination = "{ " + ", ".join(entries) + " }"
                new_rules = new_rules.rstrip() + (
                    f'\n\ntable inet hy2_hopping {{\n'
                    f'  chain prerouting {{\n'
                    f'    type nat hook prerouting priority dstnat; policy accept;\n'
                    f'    iifname "{interface}" ip daddr {address} udp dport {destination} counter redirect to :{main_port}\n'
                    f'  }}\n}}\n')
        config_data = json.dumps(settings, indent=2, ensure_ascii=False) + "\n" if config_changed else config.read_text()
        apply(config_data, new_rules)
    print(f'Reality TCP: {inbounds["reality"]["listen_port"]}')
    print(f"Hysteria2 UDP: {main_port}")
    print("Hysteria2 additional UDP ports: " + (",".join(entries) or "none"))
    if entries:
        print("v2rayN mport: " + ",".join([str(main_port), *entries]))

def interrupt(signum, _frame):
    raise SystemExit(128 + signum)

for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    signal.signal(sig, interrupt)
try:
    main()
except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as exc:
    sys.exit(str(exc))
PY
}

mode=${1:---check}
if [[ $# -eq 0 ]] && { [[ ${0##*/} == sb ]] || [[ -t 0 && -t 1 ]]; }; then
  mode=--menu
fi
case "$mode" in
  --help|-h) usage; exit 0 ;;
  --install-sb) [[ $# -eq 1 ]] || die 'Usage: --install-sb'
    install_sb; exit ;;
  --menu) [[ $# -le 1 ]] || die 'Usage: --menu'
    show_menu; exit ;;
  --check|--apply) [[ $# -le 1 ]] || die 'Expected one option.' ;;
  --ports) [[ $# -eq 1 ]] || die 'Usage: --ports'
    manage_ports "$@"; exit ;;
  --set-port) [[ $# -eq 3 && ( $2 == reality || $2 == hysteria2 ) ]] || die 'Usage: --set-port {reality|hysteria2} PORT'
    manage_ports "$@"; exit ;;
  --add-hop|--set-hop) [[ $# -eq 2 ]] || die "Usage: $mode PORTS"
    manage_ports "$@"; exit ;;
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
