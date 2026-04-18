#!/usr/bin/env bash
set -euo pipefail

RG="${RG:-rg-vtap-pls-test}"
PREFIX="${PREFIX:-vtappls}"
if [[ -n "${SUB:-}" ]]; then
  az account set --subscription "$SUB"
fi

SRC_VM="${PREFIX}-vm-src"
COL_VM="${PREFIX}-vm-col"

SRC_PIP="$(az vm show -g "$RG" -n "$SRC_VM" -d --query publicIps -o tsv)"
echo "Source public IP: $SRC_PIP"

echo "Starting VMs if needed..."
az vm start -g "$RG" -n "$SRC_VM" -o none 2>/dev/null || true
az vm start -g "$RG" -n "$COL_VM" -o none 2>/dev/null || true

echo "Launching tcpdump on collector (30s) via run-command..."
(
  az vm run-command invoke -g "$RG" -n "$COL_VM" \
    --command-id RunShellScript \
    --scripts "sudo timeout 30 tcpdump -i eth0 -nn -c 50 'udp port 4789' 2>&1 | head -60 || true; echo EXIT=\$?" \
    --query 'value[0].message' -o tsv > tcpdump.out 2>&1 &
) 
TCPDUMP_PID=$!

sleep 8
echo "Generating traffic: curl http://$SRC_PIP in a loop..."
for i in $(seq 1 20); do
  curl -s -m 3 "http://$SRC_PIP/" >/dev/null 2>&1 || true
  sleep 1
done

wait $TCPDUMP_PID || true
echo "--- tcpdump output ---"
cat tcpdump.out

if grep -qE '4789|VXLAN' tcpdump.out; then
  echo "VERDICT: VXLAN packets observed on collector. vTAP+PLS combo appears to WORK."
else
  echo "VERDICT: NO VXLAN packets observed. vTAP+PLS combo does NOT deliver mirror traffic across VNets via Private Link."
fi
