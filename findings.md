# Findings — vTAP + Private Link Service combo

**Date:** 2026-04-18
**Region:** uksouth
**Resource group:** `rg-vtap-pls-test`

## Verdict: ❌ DOES NOT WORK

Azure Resource Manager explicitly rejects the configuration at `az network vnet tap create` time. A Private Endpoint NIC cannot be used as the destination of a Virtual Network TAP.

### Scenario R1 — topology

```mermaid
flowchart LR
  classDef vnetA fill:#DEEBF7,stroke:#2E75B6,color:#1F3864;
  classDef vnetB fill:#E2EFDA,stroke:#548235,color:#375623;
  classDef err fill:#F8CBAD,stroke:#C00000,color:#000,font-weight:bold;

  subgraph A["VNet A — vnet-src 10.30.0.0/16"]
    SRC["vm-src<br/>nginx :80<br/>10.30.1.4"]
    PE["pe-col<br/>Private Endpoint NIC<br/>10.30.3.4"]
  end
  subgraph B["VNet B — vnet-dst 10.40.0.0/16 (no peering)"]
    PLS["pls-col<br/>Private Link Service"]
    ILB["ilb-col frontend 10.40.2.4"]
    COL["vm-col tcpdump"]
  end

  ERR["✗ CannotSetPrivateLinkServiceOr<br/>PrivateEndpointNetworkInterface<br/>AsDestinationOfVirtualNetworkTap"]:::err

  SRC -. "vTAP mirror VXLAN UDP/4789" .-> PE
  SRC -. fail .-> ERR
  PE --> PLS --> ILB --> COL

  linkStyle 0 stroke:#C00000,stroke-width:2px,stroke-dasharray:6 4;
  linkStyle 1 stroke:#C00000,stroke-width:2px,stroke-dasharray:2 2;
  linkStyle 2 stroke:#7F7F7F,stroke-width:1px,stroke-dasharray:4 4;
  linkStyle 3 stroke:#7F7F7F,stroke-width:1px,stroke-dasharray:4 4;
  linkStyle 4 stroke:#7F7F7F,stroke-width:1px,stroke-dasharray:4 4;

  class SRC,PE vnetA;
  class PLS,ILB,COL vnetB;
```

## Hard evidence

Deployment succeeded: VNets, both VMs, the ILB, PLS, and the PE were all created. The vTAP resource itself is the step that fails.

Command:

```
az network vnet tap create -g rg-vtap-pls-test -n vtappls-tap \
  --destination <PE NIC ipconfig id> --port 4789
```

Error:

```
(CannotSetPrivateLinkServiceOrPrivateEndpointNetworkInterfaceAsDestinationOfVirtualNetworkTap)
Network interface .../networkInterfaces/vtappls-pe-col.nic.44871850-2510-4f22-b0e6-01dc44e2bcac
is Private Link Service network interface or Private Endpoint network interface.
Cannot set Private Link Service or Private Endpoint network interface as destination
of Virtual Network Tap.
```

Error code: `CannotSetPrivateLinkServiceOrPrivateEndpointNetworkInterfaceAsDestinationOfVirtualNetworkTap`

Because the vTAP resource was never created, no TAP configuration was attached to the source NIC, and no VXLAN packets were generated. The VXLAN capture step was therefore not meaningful to run (no mirror producer exists).

## Interpretation

- Azure's vTAP data plane requires the destination NIC to be a first-class VM/NIC in the TAP's own region. PE and PLS NICs are specialised networking constructs (they are proxied by the Microsoft networking fabric, not plain Azure NICs), and ARM enforces this at create time.
- The alternate topology (vTAP → ILB frontend in VNet A, PLS exposing it, PE in VNet B) was not tested in code because it does not match the PLS data-plane model: PLS is caller-initiated; it has no mechanism to push unsolicited VXLAN datagrams from an ILB frontend out through a consumer-side PE. There is no "session" for PLS to forward.
- The **only supported way** to get vTAP mirror traffic into a second isolated VNet is through a native VNet-to-VNet path: VNet peering, VNet-to-VNet VPN, or ExpressRoute — i.e. a routed L3 path on which the destination NIC's private IP is directly reachable from the source NIC's VNet.

## What was actually created (left in place, VMs deallocated)

