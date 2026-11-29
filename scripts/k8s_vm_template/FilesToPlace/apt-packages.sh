#!/usr/bin/env bash

set -a # automatically export all variables
source /etc/k8s.env
set +a # stop automatically exporting

# Set non-interactive mode for apt commands
export DEBIAN_FRONTEND=noninteractive

# Keep the template locale in both the installer environment and /etc/environment.
export LANGUAGE=en_US LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 LC_CTYPE=en_US.UTF-8
(
    set -e
    touch /etc/environment
    tmp=$(mktemp /etc/.environment.XXXXXXXX)
    trap 'rm -f "$tmp"' EXIT
    cp --preserve=all /etc/environment "$tmp"
    awk '
        /^[[:blank:]]*(export[[:blank:]]+)?(LANGUAGE|LANG|LC_ALL|LC_CTYPE)=/ { next }
        { print }
        END {
            print "LANGUAGE=" ENVIRON["LANGUAGE"]
            print "LANG=" ENVIRON["LANG"]
            print "LC_ALL=" ENVIRON["LC_ALL"]
            print "LC_CTYPE=" ENVIRON["LC_CTYPE"]
        }
    ' /etc/environment > "$tmp"
    mv -f "$tmp" /etc/environment
)
if (( $? != 0 )); then exit 1; fi

# install all locales, gpg, bc (essentials for scripts to work)
apt install -y \
  locales-all \
  gpg \
  bc \
  apt-transport-https

locale-gen en_US.UTF-8
dpkg-reconfigure --frontend=noninteractive locales
touch /var/lib/cloud/instance/locale-check.skip

# Preconfigure keyboard settings for both Ubuntu and Debian
echo "keyboard-configuration keyboard-configuration/layout select 'English (US)'" | debconf-set-selections
echo "keyboard-configuration keyboard-configuration/layoutcode string 'us'" | debconf-set-selections
echo "keyboard-configuration keyboard-configuration/model select 'Generic 105-key PC (intl.)'" | debconf-set-selections
echo "keyboard-configuration keyboard-configuration/variant select 'English (US)'" | debconf-set-selections

mkdir -m 755 /etc/apt/keyrings

# add kubernetes apt repository
curl -fsSL "https://pkgs.k8s.io/core:/stable:/v${KUBERNETES_SHORT_VERSION}/deb/Release.key" | gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v${KUBERNETES_SHORT_VERSION}/deb/ /" | tee /etc/apt/sources.list.d/kubernetes.list

# update apt cache
apt-get update
apt upgrade -y

# Install packages from apt
apt install -y \
bash \
curl \
grep \
git \
open-iscsi \
lsscsi \
multipath-tools \
scsitools \
nfs-common \
sg3-utils jq \
apparmor \
apparmor-utils \
iperf \
ca-certificates \
gnupg-agent \
software-properties-common \
ipvsadm \
apache2-utils \
python3-kubernetes \
python3-pip \
conntrack \
unzip \
ceph-common \
cron \
ncdu \
iproute2 \
etcd-client \
kubelet="$KUBERNETES_LONG_VERSION" \
kubeadm="$KUBERNETES_LONG_VERSION" \
kubectl="$KUBERNETES_LONG_VERSION"

# hold back kubernetes packages
apt-mark hold kubelet kubeadm kubectl

### install helm
curl https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-4 | bash

# install containerd, which have different package names on Debian and Ubuntu
distro=$(lsb_release -is)
if [[ "$distro" = *"Debian"* ]]; then

    echo "Installing containerd on Debian..."
    # add docker apt repository
    curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    echo \
      "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian \
      $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | \
      tee /etc/apt/sources.list.d/docker.list > /dev/null
    apt update
    apt install -y containerd.io

    # remove the extra kernel modules script, it's not needed on Debian
    rm -f /root/extra-kernel-modules.sh

