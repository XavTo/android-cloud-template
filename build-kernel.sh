#!/bin/bash
# Kernel configuration adapted from android-without-kvm (see LICENSE-upstream).
set -euo pipefail

cd /build/linux-6.19.14
make ARCH=x86_64 defconfig >/dev/null
./scripts/config --disable MODULES
for opt in ANDROID ANDROID_BINDER_IPC ANDROID_BINDERFS \
           TMPFS TMPFS_XATTR TMPFS_POSIX_ACL DEVTMPFS DEVTMPFS_MOUNT \
           NAMESPACES PID_NS NET_NS USER_NS UTS_NS IPC_NS \
           CGROUPS CGROUP_SCHED CGROUP_FREEZER CGROUP_CPUACCT CGROUP_DEVICE \
           CGROUP_PIDS MEMCG BLK_CGROUP PSI KEYS \
           EXT4_FS EXT4_FS_SECURITY EXT4_FS_POSIX_ACL BLK_DEV_UBD BLK_DEV_LOOP \
           FUSE_FS OVERLAY_FS SQUASHFS \
           NETFILTER NETFILTER_XTABLES NETFILTER_ADVANCED \
           NETFILTER_NETLINK NETFILTER_NETLINK_LOG NETFILTER_NETLINK_QUEUE \
           NF_CONNTRACK NF_CONNTRACK_MARK NF_CONNTRACK_EVENTS NF_NAT \
           NETFILTER_XT_MARK NETFILTER_XT_CONNMARK \
           NETFILTER_XT_TARGET_CONNMARK NETFILTER_XT_TARGET_MARK \
           NETFILTER_XT_TARGET_MASQUERADE NETFILTER_XT_TARGET_NFLOG \
           NETFILTER_XT_TARGET_NFQUEUE NETFILTER_XT_TARGET_TCPMSS \
           NETFILTER_XT_TARGET_IDLETIMER NETFILTER_XT_TARGET_LOG \
           NETFILTER_XT_TARGET_TPROXY NETFILTER_XT_TARGET_TRACE \
           NETFILTER_XT_MATCH_COMMENT NETFILTER_XT_MATCH_CONNTRACK \
           NETFILTER_XT_MATCH_HASHLIMIT NETFILTER_XT_MATCH_HELPER \
           NETFILTER_XT_MATCH_IPRANGE NETFILTER_XT_MATCH_LENGTH \
           NETFILTER_XT_MATCH_LIMIT NETFILTER_XT_MATCH_MAC \
           NETFILTER_XT_MATCH_MULTIPORT NETFILTER_XT_MATCH_OWNER \
           NETFILTER_XT_MATCH_PKTTYPE NETFILTER_XT_MATCH_POLICY \
           NETFILTER_XT_MATCH_QUOTA NETFILTER_XT_MATCH_SOCKET \
           NETFILTER_XT_MATCH_STATE NETFILTER_XT_MATCH_STATISTIC \
           NETFILTER_XT_MATCH_STRING NETFILTER_XT_MATCH_TIME \
           NETFILTER_XT_MATCH_U32 NETFILTER_XT_MATCH_BPF \
           IP_NF_IPTABLES IP_NF_FILTER IP_NF_MANGLE IP_NF_RAW IP_NF_NAT \
           IP_NF_TARGET_MASQUERADE IP_NF_TARGET_REJECT \
           IP6_NF_IPTABLES IP6_NF_FILTER IP6_NF_MANGLE IP6_NF_RAW \
           IP6_NF_NAT IP6_NF_TARGET_REJECT IP6_NF_TARGET_MASQUERADE \
           INET_DIAG INET_UDP_DIAG INET_RAW_DIAG NETLINK_DIAG \
           PACKET_DIAG UNIX_DIAG XFRM_USER \
           AUDIT SECURITY SECURITY_NETWORK SECURITYFS \
           SECURITY_SELINUX SECURITY_SELINUX_BOOTPARAM \
           HW_RANDOM HW_RANDOM_VIRTIO \
           USERFAULTFD MEMCG_V1 \
           BPF BPF_SYSCALL BPF_JIT CGROUP_BPF BPF_EVENTS DEBUG_INFO \
           DEBUG_INFO_DWARF5 DEBUG_INFO_BTF NET_CLS_BPF NET_ACT_BPF \
           XDP_SOCKETS CGROUP_NET_PRIO CGROUP_NET_CLASSID \
           VIRTIO VIRTIO_PCI VIRTIO_NET VIRTIO_BLK VIRTIO_CONSOLE FW_CFG_SYSFS PCI SMP \
           SERIAL_8250 SERIAL_8250_CONSOLE RTC_CLASS RTC_DRV_CMOS \
           INET IPV6 IP_PNP IP_PNP_DHCP; do
  ./scripts/config --enable "$opt" 2>/dev/null
done
./scripts/config --set-str ANDROID_BINDER_DEVICES "binder,hwbinder,vndbinder"

for pass1 in NETFILTER_XTABLES_LEGACY; do ./scripts/config --enable "$pass1"; done
make ARCH=x86_64 olddefconfig >/dev/null
for pass2 in IP_NF_IPTABLES_LEGACY IP6_NF_IPTABLES_LEGACY; do
  ./scripts/config --enable "$pass2"
done
make ARCH=x86_64 olddefconfig >/dev/null
for pass3 in IP_NF_FILTER IP_NF_MANGLE IP_NF_RAW IP_NF_NAT IP_NF_SECURITY \
             IP_NF_TARGET_MASQUERADE IP_NF_TARGET_REJECT \
             IP6_NF_FILTER IP6_NF_MANGLE IP6_NF_RAW IP6_NF_NAT \
             IP6_NF_SECURITY IP6_NF_TARGET_REJECT IP6_NF_TARGET_MASQUERADE; do
  ./scripts/config --enable "$pass3"
done
./scripts/config --set-str LSM 'selinux,landlock,lockdown,yama,loadpin,safesetid,bpf'
make ARCH=x86_64 olddefconfig >/dev/null

python3 - "$PWD" <<'ANDROID_RNG'
import pathlib, sys
p = pathlib.Path(sys.argv[1]) / 'drivers/char/hw_random/core.c'
s = p.read_text()
old = '\t.nodename\t= "hwrng",'
new = ('\t.nodename\t= "hw_random",\t/* Android opens this, not "hwrng" */\n'
       '\t.mode\t\t= 0666,\t\t/* and devtmpfs defaults to 0600 root:root, which\n'
       '\t\t\t\t\t * prng_seeder reports as Permission denied */')
if '"hw_random",' in s:
    print('fix 3: already applied')
elif old in s:
    p.write_text(s.replace(old, new, 1))
    print('fix 3: hwrng node -> /dev/hw_random')
else:
    print('fix 3: nodename line not found; /dev/hw_random may be missing')
ANDROID_RNG
if ! make -j10 ARCH=x86_64 bzImage >/tmp/kernel-build.log 2>&1; then
    tail -100 /tmp/kernel-build.log >&2
    exit 1
fi
install -Dm755 arch/x86/boot/bzImage /artifacts/linux-android