| Resource | Name |
|---|---|
| VNet A (source) | `vtappls-vnet-src` 10.30.0.0/16 |
| VNet B (dest, no peering) | `vtappls-vnet-dst` 10.40.0.0/16 |
| Source VM (nginx) | `vtappls-vm-src` |
| Collector VM (tcpdump) | `vtappls-vm-col` |
| Internal LB | `vtappls-ilb-col` (UDP 4789 rule) |
| Private Link Service | `vtappls-pls-col` |
| Private Endpoint in VNet A | `vtappls-pe-col` (private IP 10.30.3.4) |
| vTAP resource | **not created — ARM rejected** |
| TAP NIC config | **not attached** |

## Recommendation

Do not pursue vTAP + Private Link Service as a cross-VNet mirror bridge. If cross-VNet packet mirroring is required:

1. Use VNet peering between source and collector VNets (simplest), **or**
2. Use Packet Capture / Network Watcher (blob-based, not live stream), **or**
3. Use Azure Monitor agent / AMA-based flow logging, **or**
4. Wait for a future vTAP GA that may relax the same-VNet / non-PE restrictions.

## Cleanup

VMs deallocated to save cost; infra retained for re-testing.

```
az vm deallocate -g rg-vtap-pls-test -n vtappls-vm-src
az vm deallocate -g rg-vtap-pls-test -n vtappls-vm-col
# full teardown:
az group delete -n rg-vtap-pls-test --yes --no-wait
```

---

# Round 2 — Direct Connect and proxy workarounds

**Date:** 2026-04-18
**Goal:** Find any workaround that combines vTAP with PLS/PE to bridge mirror traffic into an isolated (non-peered) VNet.

## Verdict: ✅ ONE WORKAROUND WORKS — proxy VM with iptables DNAT in front of the PE

Captured VXLAN on the remote collector across a PLS boundary, with decoded inner HTTP (`GET /` and `HTTP/1.1 200 OK` from nginx) carried end-to-end. This is the breakthrough over Round 1.

## Research summary (done before deploying)

- **Microsoft Learn — PLS Direct Connect docs:** public preview; ARM-level restriction `Private Endpoint as a destination is not supported`. **Not available in `uksouth`** (regions: NCUS, EUS2, CUS, SCUS, WUSx, SEAsia, AUE, Spain Central). Requires feature flag `Microsoft.Network/AllowPrivateLinkserviceUDR`.
- **Cloudtrooper (blog.cloudtrooper.net):** no posts on vTAP, packet mirror, or PLS-to-vTAP workarounds. Search returned zero hits.
- **erjosito (Jose Moreno) GitHub / dmauser repos:** no vTAP + PLS labs found. Private Link content is mostly about PE forwarding patterns, AKS ingress, and on-prem connectivity — no mirror / TAP scenarios.
- **vTAP public-preview documented restrictions** that matter here: destination must be a VM NIC in the same region, same or peered VNet, and **must not be a PE / PLS NIC** (the ARM error code in Round 1). No documented restriction on **ordinary VM NICs that happen to then forward the packets somewhere else**, which is the seam we exploit.

Ranking of ideas going in (highest likelihood first):
1. **B2 — proxy VM with iptables DNAT** (likely yes): vTAP is happy with a VM NIC; the VM then forwards UDP/4789 to the PE. Bypasses ARM's PE-NIC restriction on the vTAP side and preserves a genuine PE → PLS → ILB data path.
2. **A — PLS Direct Connect** (untestable in uksouth): docs explicitly forbid PE as the destination, which is the side we need; even if we deployed it in Spain Central the provider-side target is just a user-owned IP which would then have to relay — isomorphic to B2 and adds a second region dependency.
3. **B1 — PE NIC as ILB backend** (likely no): Azure blocks modification of a NIC attached to a PE.
4. **C1 — Azure Firewall DNAT** (no): AzFW isn't a plain VM NIC, vTAP destination would not accept it. Not deployed; cost & complexity wasted on a known dead end.
5. **C2 — NAT Gateway** (no): egress-only SNAT, can't be a packet-mirror destination.

## B1 — PE NIC as ILB backend pool member

