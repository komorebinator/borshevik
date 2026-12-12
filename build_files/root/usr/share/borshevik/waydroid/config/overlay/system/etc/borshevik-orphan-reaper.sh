#!/system/bin/sh
# Written by borshevik-waydroid: kills what an app left behind once it died.
cgroups=/sys/fs/cgroup
logcat -b main -s Zygote:I -T 1 -v brief | while read -r line; do
    case "$line" in
        *"Process "*" exited "*) ;;
        *) continue ;;
    esac
    pid=${line#*Process }
    pid=${pid%% *}
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    for group in "$cgroups"/uid_*/pid_"$pid"; do
        [ -f "$group/cgroup.kill" ] || continue
        uid=${group#"$cgroups"/uid_}
        uid=${uid%%/*}
        # Apps only: init's services have cgroups too, and init minds them.
        case "$uid" in ''|*[!0-9]*) continue ;; esac
        [ "$uid" -ge 10000 ] || continue
        procs=$(cat "$group/cgroup.procs" 2>/dev/null)
        [ -n "$procs" ] || continue
        # A process of this pid still in it is alive: not the one that died.
        echo "$procs" | grep -qx "$pid" && continue
        count=$(echo "$procs" | wc -l)
        echo 1 > "$group/cgroup.kill"
        log -p w -t borshevik "app process $pid (uid $uid) died leaving $count process(es) of its own; killed them"
    done
done
