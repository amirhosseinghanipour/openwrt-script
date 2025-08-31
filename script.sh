#!/bin/sh
set -e
RED='\033[0;31m'
GREEN='\033[0;32m'
NC='\033[0m'
log() { echo -e "${GREEN}[INFO]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1" >&2; exit 1; }
[ "$(id -u)" != "0" ] && error "This script must be run as root. Use 'sudo' or log in as root."
echo "Please provide VPS SSH details:"
read -p "VPS IP address: " VPS_IP
read -p "VPS SSH port (e.g., 2222 for non-standard to avoid Iran filtering): " VPS_PORT
read -p "VPS SSH username (e.g., tunneluser): " VPS_USER
[ -z "$VPS_IP" ] || [ -z "$VPS_PORT" ] || [ -z "$VPS_USER" ] && error "VPS IP, port, and username are required."
echo "$VPS_PORT" | grep -qE '^[0-9]+$' || error "SSH port must be a number."
log "Updating package list and installing openssh-client..."
opkg update || error "Failed to update package list."
opkg install openssh-client || error "Failed to install openssh-client."
log "Installing redsocks (optional, press Ctrl+C to skip)..."
opkg install redsocks || log "redsocks installation failed, continuing without it."
[ ! -f "/root/.ssh/id_rsa" ] && { log "Generating SSH key pair..."; ssh-keygen -t rsa -b 4096 -f /root/.ssh/id_rsa -N "" || error "Failed to generate SSH key."; }
log "Copying SSH public key to VPS. Enter the VPS password when prompted."
ssh-copy-id -p "$VPS_PORT" "$VPS_USER@$VPS_IP" || error "Failed to copy SSH key. Ensure VPS is accessible and password is correct."
log "Testing SSH connection to VPS..."
ssh -p "$VPS_PORT" "$VPS_USER@$VPS_IP" -o ConnectTimeout=10 "echo 'SSH test successful'" >/dev/null 2>&1 || error "Failed to connect to VPS. Check IP, port, username, and VPS SSH server."
log "Creating persistent SSH tunnel script..."
cat << EOF > /usr/bin/ssh-tunnel.sh
#!/bin/sh
while true; do
    if ! pgrep -f "ssh -f -N -D" > /dev/null; then
        ssh -f -N -D 0.0.0.0:1080 -p $VPS_PORT $VPS_USER@$VPS_IP
        logger -t ssh-tunnel "SSH tunnel restarted"
    fi
    sleep 60
done
EOF
chmod +x /usr/bin/ssh-tunnel.sh || error "Failed to create SSH tunnel script."
log "Adding SSH tunnel to startup..."
grep -q "ssh-tunnel.sh" /etc/rc.local || sed -i '/exit 0/i /usr/bin/ssh-tunnel.sh &' /etc/rc.local
log "Configuring iptables to redirect Wi-Fi traffic to SOCKS proxy..."
iptables -t nat -A PREROUTING -i br-lan -p tcp -j REDIRECT --to-ports 1080 || error "Failed to set iptables rules."
iptables -t nat -A PREROUTING -i br-lan -d 192.168.0.0/16 -j ACCEPT || error "Failed to exclude local traffic."
log "Saving iptables rules..."
[ ! -f /etc/firewall.user ] && touch /etc/firewall.user
cat << EOF >> /etc/firewall.user
iptables -t nat -A PREROUTING -i br-lan -p tcp -j REDIRECT --to-ports 1080
iptables -t nat -A PREROUTING -i br-lan -d 192.168.0.0/16 -j ACCEPT
EOF
/etc/init.d/firewall restart || error "Failed to restart firewall."
opkg list-installed | grep -q redsocks && {
    log "Configuring redsocks for SOCKS proxy..."
    cat << EOF > /etc/redsocks.conf
base {
    log_debug = on;
    log_info = on;
    redirector = iptables;
}
redsocks {
    local_ip = 0.0.0.0;
    local_port = 1080;
    ip = 127.0.0.1;
    port = 1080;
    type = socks5;
}
EOF
    /etc/init.d/redsocks enable
    /etc/init.d/redsocks start || log "Failed to start redsocks, continuing without it."
}
log "Setting DNS to Google’s public DNS (8.8.8.8)..."
uci set dhcp.@dnsmasq[0].server='8.8.8.8'
uci commit dhcp
/etc/init.d/dnsmasq restart || error "Failed to restart dnsmasq."
log "Starting SSH tunnel..."
/usr/bin/ssh-tunnel.sh &
log "Verifying SSH tunnel..."
sleep 5
pgrep -f "ssh -f -N -D" > /dev/null && log "SSH tunnel is running." || error "SSH tunnel failed to start. Check logs with 'logread'."
log "Setup complete! Wi-Fi traffic should now route through the VPS ($VPS_IP:$VPS_PORT)."
echo "Test by connecting a device to Wi-Fi and visiting https://www.whatismyip.com."
echo "If issues occur, check logs with 'logread' or ensure VPS NAT is configured."