```mermaid
flowchart LR
  classDef vnetA fill:#DEEBF7,stroke:#2E75B6,color:#1F3864;
  classDef vnetB fill:#E2EFDA,stroke:#548235,color:#375623;
  classDef err fill:#F8CBAD,stroke:#C00000,color:#000,font-weight:bold;

  subgraph A["VNet A — vnet-src 10.30.0.0/16"]
    SRC["vm-src nginx"]
    ILBA["ilb-src frontend<br/>(vTAP dest candidate)"]
    PE["pe-col PE NIC 10.30.3.4<br/>(IMMUTABLE)"]
  end
  subgraph B["VNet B"]
    PLS["pls-col"]
    ILB["ilb-col 10.40.2.4"]
    COL["vm-col"]
  end

  ERR["✗ CannotModifyNicAttachedToPrivateEndpoint"]:::err

  SRC -. "vTAP mirror" .-> ILBA
  ILBA -. "LB rule → backend" .-> PE
  PE -. fail .-> ERR
  PE --> PLS --> ILB --> COL

  linkStyle 0 stroke:#2E75B6,stroke-width:2px;
  linkStyle 1 stroke:#C00000,stroke-width:2px,stroke-dasharray:6 4;
  linkStyle 2 stroke:#C00000,stroke-width:2px,stroke-dasharray:2 2;

  class SRC,ILBA,PE vnetA;
  class PLS,ILB,COL vnetB;
```

Created a throwaway Standard ILB `vtappls-ilb-src` in `vnet-src`, tried to add the PE NIC's ipconfig to its backend pool.

Command:

```
az network nic ip-config address-pool add -g rg-vtap-pls-test \
  --nic-name vtappls-pe-col.nic.<guid> \
  --ip-config-name privateEndpointIpConfig.<guid> \
  --lb-name vtappls-ilb-src --address-pool bepool
```

Error:

```
(CannotModifyNicAttachedToPrivateEndpoint)
Network interface .../networkInterfaces/vtappls-pe-col.nic.<guid>
is linked to a private endpoint .../privateEndpoints/vtappls-pe-col.
It can not be modified by user.
```

**Verdict:** ❌ The PE NIC is immutable. It cannot be enrolled into any ILB backend pool. This kills the "pre-load-balance onto the PE" idea on the source side.

## B2 — proxy VM with iptables DNAT (the breakthrough)

```mermaid
flowchart LR
  classDef vnetA fill:#DEEBF7,stroke:#2E75B6,color:#1F3864;
  classDef vnetB fill:#E2EFDA,stroke:#548235,color:#375623;
  classDef ok fill:#C6EFCE,stroke:#2E7D32,color:#1B5E20,font-weight:bold;

  subgraph A["VNet A — vnet-src 10.30.0.0/16"]
    SRC["vm-src nginx<br/>10.30.1.4"]
    PROXY["vm-proxy 10.30.4.4<br/>ip_forward=1, rp_filter=0<br/>NIC enableIpForwarding=true<br/>iptables DNAT UDP/4789 → 10.30.3.4"]:::ok
    PE["pe-col PE 10.30.3.4"]
  end
  subgraph B["VNet B — vnet-dst 10.40.0.0/16 (no peering)"]
    PLS["pls-col PLS"]
    ILB["ilb-col 10.40.2.4<br/>UDP/4789 rule"]
    COL["vm-col tcpdump<br/>decodes VXLAN → inner HTTP"]
  end

  SRC -- "vTAP VXLAN UDP/4789" --> PROXY
  PROXY -- "DNAT VXLAN UDP/4789" --> PE
  PE -- "PLS tunnel UDP/4789" --> PLS
  PLS -- "ILB backend UDP/4789" --> ILB
  ILB -- "VXLAN UDP/4789" --> COL

  linkStyle 0 stroke:#2E7D32,stroke-width:3px;
  linkStyle 1 stroke:#2E7D32,stroke-width:3px;
  linkStyle 2 stroke:#2E7D32,stroke-width:3px;
  linkStyle 3 stroke:#2E7D32,stroke-width:3px;
  linkStyle 4 stroke:#2E7D32,stroke-width:3px;

  class SRC,PE vnetA;
  class PLS,ILB,COL vnetB;
```

**Topology:** vTAP destination is a vanilla Ubuntu VM `vtappls-vm-proxy` in a new subnet `snet-proxy` (10.30.4.0/24) inside VNet A. The proxy's kernel is configured with `net.ipv4.ip_forward=1`, rp_filter disabled, and:

```
iptables -t nat -A PREROUTING  -p udp --dport 4789 -j DNAT --to-destination 10.30.3.4:4789
iptables -t nat -A POSTROUTING -p udp -d 10.30.3.4 --dport 4789 -j MASQUERADE
```

Azure NIC-level IP forwarding is also enabled on `vtappls-proxy-nic` (`az network nic update --ip-forwarding true`).

**vTAP create:** succeeded on first attempt — destination = `vtappls-proxy-nic` ipconfig1.

```
az network vnet tap create -g rg-vtap-pls-test -n vtappls-tap \
  --destination .../networkInterfaces/vtappls-proxy-nic/ipConfigurations/ipconfig1 \
  --port 4789
```

