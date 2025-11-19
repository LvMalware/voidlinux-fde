#!/usr/bin/env bash

# Automated installation of Void Linux with Full Disk Encryption (by LvMalware <root@lva.sh>)
# You should customize this script before running it

set -e -E
trap 'echo [!] An error ocurred. Installation aborted.' ERR

USE_EFI=0                   # set to 1 if you want to use UEFI
ROOT_FS="ext4"              # can be any valid filesystem scheme
HOME_FS="ext4"              # if you have a separate /home partition and want to use a different filesystem
VOL_NAME="voidvm"           # the name for LUKS and LVM volumes
SYS_LANG="en_US"            # system language
HOSTNAME="void"             # system hostname
ROOT_SIZE="10G"             # the size of the root partition (unset if you want to use a single partition for /home and /)
SWAP_SIZE="8G"              # size of the SWAP partition (unset if you don't want to use SWAP)
INSTALL_DISK="/dev/sda"     # installation disk, change before installation
LUKS_PASSWORD=""            # LUKS password (will be prompted if unset)
ROOT_PASSWORD="voidlinux"   # password for the root user, will be "voidlinux" by default

EFI_PART=""
SYS_PART=""

partition_disk() {
    if [ -z "$INSTALL_DISK" ]; then
        echo "You need to inform the disk where you want to install. Please double check the disk before hitting ENTER"
        read -p "Installation disk: " INSTALL_DISK
    fi

    echo "[+] Creating partitions..."

    scheme_file="$(mktemp)"

    echo "label: gpt" >> $scheme_file
    echo "device: $INSTALL_DISK" >> $scheme_file
    echo "unit: sectors" >> $scheme_file
    echo "sector-size: 512" >> $scheme_file
    echo >> $scheme_file

    # BIOS Boot partition (sometimes needed to boot from a GPT label)
    echo "size=1MiB, type=21686148-6449-6E6F-744E-656564454649" >> $scheme_file

    if [ $USE_EFI -eq 1 ]; then
        echo "size=512MiB, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B" >> $scheme_file
    fi

    echo "type=0FC63DAF-8483-4772-8E79-3D69D8477DE4 bootable" >> $scheme_file

    wipefs -a -f "$INSTALL_DISK" >/dev/null 2>&1
    sfdisk "$INSTALL_DISK" < $scheme_file >/dev/null 2>&1

    echo "[+] Finished disk partitioning"
}

