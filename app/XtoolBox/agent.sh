#!/bin/bash
# xtool-box guest agent. GPL-3.0.
# The engine starts one Linux program per app launch, so this loop is that program: it runs the
# commands the app's terminal writes into /home/user/.xtool-box/jobs, one at a time.
#   N.cmd   the command (written by the app, then renamed to N.run here)
#   N.in    keyboard input for the running command (the app appends lines)
#   N.out   everything the command prints
#   N.kill  the app asks for Ctrl-C
#   N.rc    exit status, written when the command ends
q=/home/user/.xtool-box/jobs
mkdir -p "$q"
. /etc/profile.d/xtool-box.sh 2>/dev/null
export TERM=dumb NO_COLOR=1
cd /home/user || cd /
[ -s "$q/cwd" ] || echo /home/user > "$q/cwd"

# A FIFO held open read-write never has data, so `read -t` on it waits without starting a
# process each time (every new process is translated by FEX, which costs time).
tick=/tmp/xtool-box-tick
rm -f "$tick"
if mkfifo "$tick" 2>/dev/null && exec 9<>"$tick"; then
    nap() { read -r -t "$1" -u 9 _; true; }
else
    nap() { sleep "$1"; }
fi

echo "agent $$ ready: $(tr '\n' ' ' < /etc/xtool-box/versions)" > "$q/ready"
while :; do
    for job in "$q"/*.cmd; do
        [ -e "$job" ] || continue
        id="${job%.cmd}"
        {
            echo "cd \"\$(cat '$q/cwd' 2>/dev/null)\" 2>/dev/null || cd /home/user"
            cat "$job"
            echo
            echo "__rc=\$?; pwd > '$q/cwd'; exit \$__rc"
        } > "$id.run"
        rm -f "$job"
        : >> "$id.in"
        exec 8< <(exec tail -n +1 -s 0.3 -f "$id.in" 2>/dev/null)
        tailpid=$!
        setsid bash -l "$id.run" <&8 > "$id.out" 2>&1 &
        pid=$!
        exec 8<&-
        kills=0
        while kill -0 "$pid" 2>/dev/null; do
            if [ -e "$id.kill" ]; then
                # Background jobs ignore SIGINT in a script, so Stop sends TERM, then KILL.
                rm -f "$id.kill"
                kills=$((kills + 1))
                sig=TERM; [ "$kills" -gt 1 ] && sig=KILL
                kill -$sig -- "-$pid" 2>/dev/null || kill -$sig "$pid" 2>/dev/null
            fi
            nap 0.3
        done
        wait "$pid"
        rc=$?
        kill "$tailpid" 2>/dev/null
        # Typed input can hold a password (xtool's Apple ID login): never keep it.
        rm -f "$id.in" "$id.run"
        echo "$rc" > "$id.rc"
    done
    [ -e "$q/stop" ] && { rm -f "$q/stop"; exit 0; }
    nap 0.3
done
