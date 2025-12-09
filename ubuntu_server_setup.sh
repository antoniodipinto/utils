#!/bin/bash

STATE_FILE="/var/local/server-setup.state"
LOG_FILE="/var/log/server-setup.log"
BLOCKLIST_SCRIPT="/usr/local/bin/update-fail2ban-ipblocklist.sh"
LAST_STEP=8

export DEBIAN_FRONTEND=noninteractive

################################
# Helpers
################################
ensure_root() {
  if [ "$EUID" -ne 0 ]; then
    echo "This script must be run as root."
    exit 1
  fi
}

init_state() {
  mkdir -p /var/local
  if [ ! -f "$STATE_FILE" ]; then
    echo "1" > "$STATE_FILE"
  fi
}

get_current_step() {
  if [ -f "$STATE_FILE" ]; then
    CURRENT_STEP=$(cat "$STATE_FILE" 2>/dev/null || echo "1")
  else
    CURRENT_STEP="1"
  fi
}

set_next_step() {
  local next=$1
  echo "$next" > "$STATE_FILE"
}

run_cmd() {
  echo "  -> $*" >>"$LOG_FILE"
  "$@" >>"$LOG_FILE" 2>&1
  local status=$?
  if [ $status -ne 0 ]; then
    echo "  !! Command failed with exit code $status" >>"$LOG_FILE"
    return $status
  fi
  return 0
}

# Ask with 5s timeout:
# - 's' => skip and mark step as completed
# - 'q' => quit
# - anything else or timeout => run the step
ask_step() {
  local step_num=$1
  local description=$2

  echo "Press 's' to skip, 'q' to quit. Auto-continue in 5 seconds..."
  read -r -t 5 -n 1 ans || ans=""
  echo  # newline
  ans=${ans,,}

  case "$ans" in
    "s")
      echo "Skipping Step $step_num and marking it as completed."
      set_next_step $((step_num + 1))
      return 1   # do not run
      ;;
    "q")
      echo "Quitting. You can resume later with the same script."
      exit 0
      ;;
    *)
      echo "Continuing with Step $step_num..."
      return 0   # run
      ;;
  esac
}

run_step() {
  local step_num=$1
  local description=$2
  local fn=$3

  if [ "$CURRENT_STEP" -gt "$step_num" ]; then
    echo "Skipping Step $step_num: $description (already done)"
    return
  fi

  echo
  echo "==============================="
  echo "Step $step_num: $description"
  echo "==============================="

  if ! ask_step "$step_num" "$description"; then
    # user chose skip; state already advanced
    return
  fi

  echo "Running Step $step_num: $description ..."
  if ! $fn; then
    echo "❌ Step $step_num failed."
    echo "   Check log: $LOG_FILE"
    echo "---- Last 40 log lines ----"
    tail -n 40 "$LOG_FILE" || true
    exit 1
  fi

  set_next_step $((step_num + 1))
  echo "✅ Step $step_num completed."
}

run_initial_blocklist() {
  if [ ! -x "$BLOCKLIST_SCRIPT" ]; then
    echo "Blocklist script $BLOCKLIST_SCRIPT not found or not executable. Skipping initial blocklist apply."
    return 0
  fi

  echo
  echo "Kicking off initial nftables IP blocklist apply in background..."
  echo "Kicking off initial nftables IP blocklist apply in background... $(date)" >>"$LOG_FILE"

  # Run in background so installer doesn't appear stuck
  nohup "$BLOCKLIST_SCRIPT" >>"$LOG_FILE" 2>&1 &
  echo "Initial blocklist script started as background job. Check $LOG_FILE for progress."
}

################################
# Step functions
################################

step_1_update_upgrade() {
  run_cmd apt-get update -y -qq || return 1
  run_cmd apt-get upgrade -y -qq || return 1
  run_cmd apt-get dist-upgrade -y -qq || return 1
}

step_2_unattended_upgrades() {
  run_cmd apt-get install -y -qq unattended-upgrades || return 1
  run_cmd dpkg-reconfigure -f noninteractive unattended-upgrades || return 1

  cat >/etc/apt/apt.conf.d/20auto-upgrades <<EOF
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
}

