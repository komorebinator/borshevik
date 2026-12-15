#!/system/bin/sh
# Written by borshevik-waydroid: Android speaks the language of the user who starts
# it, persist.borshevik.locale, which Borshevik's waydroid wrapper hands over. Run on
# post-fs-data, it becomes Android's own, persist.sys.locale, before the framework
# reads it, whatever was chosen inside Android since. A language handed while Android
# runs waits for the next boot, which the wrapper brings about at once.
want="$(getprop persist.borshevik.locale)"
case "$want" in
    ''|*[!A-Za-z0-9-]*) exit 0 ;;
esac
[ "$(getprop persist.sys.locale)" = "$want" ] || setprop persist.sys.locale "$want"
