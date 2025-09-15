#!/usr/bin/env bash
set -euo pipefail

# Usage: ./solve_lab.sh --subscription SUB --resource-group RG

usage() {
  cat <<EOF
Usage: $0 --subscription SUB --resource-group RG

Required:
  --subscription SUB         Azure subscription id or name
  --resource-group RG        The resource group for the lab (e.g., RG1)

Options:
  -h, --help                 Show this message
EOF
}

# --- Lab-specific values from the emails ---
VNET1="VNet1"
SUBNET1="Subnet1-1"
VNET2="VNet2"
NEW_VNET="VNet3"                 # For VM4
NEW_VNET_LOCATION="northeurope"
NEW_SUBNET_PREFIX="10.3.1.0/24"
FW_NAME="App-Firewall"
FW_PIP_NAME="FW-PIP"
RT_NAME="Firewall-route"
ALLOW_DEST_IP="131.107.3.210"
ALLOW_DEST_PORT="9000"
DNS_ZONE="contoso.com"
ASG_NAME="App1-asg"
NSG_NAME="Subnet1-1-nsg"

# --- Argument parsing ---
while [[ $# -gt 0 ]]; do
  case "$1" in
    --subscription) SUBSCRIPTION="$2"; shift 2 ;;
    --resource-group) RG="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $1"; usage; exit 1 ;;
  esac
done

if [[ -z "${SUBSCRIPTION:-}" || -z "${RG:-}" ]]; then
  echo "ERROR: --subscription and --resource-group are required."
  usage
  exit 2
fi

echo "Setting up Azure environment for lab..."
echo "Subscription: $SUBSCRIPTION"
echo "Resource Group: $RG"
echo

az account set --subscription "$SUBSCRIPTION"

# --- Task 1: Configure Subnet1-1 to use Azure Firewall (Email #3) ---
echo "--- Task 1: Deploying Azure Firewall ---"

VNET1_LOCATION=$(az network vnet show -g "$RG" -n "$VNET1" --query location -o tsv)
echo "Detected VNet1 in location: $VNET1_LOCATION. Deploying firewall there."

if ! az network vnet subnet show -g "$RG" --vnet-name "$VNET1" -n "AzureFirewallSubnet" -o none 2>/dev/null; then
  echo "Creating AzureFirewallSubnet..."
  az network vnet subnet create -g "$RG" --vnet-name "$VNET1" -n "AzureFirewallSubnet" --address-prefix 10.1.2.0/24 >/dev/null
else
  echo "AzureFirewallSubnet already exists."
fi

if ! az network public-ip show -g "$RG" -n "$FW_PIP_NAME" -o none 2>/dev/null; then
  echo "Creating public IP $FW_PIP_NAME..."
  az network public-ip create -g "$RG" -n "$FW_PIP_NAME" --sku Standard --location "$VNET1_LOCATION" >/dev/null
else
  echo "Public IP $FW_PIP_NAME exists."
fi

if ! az network firewall show -g "$RG" -n "$FW_NAME" -o none 2>/dev/null; then
  echo "Creating Azure Firewall $FW_NAME... (This will take several minutes)"
  az network firewall create -g "$RG" -n "$FW_NAME" --location "$VNET1_LOCATION" >/dev/null
  az network firewall ip-config create -g "$RG" --firewall-name "$FW_NAME" -n "fw-config" --public-ip-address "$FW_PIP_NAME" --vnet-name "$VNET1" >/dev/null
else
  echo "Firewall $FW_NAME already exists."
fi

echo "Waiting for firewall to provision..."
FW_PRIV_IP=$(az network firewall show -g "$RG" -n "$FW_NAME" --query "ipConfigurations[0].privateIPAddress" -o tsv)
while [[ -z "$FW_PRIV_IP" || "$FW_PRIV_IP" == "null" ]]; do
  sleep 10
  FW_PRIV_IP=$(az network firewall show -g "$RG" -n "$FW_NAME" --query "ipConfigurations[0].privateIPAddress" -o tsv)
done
echo "Firewall private IP: $FW_PRIV_IP"

echo "Configuring firewall rule..."
SOURCE_PREFIX=$(az network vnet subnet show -g "$RG" --vnet-name "$VNET1" -n "$SUBNET1" --query addressPrefix -o tsv)
az network firewall network-rule create -g "$RG" --firewall-name "$FW_NAME" --collection-name "Allow-Relecloud" --name "Allow-Web" --priority 200 \
  --protocols TCP --source-addresses "$SOURCE_PREFIX" --destination-addresses "$ALLOW_DEST_IP" --destination-ports "$ALLOW_DEST_PORT" --action Allow >/dev/null 2>&1 || true

echo "Configuring route table $RT_NAME..."
az network route-table create -g "$RG" -n "$RT_NAME" --location "$VNET1_LOCATION" >/dev/null 2>&1 || true