format_partitions() {

    echo "[+] Creating and mounting filesystems..."

    EFI_PART=$(fdisk -l -x "$INSTALL_DISK" | grep 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B' | cut -d ' ' -f 1)
    SYS_PART=$(fdisk -l -x "$INSTALL_DISK" | grep '0FC63DAF-8483-4772-8E79-3D69D8477DE4' | cut -d ' ' -f 1)

    if [ -z "$LUKS_PASSWORD" ]; then
        echo "You need to set a password for the LUKS encryption. Double check the password before hitting ENTER"
        read -p "LUKS password: " LUKS_PASSWORD
    fi

    # We need to force PBKDF2 so GRUB can unlock the disk on boot
    echo -n "$LUKS_PASSWORD" | cryptsetup luksFormat --pbkdf pbkdf2 --key-file - "$SYS_PART" >/dev/null 2>&1
    echo -n "$LUKS_PASSWORD" | cryptsetup luksOpen --key-file - "$SYS_PART" "$VOL_NAME" >/dev/null 2>&1

    vgcreate "$VOL_NAME" "/dev/mapper/$VOL_NAME" >/dev/null 2>&1

    if [ -n "$SWAP_SIZE" ]; then
        lvcreate -L "$SWAP_SIZE" --name swap "$VOL_NAME" >/dev/null 2>&1
        mkswap "/dev/$VOL_NAME/swap" >/dev/null 2>&1
        swapon "/dev/$VOL_NAME/swap" >/dev/null 2>&1
    fi

    if [ -n "$ROOT_SIZE" ]; then
        lvcreate -L "$ROOT_SIZE" --name root "$VOL_NAME" >/dev/null 2>&1
        lvcreate -l 100%FREE --name home "$VOL_NAME" >/dev/null 2>&1
        mkfs -t "$ROOT_FS" -L root "/dev/$VOL_NAME/root" >/dev/null 2>&1
        mkfs -t "$HOME_FS" -L home "/dev/$VOL_NAME/home" >/dev/null 2>&1

        mount "/dev/$VOL_NAME/root" /mnt >/dev/null 2>&1
        mkdir /mnt/home >/dev/null 2>&1
        mount "/dev/$VOL_NAME/home" /mnt/home >/dev/null 2>&1
    else
        lvcreate -l 100%FREE --name root "$VOL_NAME" >/dev/null 2>&1
        mkfs -t "$ROOT_FS" -L root "/dev/$VOL_NAME/root" >/dev/null 2>&1
        mount "/dev/$VOL_NAME/root" /mnt >/dev/null 2>&1
    fi

    if [ -n "$EFI_PART" ]; then
        mkfs.vfat "$EFI_PART" >/dev/null 2>&1
        mkdir -p /mnt/boot/efi >/dev/null 2>&1
        mount $EFI_PART /mnt/boot/efi >/dev/null 2>&1
    fi

    echo "[+] Finished formatting partitions"
}

install_system() {

    echo "[+] Installing base system..."

    mkdir -p /mnt/var/db/xbps/keys
    cp -r /var/db/xbps/keys/* /mnt/var/db/xbps/keys/

    if [ $USE_EFI -eq 1 ]; then
        xbps-install -Sy -R https://repo-default.voidlinux.org/current -r /mnt base-system lvm2 cryptsetup grub-x86_64-efi >/dev/null 2>&1
    else
        xbps-install -Sy -R https://repo-default.voidlinux.org/current -r /mnt base-system lvm2 cryptsetup grub >/dev/null 2>&1
    fi

    # Set up a keyfile to unlock the disk, so we don't need to enter the password twice when booting
    dd bs=1 count=2048 if=/dev/urandom of=/mnt/boot/volume.key status=none
    echo -n "$LUKS_PASSWORD" | cryptsetup luksAddKey --key-file - "$SYS_PART" /mnt/boot/volume.key >/dev/null 2>&1
    echo "$VOL_NAME $SYS_PART /boot/volume.key luks" >> /mnt/etc/crypttab
    echo 'install_items+=" /boot/volume.key /etc/crypttab "' > /mnt/etc/dracut.conf.d/10-crypt.conf

    echo 'GRUB_ENABLE_CRYPTODISK=y' >> /mnt/etc/default/grub
    sed -i -E '/GRUB_CMDLINE_LINUX_DEFAULT/ s/"$/ rd.lvm.vg='"$VOL_NAME"' rd.luks.uuid='$(blkid -o value -s UUID "$SYS_PART")'"/'  /mnt/etc/default/grub

    xgenfstab /mnt > /mnt/etc/fstab

    echo "[+] Configuring system..."

    echo "root:$ROOT_PASSWORD" | chpasswd -c SHA512 -R /mnt

    cat <<EOF | xchroot /mnt bash - >/dev/null 2>&1
chown root:root / ;
chmod 755 / ;
echo "$HOSTNAME" > /etc/hostname ;
echo "LANG=$SYS_LANG.UTF-8" > /etc/locale.conf ;
echo "$SYS_LANG.UTF-8 UTF-8" >> /etc/default/libc-locales ;
xbps-reconfigure -f glibc-locales ;
chmod 000 /boot/volume.key ;
chmod -R g-rwx,o-rwx /boot ;
grub-install "$INSTALL_DISK" ;
xbps-reconfigure -fa ;
EOF
    echo "[+] Installation finished."
    echo "[+] Now boot from $INSTALL_DISK to continue configuring your system."
}

umount_all() {
    umount -R /mnt >/dev/null 2>&1

    if [ -n "$SWAP_SIZE" ]; then
        swapoff "/dev/$VOL_NAME/swap" >/dev/null 2>&1
    fi

    for device in "/dev/mapper/$VOL_NAME-"*; do
        cryptsetup luksClose $(basename "$device") >/dev/null 2>&1
    done
    cryptsetup luksClose "$VOL_NAME" >/dev/null 2>&1
}


if [[ "$(uname -a)" == "Linux void"* ]]; then

    if [ $UID -ne 0 ]; then
        echo "[!] This script must run as root."
        exit
    fi

    partition_disk
    format_partitions
    install_system
    umount_all
else
    echo "[!] This script must run from a (live) Void Linux"
fi
