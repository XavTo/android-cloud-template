#!/bin/bash
set -euo pipefail

properties=/rootfs/system/build.prop
sed -i -E '/^(ro\.boot\.redroid_gpu_mode|redroid\.gpu\.mode|ro\.hardware\.hwcomposer|service\.adb\.tcp\.port|persist\.adb\.tcp\.port|ro\.adb\.secure|ro\.debuggable)=/d' "$properties"
cat >> "$properties" <<'PROPERTIES'
ro.boot.redroid_gpu_mode=guest
redroid.gpu.mode=guest
ro.hardware.hwcomposer=redroid
ro.adb.secure=1
ro.debuggable=1
PROPERTIES
cat > /rootfs/system/etc/init/railway-android.rc <<'ANDROID_INIT'
on early-init
    exec -- /system/bin/sh /system/etc/railway-display.sh

on early-fs
    wait /dev/block/vdb 20
    mount ext4 /dev/block/vdb /data noatime nosuid nodev
    exec -- /system/bin/sh /system/etc/railway-enroll.sh

on boot
    exec -- /system/bin/ip link set lo up
    setprop service.adb.listen_addrs localabstract:railway-guest-adb
    restart adbd
    exec -- /system/bin/sh /system/etc/railway-port.sh
    start railway_bridge
    start railway_boot_probe

service railway_bridge /system/bin/railway-android-bridge
    user root
    group root system shell
    disabled

service railway_boot_probe /system/bin/sh /system/etc/railway-boot-probe.sh
    user root
    group root system log
    disabled
    oneshot

on property:sys.boot_completed=1
    write /dev/kmsg "Railway Android boot completed"
ANDROID_INIT
cat > /rootfs/system/etc/railway-display.sh <<'ANDROID_DISPLAY'
#!/system/bin/sh
# ReDroid's container init does not import these arguments from the kernel command line.
set -f
for option in $(cat /proc/cmdline); do
    case "$option" in
        androidboot.redroid_width=*|androidboot.redroid_height=*|androidboot.redroid_dpi=*)
            name=${option%%=*}
            name=ro.boot.${name#androidboot.}
            value=${option#*=}
            case "$value" in ''|*[!0-9]*) continue ;; esac
            if [ -z "$(getprop "$name")" ]; then
                setprop "$name" "$value"
            fi
            if [ "$name" = ro.boot.redroid_dpi ] && [ -z "$(getprop ro.sf.lcd_density)" ]; then
                setprop ro.sf.lcd_density "$value"
            fi
            ;;
    esac
done
printf 'Railway Android display properties: %sx%s at %s dpi\n' \
    "$(getprop ro.boot.redroid_width)" "$(getprop ro.boot.redroid_height)" "$(getprop ro.sf.lcd_density)" >/dev/kmsg
ANDROID_DISPLAY
cat > /rootfs/system/etc/railway-enroll.sh <<'ANDROID_ENROLL'
#!/system/bin/sh
if ! grep -q ' /data ext4 ' /proc/mounts; then
    printf 'Railway Android persistent data disk did not mount\n' >/dev/kmsg
    reboot -p
    exit 1
fi
printf 'Railway Android persistent data mounted\n' >/dev/kmsg
for option in $(cat /proc/cmdline); do
    case "$option" in
        railway.adbkey=*)
            printf '%s railway@control\n' "${option#railway.adbkey=}" >/adb_keys
            chown root:root /adb_keys
            chmod 0644 /adb_keys
            restorecon /adb_keys
            printf 'Railway Android control key loaded\n' >/dev/kmsg
            exit 0
            ;;
    esac
done
printf 'Railway Android control key unavailable\n' >/dev/kmsg
exit 1
ANDROID_ENROLL
cat > /rootfs/system/etc/railway-port.sh <<'ANDROID_PORT'
#!/system/bin/sh
for entry in /sys/class/virtio-ports/*; do
    [ -r "$entry/name" ] || continue
    if [ "$(cat "$entry/name")" = railway.android.adb ]; then
        device=$(cat "$entry/dev")
        mknod /dev/railway-adb c "${device%:*}" "${device#*:}"
        chmod 0600 /dev/railway-adb
        printf 'Railway Android virtio control node %s %s\n' "${entry##*/}" "$device" >/dev/kmsg
        exit 0
    fi
done
printf 'Railway Android virtio control port is missing\n' >/dev/kmsg
ls /sys/class/virtio-ports | while read -r entry; do printf 'Railway Android virtio entry %s\n' "$entry" >/dev/kmsg; done
ANDROID_PORT
cat > /rootfs/system/etc/railway-boot-probe.sh <<'ANDROID_PROBE'
#!/system/bin/sh
for attempt in 1 2 3 4; do
    sleep 22
    boot=$(getprop sys.boot_completed)
    if [ "$attempt" = 1 ]; then
        printf 'Railway Android guest ADB socket available=%s\n' "$(grep -q '@railway-guest-adb' /proc/net/unix && printf yes || printf no)" >/dev/kmsg
    fi
    printf 'Railway Android boot state=%s adb=%s zygote=%s display=%s\n' "$boot" "$(getprop init.svc.adbd)" "$(getprop init.svc.zygote)" "$(getprop init.svc.surfaceflinger)" >/dev/kmsg
    [ "$boot" = 1 ] && exit 0
    crash=$(logcat -d -b crash -t 250 | grep -A 18 'FATAL EXCEPTION IN SYSTEM PROCESS' | tail -19)
    if [ -n "$crash" ]; then
        printf '%s\n' "$crash" | while IFS= read -r line; do printf 'Railway Android system boot: %s\n' "$line" >/dev/kmsg; done
        exit 0
    fi
done
ANDROID_PROBE
# The running guest writes Android application data to a separate Railway-backed disk.
mke2fs -q -t ext4 -b 4096 -d /rootfs -F /android.ext4 4G
