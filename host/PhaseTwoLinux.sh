#!/bin/bash
set -euo pipefail
action=${1:?action required}
root=$(cd -- "$(dirname -- "$0")" && pwd)
[[ $(id -u) == 0 ]] || { echo "Run using sudo." >&2; exit 1; }
[[ $(hostname -s | tr '[:lower:]' '[:upper:]') == RHEL94-GUEST ]] || { echo "Wrong Linux hostname." >&2; exit 1; }
source /etc/os-release
[[ $ID == rhel && $VERSION_ID == 9.4 ]] || { echo "Expected RHEL 9.4." >&2; exit 1; }
[[ $(getenforce) == Enforcing ]] || { echo "SELinux must remain Enforcing." >&2; exit 1; }
ip -4 address show | grep -q 'inet 192.168.100.14/24 ' || { echo "Wrong RHEL IP." >&2; exit 1; }
ip -4 route show default | grep -q 'via 192.168.100.1 ' || { echo "Wrong RHEL gateway." >&2; exit 1; }
curl --connect-timeout 10 --max-time 30 -sS -o /dev/null https://management.azure.com/
case "$action" in
  Verify) ;;
  VerifyWorkload)
    [[ $(curl --max-time 10 -sS -o /dev/null -w '%{http_code}' http://localhost) == 200 ]]
    for service in nginx hv-http-latency hv-storage-collector; do
      systemctl is-active --quiet "$service" || { echo "Service $service is not active." >&2; exit 1; }
    done
    find /var/log/hv-storage -name 'disk-*.log' -type f -size +0c -mmin -3 | grep -q . ||
      { echo "Fresh Linux disk observer logs are missing." >&2; exit 1; }
    ;;
  Prepare)
    systemctl is-active --quiet firewalld || { echo "firewalld must remain active." >&2; exit 1; }
    rule=(ipv4 filter OUTPUT 0 -d 169.254.169.254/32 -j REJECT)
    if ! firewall-cmd --permanent --direct --query-rule "${rule[@]}"; then
      firewall-cmd --permanent --direct --add-rule "${rule[@]}"
    fi
    firewall-cmd --direct --query-rule "${rule[@]}" || firewall-cmd --direct --add-rule "${rule[@]}"
    if curl --connect-timeout 3 --max-time 3 -sS -o /dev/null -H Metadata:true \
      'http://169.254.169.254/metadata/instance?api-version=2021-02-01'; then
      echo "IMDS remains reachable." >&2; exit 1
    fi
    curl --connect-timeout 10 --max-time 30 -sS -o /dev/null https://management.azure.com/
    ;;
  Arc)
    sub=${2:?}; tenant=${3:?}; group=${4:?}; location=${5:?}; prefix=${6:?}
    if ! command -v python3 >/dev/null; then dnf -y install python3; fi
    if [[ ! -x /opt/azcmagent/bin/azcmagent ]]; then
      installer=$(mktemp)
      trap 'rm -f -- "$installer"' EXIT
      curl --fail --location --proto '=https' --tlsv1.2 https://aka.ms/azcmagent -o "$installer"
      bash "$installer"
    fi
    agent=/opt/azcmagent/bin/azcmagent
    info=$("$agent" show --json)
    existing=$(printf '%s' "$info" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("subscriptionId") or "")')
    if [[ -z $existing ]]; then
      "$agent" check --location "$location"
      "$agent" connect --subscription-id "$sub" --tenant-id "$tenant" --resource-group "$group" \
        --resource-name RHEL94-GUEST --location "$location" --use-device-code \
        --tags "Workload=ArcMonitor,Environment=Lab,managedBy=interactive-deployment,labPrefix=$prefix"
    fi
    "$agent" show --json | python3 -c '
import json,sys
j=json.load(sys.stdin)
expected=dict(zip(("subscriptionId","tenantId","resourceGroup","location"),sys.argv[1:]))
expected.update(status="Connected",resourceName="RHEL94-GUEST")
if any(str(j.get(k,"")).lower()!=v.lower() for k,v in expected.items()):
    sys.exit("Arc identity/status differs; no disconnect or reconnect performed.")
' "$sub" "$tenant" "$group" "$location"
    ;;
  Workload)
    # Registration is deliberately external: use authorized repositories; never collect RH credentials here.
    dnf -y install nginx curl sysstat python3
    systemctl enable --now nginx
    bash "$root/assets/install-rhel-observers.sh"
    install -d -m 0755 /usr/local/libexec /var/log/hv-storage
    install -m 0755 "$root/assets/hv-storage-collector.py" /usr/local/libexec/hv-storage-collector.py
    install -m 0644 "$root/assets/hv-storage-collector.service" /etc/systemd/system/hv-storage-collector.service
    restorecon -RF /usr/local/libexec/hv-storage-collector.py /var/log/hv-storage /etc/systemd/system/hv-storage-collector.service
    systemctl daemon-reload
    systemctl enable --now hv-storage-collector
    [[ $(curl --max-time 10 -sS -o /dev/null -w '%{http_code}' http://localhost) == 200 ]]
    for service in nginx hv-http-latency hv-storage-collector; do
      systemctl is-active --quiet "$service" || { echo "Service $service is not active." >&2; exit 1; }
    done
    ready=false
    for ((i=0;i<30;i++)); do
      if find /var/log/hv-storage -name 'disk-*.log' -type f -size +0c -mmin -3 | grep -q . &&
         [[ -s /var/log/hv-demo/http-latency.json ]]; then ready=true; break; fi
      sleep 5
    done
    [[ $ready == true ]] || { echo "Fresh observer output missing." >&2; exit 1; }
    ;;
  *) echo "Unknown Linux action." >&2; exit 1 ;;
esac
echo "ARCMONITOR_LINUX_OK=$action"