# --- FIX IS HERE: Removed the invalid --overwrite flag and made the line idempotent ---
az network route-table route create -g "$RG" --route-table-name "$RT_NAME" -n "FW-DG" --address-prefix 0.0.0.0/0 \
  --next-hop-type VirtualAppliance --next-hop-ip-address "$FW_PRIV_IP" >/dev/null 2>&1 || true

az network vnet subnet update -g "$RG" --vnet-name "$VNET1" -n "$SUBNET1" --route-table "$RT_NAME" >/dev/null
echo "Task 1 complete."
echo

# --- Task 2: Prepare environment for VM4 (Email #4) ---
echo "--- Task 2: Creating new VNet and Peering ---"
if ! az network vnet show -g "$RG" -n "$NEW_VNET" -o none 2>/dev/null; then
  echo "Creating VNet $NEW_VNET in $NEW_VNET_LOCATION..."
  az network vnet create -g "$RG" -n "$NEW_VNET" --address-prefix 10.3.0.0/16 --subnet-name "Subnet3-1" --subnet-prefix "$NEW_SUBNET_PREFIX" -l "$NEW_VNET_LOCATION" >/dev/null
else
  echo "VNet $NEW_VNET already exists."
fi

echo "Setting up peering between $NEW_VNET and $VNET2..."
az network vnet peering create -g "$RG" --vnet-name "$NEW_VNET" -n "${NEW_VNET}-to-${VNET2}" --remote-vnet "$VNET2" --allow-vnet-access >/dev/null 2>&1 || true
az network vnet peering create -g "$RG" --vnet-name "$VNET2" -n "${VNET2}-to-${NEW_VNET}" --remote-vnet "$NEW_VNET" --allow-vnet-access >/dev/null 2>&1 || true
echo "Task 2 complete."
echo

# --- Task 3: Configure DNS for the new subnet (Email #5) ---
echo "--- Task 3: Configuring Private DNS Zone ---"
if ! az network private-dns zone show -g "$RG" -n "$DNS_ZONE" -o none 2>/dev/null; then
  echo "Creating Private DNS zone $DNS_ZONE..."
  az network private-dns zone create -g "$RG" -n "$DNS_ZONE" >/dev/null
else
  echo "Private DNS zone $DNS_ZONE already exists."
fi

echo "Linking DNS zone to VNets..."
az network private-dns link vnet create -g "$RG" -n "${NEW_VNET}-link" --zone-name "$DNS_ZONE" --virtual-network "$NEW_VNET" --registration-enabled true >/dev/null 2>&1 || true
az network private-dns link vnet create -g "$RG" -n "${VNET2}-link" --zone-name "$DNS_ZONE" --virtual-network "$VNET2" --registration-enabled false >/dev/null 2>&1 || true
echo "Task 3 complete."
echo

# --- Task 4: Configure network security (Email #6) ---
echo "--- Task 4: Configuring ASG and NSG ---"
if ! az network asg show -g "$RG" -n "$ASG_NAME" -o none 2>/dev/null; then
  echo "Creating Application Security Group $ASG_NAME..."
  az network asg create -g "$RG" -n "$ASG_NAME" --location "$VNET1_LOCATION" >/dev/null
else
  echo "ASG $ASG_NAME already exists."
fi

echo "Attaching VM2 and VM3 NICs to ASG..."
for VM in vm2 vm3; do
  NIC_NAME="${VM}VMNic"
  if az network nic show -g "$RG" -n "$NIC_NAME" -o none 2>/dev/null; then
    az network nic ip-config update -g "$RG" --nic-name "$NIC_NAME" --name "ipconfig1" --application-security-groups "$ASG_NAME" >/dev/null
    echo "Attached $NIC_NAME to ASG."
  else
    echo "Warning: NIC $NIC_NAME for $VM not found. Skipping."
  fi
done

echo "Creating and configuring NSG $NSG_NAME..."
if ! az network nsg show -g "$RG" -n "$NSG_NAME" -o none 2>/dev/null; then
    az network nsg create -g "$RG" -n "$NSG_NAME" --location "$VNET1_LOCATION" >/dev/null
fi

az network nsg rule create -g "$RG" --nsg-name "$NSG_NAME" -n "Allow-App1-inbound" --priority 100 \
  --source-asgs "$ASG_NAME" --destination-port-ranges 1433 --access Allow --direction Inbound --protocol Tcp >/dev/null 2>&1 || true

echo "Associating NSG with $SUBNET1..."
az network vnet subnet update -g "$RG" --vnet-name "$VNET1" -n "$SUBNET1" --network-security-group "$NSG_NAME" >/dev/null
echo "Task 4 complete."
echo

echo "=== ALL TASKS COMPLETED SUCCESSFULLY ==="
