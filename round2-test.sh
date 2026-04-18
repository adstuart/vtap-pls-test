#!/usr/bin/env bash
# round2-test.sh — end-to-end test for Idea B2 (proxy VM DNAT forwarding vTAP to PE→PLS→ILB→collector)
set -eo pipefail
RG="${RG:-rg-vtap-pls-test}"
PREFIX="${PREFIX:-vtappls}"
if [[ -n "${SUB:-}" ]]; then
  az account set --subscription "$SUB"
fi

SRC_VM="${PREFIX}-vm-src"
COL_VM="${PREFIX}-vm-col"
PROXY_VM="${PREFIX}-vm-proxy"

SRC_PIP="$(az vm show -g "$RG" -n "$SRC_VM" -d --query publicIps -o tsv)"
echo "Source public IP: $SRC_PIP"

echo "Starting VMs if needed..."
az vm start -g "$RG" -n "$SRC_VM" -o none 2>/dev/null || true
az vm start -g "$RG" -n "$COL_VM" -o none 2>/dev/null || true
az vm start -g "$RG" -n "$PROXY_VM" -o none 2>/dev/null || true

# Launch tcpdump on proxy AND collector in background (run-command waits up to the timeout)
echo "Launching tcpdump on PROXY (eth0, udp 4789)..."
(
  az vm run-command invoke -g "$RG" -n "$PROXY_VM" --command-id RunShellScript \
    --scripts "sudo timeout 40 tcpdump -i eth0 -nn -c 30 -vv -e 'udp port 4789' 2>&1 | head -80 || true" \
    --query 'value[0].message' -o tsv > round2-tcpdump-proxy.out 2>&1 &
) 
PROXY_PID=$!

echo "Launching tcpdump on COLLECTOR (eth0, udp 4789)..."
(
  az vm run-command invoke -g "$RG" -n "$COL_VM" --command-id RunShellScript \
    --scripts "sudo timeout 40 tcpdump -i eth0 -nn -c 30 -vv -e 'udp port 4789' 2>&1 | head -80 || true" \
    --query 'value[0].message' -o tsv > round2-tcpdump-col.out 2>&1 &
)
COL_PID=$!

sleep 15
echo "Generating traffic: curl http://$SRC_PIP/ in a loop..."
for i in $(seq 1 30); do
  curl -s -m 3 "http://$SRC_PIP/" >/dev/null 2>&1 || true
  sleep 0.5
done

wait $PROXY_PID || true
wait $COL_PID || true

echo "=== PROXY tcpdump ==="
cat round2-tcpdump-proxy.out
echo
echo "=== COLLECTOR tcpdump ==="
cat round2-tcpdump-col.out

PROXY_HIT=$(grep -cE '4789|VXLAN' round2-tcpdump-proxy.out || true)
COL_HIT=$(grep -cE '4789|VXLAN' round2-tcpdump-col.out || true)
echo
echo "Proxy hits: $PROXY_HIT  Collector hits: $COL_HIT"
if [[ "$COL_HIT" -gt 0 ]]; then
  echo "VERDICT: ✅ END-TO-END WORKS — VXLAN mirror arrives on collector via proxy → PE → PLS → ILB"
elif [[ "$PROXY_HIT" -gt 0 ]]; then
  echo "VERDICT: ⚠ PARTIAL — vTAP delivers to proxy, but DNAT→PE→PLS→ILB path drops packets"
else
  echo "VERDICT: ❌ NO VXLAN seen on proxy. vTAP not emitting (check fastpath init / restart)"
fi
