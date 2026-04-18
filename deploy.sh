#!/usr/bin/env bash
set -euo pipefail

RG="${RG:-rg-vtap-pls-test}"
LOC="${LOC:-uksouth}"
PREFIX="${PREFIX:-vtappls}"

if [[ -n "${SUB:-}" ]]; then
  az account set --subscription "$SUB"
fi

SSH_KEY_FILE=~/.ssh/id_rsa.pub
[[ -f "$SSH_KEY_FILE" ]] || SSH_KEY_FILE=~/.ssh/id_rsa_vtap_pls.pub
[[ -f "$SSH_KEY_FILE" ]] || { echo "No SSH public key"; exit 1; }
SSH_PUB="$(cat "$SSH_KEY_FILE")"

MY_IP="$(curl -s -4 ifconfig.me)/32"
echo "Using public IP for NSG: $MY_IP"
echo "Using SSH key: $SSH_KEY_FILE"

az group create -n "$RG" -l "$LOC" --tags project=vtap-pls-test >/dev/null

echo "Deploying bicep..."
az deployment group create \
  -g "$RG" \
  --name "vtappls-$(date +%Y%m%d-%H%M%S)" \
  --template-file main.bicep \
  --parameters \
    location="$LOC" \
    prefix="$PREFIX" \
    sshPublicKey="$SSH_PUB" \
    myPublicIp="$MY_IP" \
  -o table

if ! az extension show -n virtual-network-tap >/dev/null 2>&1; then
  echo "Installing virtual-network-tap extension..."
  az extension add -n virtual-network-tap --allow-preview true -y
fi

PE_NIC_ID="$(az network private-endpoint show -g "$RG" -n "${PREFIX}-pe-col" --query 'networkInterfaces[0].id' -o tsv)"
PE_IP="$(az network nic show --ids "$PE_NIC_ID" --query 'ipConfigurations[0].privateIPAddress' -o tsv)"
echo "PE NIC private IP (vTAP destination): $PE_IP"

echo "Creating vTAP resource (destination = PE NIC ipconfig)..."
PE_IPCONFIG_ID="$(az network nic show --ids "$PE_NIC_ID" --query 'ipConfigurations[0].id' -o tsv)"

set +e
az network vnet tap create \
  -g "$RG" -n "${PREFIX}-tap" \
  --destination "$PE_IPCONFIG_ID" \
  --port 4789 2> tap-create.err
TAP_RC=$?
set -e
if [[ $TAP_RC -ne 0 ]]; then
  echo "tap create failed (rc=$TAP_RC):"
  cat tap-create.err
else
  echo "tap create OK"
fi

TAP_ID="$(az network vnet tap show -g "$RG" -n "${PREFIX}-tap" --query id -o tsv 2>/dev/null || true)"
echo "TAP resource id: $TAP_ID"

if [[ -n "$TAP_ID" ]]; then
  echo "Attaching TAP config to source NIC..."
  set +e
  az network nic vtap-config create \
    -g "$RG" \
    --nic-name "${PREFIX}-src-nic" \
    -n mirror-all \
    --vnet-tap "$TAP_ID" 2> tap-attach.err
  ATT_RC=$?
  set -e
  if [[ $ATT_RC -ne 0 ]]; then
    echo "tap attach failed (rc=$ATT_RC):"
    cat tap-attach.err
  else
    echo "tap attach OK"
    echo "Fastpath init: stop+start source VM..."
    az vm deallocate -g "$RG" -n "${PREFIX}-vm-src" -o none
    az vm start      -g "$RG" -n "${PREFIX}-vm-src" -o none
  fi
fi

echo "--- OUTPUTS ---"
az deployment group list -g "$RG" --query '[0].properties.outputs' -o json | tee outputs.json
echo "--- TAP STATE ---"
az network vnet tap show -g "$RG" -n "${PREFIX}-tap" -o json 2>&1 | tee tap-state.json || true
echo "--- TAP CONFIG ---"
az network nic vtap-config list -g "$RG" --nic-name "${PREFIX}-src-nic" -o json 2>&1 | tee tap-config-state.json || true