elif [[ "$distro" = *"Ubuntu"* ]]; then

    echo "Installing containerd on Ubuntu..."
    # add docker apt repository
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    echo \
      "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu \
      $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}") stable" | \
      tee /etc/apt/sources.list.d/docker.list > /dev/null
    apt update
    apt install -y containerd.io

    echo "Installing most recent kernel & intel gpu packages for Ubuntu..."
    # update this as needed. This works for both 24.04 and 25.04 as of 05/2025
    apt install -y linux-firmware linux-generic-hwe-24.04 intel-opencl-icd intel-gpu-tools

    # ----------------- Disable Runc AppArmor Profile -----------------

    # Define paths for the AppArmor runc profile and the disable directory
    RUNC_PROFILE="/etc/apparmor.d/runc"
    DISABLE_DIR="/etc/apparmor.d/disable"
    DISABLED_PROFILE="$DISABLE_DIR/runc"

    # Check if AppArmor runc profile exists
    if [[ -f "$RUNC_PROFILE" ]]; then
        echo "AppArmor runc profile found at $RUNC_PROFILE"

        # Ensure the disable directory exists
        if [[ ! -d "$DISABLE_DIR" ]]; then
            echo "Creating disable directory at $DISABLE_DIR"
            mkdir -p "$DISABLE_DIR"
        fi

        # Check if runc profile is already disabled
        if [[ ! -L "$DISABLED_PROFILE" ]]; then
            # Create symbolic link to disable the profile
            echo "Disabling AppArmor profile for runc"
            ln -s "$RUNC_PROFILE" "$DISABLED_PROFILE"

            # Reload AppArmor to apply the changes
            echo "Reloading AppArmor profile for runc"
            apparmor_parser -R "$RUNC_PROFILE" || echo "Warning: Failed to reload AppArmor profile"
        else
            echo "AppArmor runc profile is already disabled."
        fi
    else
        echo "AppArmor runc profile does not exist, no action required."
    fi

    # ----------------- Extra kernel modules package -----------------

    echo "Installing extra linux kernel modules to help with recognizing passed through devices..."
    GRUB_DEFAULT_FILE="/etc/default/grub"
    GRUB_CFG_FILE="/boot/grub/grub.cfg"

    # Extract the GRUB_DEFAULT value
    grub_default=$(grep "^GRUB_DEFAULT=" "$GRUB_DEFAULT_FILE" | cut -d'=' -f2 | tr -d '"')

    # Determine which kernel will be booted based on GRUB_DEFAULT setting
    if [[ "$grub_default" == "saved" ]]; then
        # Check the saved entry in grubenv if GRUB_DEFAULT is 'saved'
        saved_entry=$(grep "saved_entry" /boot/grub/grubenv | cut -d'=' -f2)
        if [[ -z "$saved_entry" ]]; then
            echo "No saved entry found. Defaulting to the first menu entry."
            grub_default=0
        else
            grub_default=$saved_entry
        fi
    fi

    # Check if GRUB_DEFAULT is a number or points to the generic "Ubuntu" entry
    if [[ "$grub_default" =~ ^[0-9]+$ || "$grub_default" == "0" || "$grub_default" == "Ubuntu" ]]; then
        # Search for the latest kernel in the submenu entries if the generic "Ubuntu" is selected
        kernel_entry=$(awk -F\' '/menuentry / {menu++} /menuentry .*Linux/ && menu==2 {print $2; exit}' "$GRUB_CFG_FILE")
    else
        # If GRUB_DEFAULT points to a specific menu entry string
        kernel_entry=$(awk -F\' -v title="$grub_default" '$0 ~ title {print $2; exit}' "$GRUB_CFG_FILE")
    fi

    # Extract the kernel version from the menu entry (e.g., "Linux 6.8.0-48-generic")
    kernel_version=$(echo "$kernel_entry" | grep -oP '\b[0-9]+\.[0-9]+\.[0-9]+-[0-9]+-generic\b')

    echo "Kernel version set for the next reboot: $kernel_version"
    package="linux-modules-extra-$kernel_version"
    apt install -y "$package"

    # Add a cron job to keep extra kernel modules up-to-date after every reboot.
    #   This is necessary because apt doesn't keep this package up to date with the kernel
    #   version unless you install linux-generic or some other large meta package.
    (crontab -l 2>/dev/null; echo "@reboot /root/extra-kernel-modules.sh") | crontab -

else
    echo "Unsupported distribution: $distro"
    exit 1
fi

# Create default containerd config
mkdir -p /etc/containerd
containerd config default | tee /etc/containerd/config.toml

# Setup cgroup drivers (will use systemd, not cgroupfs, because its native to Debian/Ubuntu)
sed -i '/SystemdCgroup = false/s/false/true/' /etc/containerd/config.toml

systemctl daemon-reload
systemctl enable containerd
systemctl enable open-iscsi
systemctl enable iscsid
systemctl enable multipathd
systemctl enable qemu-guest-agent

if [[ "$NVIDIA_DRIVER_ENABLED" == "true" ]]; then
  if [[ "$distro" = *"Debian"* ]]; then

    # add contrib, non-free, and non-free-firmware components to sources.list
    sed -i '/^Components:/ s/main/main contrib non-free non-free-firmware/' /etc/apt/sources.list.d/debian.sources

    apt-get update

    # install nvidia kernel modules
    apt install -y \
      "linux-headers-$(uname -r)"

    # install nvidia driver
    apt install -y \
      nvidia-driver \
      firmware-misc-nonfree

  elif [[ "$distro" = *"Ubuntu"* ]]; then

    # install nvidia kernel modules
    apt install -y \
      "linux-modules-nvidia-${NVIDIA_DRIVER_VERSION}-server-generic" \
      "linux-headers-generic" \
      "nvidia-dkms-${NVIDIA_DRIVER_VERSION}-server"

    # install nvidia driver
    apt install -y \
      "nvidia-driver-${NVIDIA_DRIVER_VERSION}-server"

  else
    echo "Unsupported distribution: $distro"
    exit 1
  fi

  # add nvidia-container-toolkit apt repository
  curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg \
    && curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list | \
      sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' | \
      tee /etc/apt/sources.list.d/nvidia-container-toolkit.list

  apt-get update

  # install nvidia toolkit/runtime
  apt install -y \
    nvidia-container-toolkit \
    nvidia-container-runtime
fi

# extraneous package cleanup
apt autoremove -y

# Verify the critical components actually installed. Without this, a failed
# `apt install kubelet=...`/containerd (e.g. an unavailable version or a repo
# hiccup) would go unnoticed and get baked into a "successful" template. Exiting
# non-zero here surfaces the failure to the firstboot wrapper and the host.
missing=()
for pkg in kubelet kubeadm kubectl containerd.io; do
  dpkg -s "$pkg" >/dev/null 2>&1 || missing+=("$pkg (package)")
done
for bin in kubelet kubeadm kubectl containerd helm; do
  command -v "$bin" >/dev/null 2>&1 || missing+=("$bin (binary)")
done
if (( ${#missing[@]} > 0 )); then
  echo "ERROR: firstboot did not install critical components: ${missing[*]}" >&2
  exit 1
fi