→ `provisioningState: Succeeded`.

**TAP config attach** to `vtappls-src-nic` also succeeded; source VM was deallocated + started to initialise the TAP fastpath.

**End-to-end proof (tcpdump during a `curl http://<src-pip>/` loop):**

On the proxy VM (`10.30.4.4`, eth0):

```
10.30.1.4.64247 > 10.30.4.4.4789: VXLAN, vni 27   # vTAP emits from source VM to proxy NIC
10.30.4.4.64247 > 10.30.3.4.4789: VXLAN, vni 27   # proxy DNATs to PE private IP 10.30.3.4
```

On the collector VM (`10.40.3.4`, in the isolated VNet B — no peering to VNet A):

```
10.40.2.4.1093 > 10.40.3.4.4789: VXLAN, vni 27    # arriving from PLS NIC 10.40.2.4 via ILB
10.40.2.4.1094 > 10.40.3.4.4789: VXLAN, vni 27
```

The inner payload of those VXLAN packets contains the original HTTP flow from the source VM:

```
GET / HTTP/1.1
Host: <src-public-ip>
User-Agent: curl/8.5.0
...
HTTP/1.1 200 OK
Server: nginx/1.18.0 (Ubuntu)
<h1>vTAP+PLS source VM</h1><p>Host vtappls-vm-src</p>
```

**Verdict:** ✅ **This combination works end to end.** Packet mirroring crosses from VNet A (10.30.0.0/16) into VNet B (10.40.0.0/16) with no VNet peering, VPN, or ExpressRoute between them — only Private Link Service. The proxy VM adds one Linux hop inside VNet A that turns the PE NIC from a vTAP-forbidden destination into a transparent UDP/4789 relay.

### Why this works where Round 1 didn't

Round 1 asked ARM to make the PE NIC itself the vTAP destination. ARM's NRP ownership check rejects that. In Round 2, ARM sees an ordinary VM NIC as the vTAP destination — the fact that that VM happens to iptables-DNAT the packets onward to a PE is invisible to NRP. The PE is merely a UDP consumer at that point, and PLS gladly forwards UDP/4789 because that is a standard Standard-SKU ILB rule on the provider side.

### Caveats / gotchas

- Both `net.ipv4.ip_forward=1` and the **Azure NIC `enableIpForwarding: true`** are required. Missing the Azure-level one silently drops the forwarded packet at the host SDN.
- `rp_filter` disabled on eth0 is required because the DNAT rewrites the destination but the packet arrives on the same interface it's forwarded out of — strict RPF can drop it.
- UDP is stateless, so the MASQUERADE line is really only needed for symmetric return — for pure mirror (no responses expected) DNAT alone would work, but MASQUERADE is harmless and defends against PLS-side source-IP checks.
- Outer source IP on the collector is the **PLS NIC in VNet B (`10.40.2.4`)**, not the original source VM's IP. The inner VXLAN payload preserves the original L2/L3. This is the usual PLS proxy behaviour — consumers of the collector must decapsulate VXLAN to see the original flow.
- PLS Direct Connect would not improve this: its docs explicitly forbid a PE as the destination IP, and you still need a Linux relay on the source side to satisfy the vTAP destination-NIC type.

## B3 — nftables variant

Not deployed. B2 is proven with iptables/nat (Linux kernel `nf_nat` module — same code path as nftables `ip nat`). No reason to expect a different result; nftables would be a rewrite of identical rules.

## A — PLS Direct Connect

```mermaid
flowchart LR
  classDef vnetA fill:#DEEBF7,stroke:#2E75B6,color:#1F3864;
  classDef vnetB fill:#E2EFDA,stroke:#548235,color:#375623;
  classDef err fill:#F8CBAD,stroke:#C00000,color:#000,font-weight:bold;

  subgraph A["VNet A — consumer side (unchanged)"]
    SRC["vm-src"]
    PE["pe-col PE NIC<br/>STILL the blocker"]
  end
  subgraph B["VNet B — provider side"]
    PLSDC["pls-col (Direct Connect)<br/>arbitrary user IP instead of ILB"]
    TGT["user-owned target"]
  end

  ERR["✗ vTAP still can't use PE NIC as dest<br/>(R1 blocker unchanged)"]:::err

  SRC -. "vTAP mirror" .-> PE
  PE -. fail .-> ERR
  PE --> PLSDC --> TGT

  linkStyle 0 stroke:#C00000,stroke-width:2px,stroke-dasharray:6 4;
  linkStyle 1 stroke:#C00000,stroke-width:2px,stroke-dasharray:2 2;

  class SRC,PE vnetA;
  class PLSDC,TGT vnetB;
```

