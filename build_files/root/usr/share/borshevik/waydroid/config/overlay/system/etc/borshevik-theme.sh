#!/system/bin/sh
# Written by borshevik-waydroid: Android's colours follow GNOME's.
# A persistent property is loaded before Android's settings can be written;
# the boot trigger applies it once they can.
[ "$(getprop sys.boot_completed)" = 1 ] || exit 0
set -- $(getprop persist.borshevik.theme)
color="$1" mode="$2"
case "$color" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
    *) exit 0 ;;
esac
want="{\"android.theme.customization.system_palette\":\"$color\",\"android.theme.customization.accent_color\":\"$color\",\"android.theme.customization.color_source\":\"preset\",\"android.theme.customization.theme_style\":\"VIBRANT\"}"
[ "$(settings get secure theme_customization_overlay_packages)" = "$want" ] ||
    settings put secure theme_customization_overlay_packages "$want"
case "$mode" in
    dark) cmd uimode night yes ;;
    light) cmd uimode night no ;;
esac