step_3_base_packages() {
  run_cmd apt-get install -y -qq \
    nginx \
    ca-certificates \
    btop \
    snapd \
    fail2ban \
    ufw \
    git \
    curl \
    nftables || return 1

  run_cmd systemctl enable nftables || return 1
  run_cmd systemctl start nftables || return 1
}

step_4_install_docker() {
  run_cmd apt-get remove -y -qq docker docker-engine docker.io containerd runc || true

  run_cmd apt-get install -y -qq \
    apt-transport-https \
    gnupg \
    lsb-release || return 1

  mkdir -p /etc/apt/keyrings

  run_cmd bash -c 'curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg' || return 1

  CODENAME=$(lsb_release -cs)

  cat >/etc/apt/sources.list.d/docker.list <<EOF
deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
https://download.docker.com/linux/ubuntu ${CODENAME} stable
EOF

  run_cmd apt-get update -y -qq || return 1
  run_cmd apt-get install -y -qq \
    docker-ce \
    docker-ce-cli \
    containerd.io \
    docker-buildx-plugin \
    docker-compose-plugin || return 1

  run_cmd systemctl enable docker || return 1
  run_cmd systemctl start docker || return 1
}

step_5_configure_ufw() {
  run_cmd ufw allow OpenSSH || return 1
  run_cmd ufw allow "Nginx Full" || return 1
  run_cmd ufw --force enable || return 1
}

step_6_configure_fail2ban() {
  cat >/etc/fail2ban/jail.d/nginx.local <<EOF
[nginx-http-auth]
enabled  = true
filter   = nginx-http-auth
logpath  = /var/log/nginx/error.log
maxretry = 3
findtime = 600
bantime  = 3600
EOF

  cat >/etc/fail2ban/jail.d/sshd.local <<EOF
[sshd]
enabled  = true
port     = ssh
logpath  = /var/log/auth.log
maxretry = 5
findtime = 600
bantime  = 3600
EOF

  run_cmd systemctl enable fail2ban || return 1
  run_cmd systemctl restart fail2ban || return 1
}

step_7_blocklist_script_and_cron() {
  cat >"$BLOCKLIST_SCRIPT" <<'EOF'
#!/bin/bash

LOG_FILE="/var/log/server-setup.log"
TMP_FILE=$(mktemp)

# Tuned for ~100k IPs – adjust if needed
CHUNK_SIZE=2000        # how many IPs per nft call
SLEEP_SECONDS=0.1      # pause between chunks

echo "===== Updating nftables IP blocklist: $(date) =====" >>"$LOG_FILE"

# Download IP list
wget -q -O "$TMP_FILE" \
  https://raw.githubusercontent.com/bitwire-it/ipblocklist/refs/heads/main/ip-list.txt

if [ ! -s "$TMP_FILE" ]; then
  echo "IP list is empty or download failed." >>"$LOG_FILE"
  rm -f "$TMP_FILE"
  exit 1
fi

# Ensure table and set exist
# table: inet blockfilter
# set:   blocklist (IPv4 addresses)
nft list table inet blockfilter >/dev/null 2>&1 || nft add table inet blockfilter

nft list set inet blockfilter blocklist >/dev/null 2>&1 || \
  nft add set inet blockfilter blocklist '{ type ipv4_addr; flags interval; }'

# Ensure input chain exists with early hook
# (priority -100 so it runs before other input chains)
nft list chain inet blockfilter input >/dev/null 2>&1 || \
  nft add chain inet blockfilter input '{ type filter hook input priority -100; policy accept; }'

# Ensure a rule to drop IPs in the set exists
if ! nft list chain inet blockfilter input 2>/dev/null | grep -q "ip saddr @blocklist drop"; then
  nft add rule inet blockfilter input ip saddr @blocklist drop
fi

# Flush existing content once
if ! nft flush set inet blockfilter blocklist >>"$LOG_FILE" 2>&1; then
  echo "Failed to flush nftables blocklist set." >>"$LOG_FILE"
  rm -f "$TMP_FILE"
  exit 1
fi

BATCH_FILE=$(mktemp)
: >"$BATCH_FILE"
count=0

# Filter list: no empty lines, no comments
grep -Ev '^\s*($|#)' "$TMP_FILE" | while read -r ip; do
  # Basic IPv4 / IPv4-with-CIDR sanity check
  case "$ip" in
    [0-9]*.[0-9]*.[0-9]*.[0-9]*|[0-9]*.[0-9]*.[0-9]*.[0-9]*/[0-9]*)
      echo "add element inet blockfilter blocklist { $ip }" >>"$BATCH_FILE"
      count=$((count + 1))
      ;;
    *)
      # skip anything else
      continue
      ;;
  esac

  if [ "$count" -ge "$CHUNK_SIZE" ]; then
    # Apply this chunk
    if ! nft -f "$BATCH_FILE" >>"$LOG_FILE" 2>&1; then
      echo "Failed to apply nftables chunk." >>"$LOG_FILE"
      rm -f "$TMP_FILE" "$BATCH_FILE"
      exit 1
    fi
    : >"$BATCH_FILE"
    count=0
    sleep "$SLEEP_SECONDS"
  fi