Direct-connect only changes the provider side (bypasses the provider-side ILB). The consumer side is still a PE, which is still blocked as a vTAP destination — so this doesn't help.

Feature flag `Microsoft.Network/AllowPrivateLinkserviceUDR` is available for registration. Not deployed because:

- uksouth is **not in the supported region list**, so we'd have to stand up a parallel lab in e.g. Spain Central. The lab-in-uksouth investment (VNets, VMs, ILB, PLS, PE, vTAP) would not be reusable.
- The docs state: *"Private Endpoint as a destination is not supported"* — i.e. direct-connect is PLS → arbitrary user IP, not PLS → PE. Our problem is the PE side, not the PLS side. Direct connect therefore doesn't change anything about what ARM will accept as a vTAP destination on the source VNet (the real blocker).
- Even if direct-connect were used with the provider-side target being a VM NIC (instead of ILB), we would still need a relay VM on the source side to satisfy vTAP — which is exactly what B2 already does, without needing the preview feature at all.

**Verdict:** ⊘ not applicable to the blocker; B2 supersedes it.

## C — Other platform NICs

| Idea | Status | Reasoning |
|---|---|---|
| Azure Firewall as vTAP destination | ❌ blocked by type | AzFW's data-plane NIC isn't a Microsoft.Network/networkInterfaces resource; vTAP destination schema requires a NIC IP config id. Not deployed. |
| NAT Gateway | ❌ wrong direction | Egress SNAT only; cannot accept vTAP UDP/4789 input. |
| "Router VM on a stick" | = B2 | Same pattern, renamed. |

## Round 2 verdict table

| Approach | ARM supported? | Evidence file | Verdict |
|---|---|---|---|
| Round 1 — vTAP → PE NIC directly | ❌ | `tap-create.err` | Rejected: `CannotSetPrivateLinkServiceOrPrivateEndpointNetworkInterfaceAsDestinationOfVirtualNetworkTap` |
| B1 — PE NIC as ILB backend | ❌ | `round2-b1.err` | Rejected: `CannotModifyNicAttachedToPrivateEndpoint` |
| B2 — proxy VM DNAT relay to PE | ✅ | `round2-evidence-proxy.txt`, `round2-evidence-col.txt` | **Works end-to-end — VXLAN mirror lands on collector in isolated VNet B with inner HTTP intact** |
| A — PLS Direct Connect (uksouth) | n/a | — | Feature not in uksouth; also doesn't solve the vTAP-destination blocker |
| C1 — Azure Firewall as dest | ❌ | — | Not a NIC resource type vTAP accepts |

## Updated recommendation

Cross-VNet packet mirroring via Private Link Service **is feasible in public preview**, provided you accept one lightweight Linux forwarder in the source VNet. This is useful where VNet peering is deliberately forbidden (e.g. multi-tenant SaaS, regulated separation) but a managed private-link path between tenants already exists.

For production, consider:

- HA for the proxy: scale set of 2+ relay VMs behind a **vTAP-supported ILB frontend** (vTAP does accept ILB frontend IPs as destinations) instead of a single VM NIC. That path was not tested in Round 2 but is ARM-legal and gives failover.
- Use `socat`/`nftables`/`ebpf` instead of iptables if throughput is high; iptables/nf_nat works but is a contended kernel path.
- Make sure the ILB on the provider side of the PLS has a UDP/4789 rule with **enable-floating-IP disabled** and **idle-timeout long** — default 4 min worked in this test.

## What was added in Round 2

| Resource | Name |
|---|---|
| New subnet in VNet A | `snet-proxy` 10.30.4.0/24 |
| Proxy NIC (`enableIpForwarding=true`) | `vtappls-proxy-nic` (10.30.4.4) |
| Proxy VM | `vtappls-vm-proxy` (Ubuntu 22.04, Standard_D2s_v3) |
| vTAP resource | `vtappls-tap` → destination = proxy NIC ipconfig |
| TAP config on src NIC | `mirror-all` |
| Throwaway ILB (deleted) | `vtappls-ilb-src` — used for B1 test only |

## Cleanup

VMs deallocated after the test run:

```
az vm deallocate -g rg-vtap-pls-test -n vtappls-vm-src
az vm deallocate -g rg-vtap-pls-test -n vtappls-vm-col
az vm deallocate -g rg-vtap-pls-test -n vtappls-vm-proxy
```
