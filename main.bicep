@description('Deployment region')
param location string = 'uksouth'

@description('Prefix for all resources')
param prefix string = 'vtappls'

@description('SSH public key for VMs')
param sshPublicKey string

@description('My public IP /32 for NSG allow rules')
param myPublicIp string

@description('VM size')
param vmSize string = 'Standard_D2s_v3'

@description('Admin username')
param adminUsername string = 'azureuser'

var tags = { project: 'vtap-pls-test' }

var vnetSrcName  = '${prefix}-vnet-src'
var vnetDstName  = '${prefix}-vnet-dst'

resource srcNsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: '${prefix}-src-nsg'
  location: location
  tags: tags
  properties: {
    securityRules: [
      { name: 'allow-ssh',  properties: { priority: 1000, direction: 'Inbound', access: 'Allow', protocol: 'Tcp', sourcePortRange: '*', destinationPortRange: '22', sourceAddressPrefix: myPublicIp, destinationAddressPrefix: '*' } }
      { name: 'allow-http', properties: { priority: 1010, direction: 'Inbound', access: 'Allow', protocol: 'Tcp', sourcePortRange: '*', destinationPortRange: '80', sourceAddressPrefix: 'Internet',  destinationAddressPrefix: '*' } }
    ]
  }
}

resource colNsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: '${prefix}-col-nsg'
  location: location
  tags: tags
  properties: {
    securityRules: [
      { name: 'allow-ssh',   properties: { priority: 1000, direction: 'Inbound', access: 'Allow', protocol: 'Tcp', sourcePortRange: '*', destinationPortRange: '22', sourceAddressPrefix: myPublicIp, destinationAddressPrefix: '*' } }
      { name: 'allow-vxlan', properties: { priority: 1010, direction: 'Inbound', access: 'Allow', protocol: 'Udp', sourcePortRange: '*', destinationPortRange: '4789', sourceAddressPrefix: '*', destinationAddressPrefix: '*' } }
    ]
  }
}

resource vnetSrc 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: vnetSrcName
  location: location
  tags: tags
  properties: {
    addressSpace: { addressPrefixes: [ '10.30.0.0/16' ] }
    subnets: [
      { name: 'snet-src', properties: { addressPrefix: '10.30.1.0/24', networkSecurityGroup: { id: srcNsg.id } } }
      { name: 'snet-ilb', properties: { addressPrefix: '10.30.2.0/24' } }
      { name: 'snet-pe',  properties: { addressPrefix: '10.30.3.0/24', privateEndpointNetworkPolicies: 'Disabled' } }
    ]
  }
}

resource vnetDst 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: vnetDstName
  location: location
  tags: tags
  properties: {
    addressSpace: { addressPrefixes: [ '10.40.0.0/16' ] }
    subnets: [
      { name: 'snet-ilb', properties: { addressPrefix: '10.40.1.0/24' } }
      { name: 'snet-pls', properties: { addressPrefix: '10.40.2.0/24', privateLinkServiceNetworkPolicies: 'Disabled' } }
      { name: 'snet-col', properties: { addressPrefix: '10.40.3.0/24', networkSecurityGroup: { id: colNsg.id } } }
    ]
  }
}

resource srcPip 'Microsoft.Network/publicIPAddresses@2024-05-01' = {
  name: '${prefix}-src-pip'
  location: location
  tags: tags
  sku: { name: 'Standard' }
  properties: { publicIPAllocationMethod: 'Static' }
}

resource colPip 'Microsoft.Network/publicIPAddresses@2024-05-01' = {
  name: '${prefix}-col-pip'
  location: location
  tags: tags
  sku: { name: 'Standard' }
  properties: { publicIPAllocationMethod: 'Static' }
}

resource ilbCol 'Microsoft.Network/loadBalancers@2024-05-01' = {
  name: '${prefix}-ilb-col'
  location: location
  tags: tags
  sku: { name: 'Standard' }
  properties: {
    frontendIPConfigurations: [
      {
        name: 'fe'
        properties: {
          subnet: { id: '${vnetDst.id}/subnets/snet-ilb' }
          privateIPAllocationMethod: 'Dynamic'
        }
      }
    ]
    backendAddressPools: [ { name: 'bepool' } ]
    probes: [
      {
        name: 'probe-ssh'
        properties: { protocol: 'Tcp', port: 22, intervalInSeconds: 5, numberOfProbes: 2 }
      }
    ]
    loadBalancingRules: [
      {
        name: 'rule-vxlan'
        properties: {
          frontendIPConfiguration: { id: resourceId('Microsoft.Network/loadBalancers/frontendIPConfigurations', '${prefix}-ilb-col', 'fe') }
          backendAddressPool:      { id: resourceId('Microsoft.Network/loadBalancers/backendAddressPools',      '${prefix}-ilb-col', 'bepool') }
          probe:                   { id: resourceId('Microsoft.Network/loadBalancers/probes',                  '${prefix}-ilb-col', 'probe-ssh') }
          protocol: 'Udp'
          frontendPort: 4789
          backendPort: 4789
          enableFloatingIP: false
          idleTimeoutInMinutes: 4
        }
      }
    ]
  }
}