done

# Apply any remaining commands in the batch
if [ "$count" -gt 0 ]; then
  if ! nft -f "$BATCH_FILE" >>"$LOG_FILE" 2>&1; then
    echo "Failed to apply final nftables chunk." >>"$LOG_FILE"
    rm -f "$TMP_FILE" "$BATCH_FILE"
    exit 1
  fi
fi

rm -f "$TMP_FILE" "$BATCH_FILE"

# Persist rules so they survive reboot
if ! nft list ruleset > /etc/nftables.conf 2>>"$LOG_FILE"; then
  echo "Failed to save nftables ruleset to /etc/nftables.conf" >>"$LOG_FILE"
fi

echo "===== Finished updating nftables IP blocklist: $(date) =====" >>"$LOG_FILE"
EOF

  chmod +x "$BLOCKLIST_SCRIPT"

  cat >/etc/cron.weekly/fail2ban-ipblocklist <<EOF
#!/bin/bash
$BLOCKLIST_SCRIPT
EOF

  chmod +x /etc/cron.weekly/fail2ban-ipblocklist
}

step_8_weekly_system_upgrade() {
  cat >/usr/local/bin/weekly-system-upgrade.sh <<'EOF'
#!/bin/bash
LOG_FILE="/var/log/server-setup.log"

echo "===== Weekly system upgrade: $(date) =====" >>"$LOG_FILE"

apt-get update -qq >>"$LOG_FILE" 2>&1
apt-get upgrade -y -qq >>"$LOG_FILE" 2>&1

echo "===== Weekly system upgrade finished: $(date) =====" >>"$LOG_FILE"
EOF

  chmod +x /usr/local/bin/weekly-system-upgrade.sh

  cat >/etc/cron.weekly/system-upgrade <<EOF
#!/bin/bash
/usr/local/bin/weekly-system-upgrade.sh
EOF

  chmod +x /etc/cron.weekly/system-upgrade
}

################################
# Main
################################

ensure_root

# Setup log file
mkdir -p /var/log
touch "$LOG_FILE"
echo "===== Run at $(date) =====" >>"$LOG_FILE"

# Handle reset
if [ "$1" = "reset" ]; then
  echo "Resetting setup state. Next run will start from step 1."
  rm -f "$STATE_FILE"
  exit 0
fi

init_state
get_current_step

echo "Using state file: $STATE_FILE"
echo "Log file:        $LOG_FILE"
echo "Starting from step: $CURRENT_STEP"

run_step 1 "System update & upgrade"                 step_1_update_upgrade
run_step 2 "Configure unattended upgrades"          step_2_unattended_upgrades
run_step 3 "Install base packages (incl. nftables)" step_3_base_packages
run_step 4 "Install Docker (official repo)"         step_4_install_docker
run_step 5 "Configure UFW firewall"                 step_5_configure_ufw
run_step 6 "Configure Fail2Ban (Nginx + SSH)"       step_6_configure_fail2ban
run_step 7 "nftables IP blocklist script + cron"    step_7_blocklist_script_and_cron
run_step 8 "Weekly apt update/upgrade cron"         step_8_weekly_system_upgrade

echo
echo "All setup steps completed successfully."

# Start initial blocklist in background
run_initial_blocklist

# Cleanup state file after full success
rm -f "$STATE_FILE"
echo "State file $STATE_FILE removed. Setup is complete."

echo "If you want to re-run everything from scratch later, run: $0 reset"
