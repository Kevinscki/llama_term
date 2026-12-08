
#!/bin/bash

echo "========== SYSTEM =========="
date
cat /etc/os-release
uname -a

echo
echo "========== CPU =========="
lscpu | grep -E 'Architecture|Vendor ID|Model name|CPU family|Model:|Stepping|CPU\(s\)|Flags'

echo
echo "========== INSTALLED KERNELS =========="
dpkg-query -W -f='${Package} ${Version} ${db:Status-Status}\n' 'linux-image*' 2>/dev/null

echo
echo "========== BOOT KERNELS =========="
ls -lh /boot/vmlinuz-* /boot/initrd.img-* 2>/dev/null

echo
echo "========== DKMS =========="
dkms status 2>/dev/null

echo
echo "========== PACKAGE CONFIGURATION =========="
sudo dpkg --audit

echo
echo "========== STORAGE =========="
df -hT
df -i
findmnt /

echo
echo "========== CURRENT BOOT ERRORS =========="
sudo journalctl -b -p err..alert --no-pager -n 100

echo
echo "========== PREVIOUS BOOT KERNEL ERRORS =========="
sudo journalctl -b -1 -k -p err..alert --no-pager -n 100

echo
echo "========== PREVIOUS BOOT KERNEL MESSAGES =========="
sudo journalctl -b -1 -k --no-pager -n 150

echo
echo "========== INITRAMFS FILES =========="
ls -lh /boot/initrd.img-* 2>/dev/null

echo
echo "========== FIREFOX PROFILES =========="
ls -lah ~/.mozilla/firefox/ 2>/dev/null
cat ~/.mozilla/firefox/profiles.ini 2>/dev/null

echo
echo "========== UPDATE HISTORY =========="
sudo tail -100 /var/log/apt/history.log
sudo tail -100 /var/log/dpkg.log