resource colNic 'Microsoft.Network/networkInterfaces@2024-05-01' = {
  name: '${prefix}-col-nic'
  location: location
  tags: tags
  dependsOn: [ ilbCol ]
  properties: {
    enableAcceleratedNetworking: true
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          privateIPAllocationMethod: 'Dynamic'
          subnet: { id: '${vnetDst.id}/subnets/snet-col' }
          publicIPAddress: { id: colPip.id }
          loadBalancerBackendAddressPools: [
            { id: resourceId('Microsoft.Network/loadBalancers/backendAddressPools', '${prefix}-ilb-col', 'bepool') }
          ]
        }
      }
    ]
  }
}

resource plsCol 'Microsoft.Network/privateLinkServices@2024-05-01' = {
  name: '${prefix}-pls-col'
  location: location
  tags: tags
  properties: {
    enableProxyProtocol: false
    loadBalancerFrontendIpConfigurations: [
      { id: resourceId('Microsoft.Network/loadBalancers/frontendIPConfigurations', '${prefix}-ilb-col', 'fe') }
    ]
    ipConfigurations: [
      {
        name: 'natip'
        properties: {
          primary: true
          privateIPAllocationMethod: 'Dynamic'
          subnet: { id: '${vnetDst.id}/subnets/snet-pls' }
        }
      }
    ]
    autoApproval: { subscriptions: [ subscription().subscriptionId ] }
    visibility:   { subscriptions: [ subscription().subscriptionId ] }
  }
}

resource pe 'Microsoft.Network/privateEndpoints@2024-05-01' = {
  name: '${prefix}-pe-col'
  location: location
  tags: tags
  properties: {
    subnet: { id: '${vnetSrc.id}/subnets/snet-pe' }
    manualPrivateLinkServiceConnections: []
    privateLinkServiceConnections: [
      {
        name: 'to-pls-col'
        properties: {
          privateLinkServiceId: plsCol.id
        }
      }
    ]
  }
}

resource srcNic 'Microsoft.Network/networkInterfaces@2024-05-01' = {
  name: '${prefix}-src-nic'
  location: location
  tags: tags
  properties: {
    enableAcceleratedNetworking: true
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          privateIPAllocationMethod: 'Dynamic'
          subnet: { id: '${vnetSrc.id}/subnets/snet-src' }
          publicIPAddress: { id: srcPip.id }
        }
      }
    ]
  }
}

var cloudInitSource = '''#cloud-config
package_update: true
packages:
  - nginx
runcmd:
  - echo "<h1>vTAP+PLS source VM</h1><p>Host $(hostname)</p>" > /var/www/html/index.html
  - systemctl enable --now nginx
'''

var cloudInitCollector = '''#cloud-config
package_update: true
packages:
  - tcpdump
  - tshark
  - net-tools
runcmd:
  - sysctl -w net.ipv4.conf.all.rp_filter=0
  - sysctl -w net.ipv4.conf.eth0.rp_filter=0
'''

resource srcVm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: '${prefix}-vm-src'
  location: location
  tags: tags
  properties: {
    hardwareProfile: { vmSize: vmSize }
    osProfile: {
      computerName: '${prefix}-vm-src'
      adminUsername: adminUsername
      customData: base64(cloudInitSource)
      linuxConfiguration: {
        disablePasswordAuthentication: true
        ssh: { publicKeys: [ { path: '/home/${adminUsername}/.ssh/authorized_keys', keyData: sshPublicKey } ] }
      }
    }
    storageProfile: {
      imageReference: { publisher: 'Canonical', offer: '0001-com-ubuntu-server-jammy', sku: '22_04-lts-gen2', version: 'latest' }
      osDisk: { createOption: 'FromImage', managedDisk: { storageAccountType: 'Standard_LRS' } }
    }
    networkProfile: { networkInterfaces: [ { id: srcNic.id } ] }
  }
}

resource colVm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: '${prefix}-vm-col'
  location: location
  tags: tags
  properties: {
    hardwareProfile: { vmSize: vmSize }
    osProfile: {
      computerName: '${prefix}-vm-col'
      adminUsername: adminUsername
      customData: base64(cloudInitCollector)
      linuxConfiguration: {
        disablePasswordAuthentication: true
        ssh: { publicKeys: [ { path: '/home/${adminUsername}/.ssh/authorized_keys', keyData: sshPublicKey } ] }
      }
    }
    storageProfile: {
      imageReference: { publisher: 'Canonical', offer: '0001-com-ubuntu-server-jammy', sku: '22_04-lts-gen2', version: 'latest' }
      osDisk: { createOption: 'FromImage', managedDisk: { storageAccountType: 'Standard_LRS' } }
    }
    networkProfile: { networkInterfaces: [ { id: colNic.id } ] }
  }
}

output srcPublicIp string = srcPip.properties.ipAddress
output colPublicIp string = colPip.properties.ipAddress
output srcNicId string = srcNic.id
output peNicId string = pe.properties.networkInterfaces[0].id
output plsId string = plsCol.id
output ilbFrontendId string = resourceId('Microsoft.Network/loadBalancers/frontendIPConfigurations', '${prefix}-ilb-col', 'fe')
output srcVmName string = srcVm.name
output colVmName string = colVm.name
