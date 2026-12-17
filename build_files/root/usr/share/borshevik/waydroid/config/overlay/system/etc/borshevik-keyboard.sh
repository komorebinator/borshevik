#!/system/bin/sh
# Written by borshevik-waydroid: Waydroid's keyboard types in the layout GNOME
# types in. The input service is there only once Android has booted; the boot
# trigger applies the property then.
[ "$(getprop sys.boot_completed)" = 1 ] || exit 0
name="$(getprop persist.borshevik.keyboard)"
case "$name" in
    ''|*[!a-z_]*) exit 0 ;;
esac
# setCurrentKeyboardLayoutForInputDevice(InputDeviceIdentifier, String), the 18th
# transaction of Android 13's IInputManager, for Waydroid's keyboard (vendor 1,
# product 1, as Waydroid's framework names it).
service call input 18 i32 1 s16 vendor:1,product:1 i32 1 i32 1 \
    s16 "com.android.inputdevices/com.android.inputdevices.InputDeviceReceiver/keyboard_layout_${name}" >/dev/null
