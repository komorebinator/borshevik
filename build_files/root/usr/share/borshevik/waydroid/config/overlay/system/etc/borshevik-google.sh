#!/system/bin/sh
# Written by borshevik-waydroid: notes once that Android has signed in to Google.
flag=/data/borshevik/google-signed-in
[ -e "$flag" ] && exit 0
# An account is listed as `Account {name=…, type=com.google}`; the bare type
# also appears for Google's account authenticator, which is there signed in or not.
until dumpsys account 2>/dev/null | grep -q 'Account {name=.*, type=com\.google}'; do
    sleep 3600
done
mkdir -p "${flag%/*}"
chmod 0755 "${flag%/*}"
: > "$flag"
chmod 0644 "$flag"
