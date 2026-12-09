#!/usr/bin/env bash

# Runs ComfyUI and the chat page (page.py) in the foreground of Hive's miner screen, so switching flight sheet starts
# and stops them. Nothing here installs a system service: with another flight sheet active, nothing of it is running or
# holds GPU memory. No model is downloaded here: only the page does that, when someone asks for a model on it.

cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
. ./h-common.sh
. ./h-log.sh
. ./h-update.sh

mkdir -p "$CUSTOM_LOG_BASEDIR" "$CH_RUN_DIR"
touch "$LOG_FILE"

# ComfyUI's own port (its editor and API) can ask nobody to log in. On a rig whose page does, it listens only on the
# rig itself, where the page reaches it, so the accounts aren't got round through it; its editor is then not
# reachable from the network. Looked at once for the whole run: the page is told where ComfyUI is when it starts, and
# the two start at different times. When the lock changes while this runs (the rig is given its hive's key, or the
# lock is taken off), follow_lock starts the miner again once the rig is idle.
CH_COMFY_LOCAL=0
ch_locked && CH_COMFY_LOCAL=1
ch_comfy_address() {
    if (( CH_COMFY_LOCAL )); then echo 127.0.0.1; else ch_lan_address; fi
}

# Called on every turn of the loops below. When the lock on the drive is no longer the one this run started with, the
# miner starts again as for an update (restart_miner, h-update.sh), and with it ComfyUI and the page on the address
# that lock wants; not while the rig is busy or may be rented (busy_reason), whose reason is logged once, not every
# turn. After the start the two agree, so it is done once per change of the lock. The page makes a key of
# password.txt and deletes it when it starts, which leaves the rig locked as before; one it can't take leaves it
# unlocked, which is followed the same way.
CH_LOCK_WAITING=""
follow_lock() {
    local locked=0 reason
    ch_locked && locked=1
    if (( locked == CH_COMFY_LOCAL )); then
        CH_LOCK_WAITING=""
        return 0
    fi
    reason=$(busy_reason)
    if [[ -n $reason ]]; then
        if [[ $reason != "$CH_LOCK_WAITING" ]]; then
            log "The lock of the rig's page changed: the miner starts again once it can, waiting because $reason"
            CH_LOCK_WAITING=$reason
        fi
        return 0
    fi
    if (( locked )); then
        notify info "The rig's page asks for a login now: starting again, with ComfyUI's port only on the rig itself"
    else
        notify info "The rig's page no longer asks for a login: starting again, with ComfyUI's port on the LAN"
    fi
    restart_miner
}

# A run started by the update of v1.0 to v1.4 ignores the signals Hive stops a miner with (it was started with them
# ignored, and a shell can't take back what it was given so): Hive then can't stop it, and starts another beside it.
# Started anew here with them as they should be. Python does it: bash and env of an older system can't.
ch_ignored=$(sed -n 's/^SigIgn:[[:space:]]*//p' "/proc/$$/status" 2>/dev/null)
if [[ -z ${CH_SIGNALS_RESET:-} ]] && (( 0x${ch_ignored:-0} & 0x4001 )) && command -v python3 >/dev/null 2>&1; then
    export CH_SIGNALS_RESET=1
    exec python3 -c 'import os, signal
for name in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
    signal.signal(name, signal.SIG_DFL)
os.execvp("bash", ["bash", "./h-run.sh"])'
fi

on_stop() {
    trap '' INT TERM HUP
    log "Stopping"
    rm -f "$CH_RUN_DIR/run.pid"
    bash ./h-stop.sh 2>&1 | tee -a "$LOG_FILE"
    exit 0
}
trap on_stop INT TERM HUP

# A previous run that died without cleaning up
if [[ -f $CH_RUN_DIR/guard.pid ]]; then
    kill "$(< "$CH_RUN_DIR/guard.pid")" 2>/dev/null
    rm -f "$CH_RUN_DIR/guard.pid"
fi
# Another run of this miner still going, with its guard: one Hive could not stop (see above). Killed, as it doesn't
# listen; two of them would each start a ComfyUI and take the other's for a rental. Found by the folder it runs in,
# which after an update is the old one's name; never this run or what started it.
stop_other_runs() {
    local name pid parent=$$ own=" "
    while [[ -n $parent && $parent -gt 1 ]]; do
        own+="$parent "
        parent=$(ps -o ppid= -p "$parent" 2>/dev/null | tr -d ' ')
    done
    for name in h-guard.sh h-run.sh; do
        for pid in $(pgrep -f "$name" 2>/dev/null); do
            [[ $own == *" $pid "* ]] && continue
            [[ $(readlink "/proc/$pid/cwd" 2>/dev/null) == "$CH_DIR"* ]] || continue
            kill -KILL "$pid" 2>/dev/null && log "Another run of this miner was still going ($name, process $pid): stopped"
        done
    done
}
stop_other_runs
bash ./h-stop.sh >> "$LOG_FILE" 2>&1

echo "$$" > "$CH_RUN_DIR/run.pid"
date +%s > "$CH_RUN_DIR/started"
ch_set_state starting
setsid bash ./h-guard.sh "$$" </dev/null >/dev/null 2>&1 &
echo "$!" > "$CH_RUN_DIR/guard.pid"

# Waits until the rig is safe to use instead of exiting: Hive would only start this again
wait_for_blocker() {
    local reported=""
    local blocker
    while true; do
        blocker=$("$@")
        [[ -z $blocker ]] && return 0
        if [[ $blocker != "$reported" ]]; then
            notify warn "$blocker"
            reported=$blocker
        fi
        ch_set_state waiting
        pause 30
    done
}

find_settings_problem() {
    # The models are far too big for the OS drive: without the DOCKER drive, wait rather than fill it
    if [[ $CH_DATA_DIR == "$CH_DEFAULT_DATA_DIR" ]] && ! mountpoint -q "${COMFYUI_HIVE_TEST_ROOT:-}/var/lib/docker" 2>/dev/null; then
        echo "Waiting: no drive is mounted at /var/lib/docker, where the models go. Mount the DOCKER drive, or set data_dir=<folder on a big drive>"
        return
    fi
    [[ -n $(ch_lan_address) ]] || { echo "No private LAN address found: set bind=<address> in the flight sheet"; return; }
    command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L 2>/dev/null | grep -q '^GPU' \
        || echo "No NVIDIA GPU found: this miner only supports NVIDIA"
}

# Never takes a GPU from a rental. A rented container can be idle, so running containers count as well as GPU processes.
find_gpu_user() {
    local apps containers
    apps=$(nvidia-smi --query-compute-apps=pid,process_name --format=csv,noheader 2>/dev/null)
    if [[ -n $apps ]]; then
        echo "Waiting: the GPU is in use by: ${apps//$'\n'/; }"
        return
    fi
    if [[ $CH_ALLOW_DOCKER != 1 ]] && command -v docker >/dev/null 2>&1; then
        containers=$(docker ps --format '{{.Names}}' 2>/dev/null)
        if [[ -n $containers ]]; then
            echo "Waiting: Docker containers are running (possibly a rental): ${containers//$'\n'/, }. If they are safe to share with, set allow_docker=1"
        fi
    fi
}

# Mining limits slow generation and can make it unstable. Hive applies these from the OC profile, not the flight sheet.
check_gpu_tuning() {
    if [[ $CH_RESET_OC == 1 ]]; then
        log "Resetting GPU clock locks and power limits (reset_oc=1)"
        nvidia-smi -rgc >> "$LOG_FILE" 2>&1
        nvidia-smi -rmc >> "$LOG_FILE" 2>&1
        nvidia-smi --query-gpu=index,power.default_limit --format=csv,noheader,nounits 2>/dev/null |
            while IFS=', ' read -r index limit; do
                nvidia-smi -i "$index" -pl "$limit" >> "$LOG_FILE" 2>&1
            done
        return
    fi
    nvidia-smi --query-gpu=index,power.limit,power.default_limit --format=csv,noheader,nounits 2>/dev/null |
        while IFS=', ' read -r index limit default; do
            if [[ ${limit%.*} -lt ${default%.*} ]]; then
                log "GPU $index power is limited to ${limit} W of ${default} W: remove the OC profile or set reset_oc=1"
            fi
        done
}

# Reading the rules back counts: on some Hive kernels iptables adds a chain it can't then read ("is incompatible")
apply_firewall() {
    local command=$1 allow=$2 cidr port
    "$command" -N "$CH_CHAIN" 2>/dev/null
    "$command" -F "$CH_CHAIN" || return 1
    "$command" -A "$CH_CHAIN" -i lo -j ACCEPT || return 1
    for cidr in $allow; do
        "$command" -A "$CH_CHAIN" -s "$cidr" -j ACCEPT || return 1
    done
    "$command" -A "$CH_CHAIN" -j DROP || return 1
    for port in "$CH_PORT" "$CH_PAGE_PORT"; do
        "$command" -I INPUT -p tcp --dport "$port" -j "$CH_CHAIN" || return 1
    done
    "$command" -S "$CH_CHAIN" >/dev/null || return 1
    for port in "$CH_PORT" "$CH_PAGE_PORT"; do
        "$command" -C INPUT -p tcp --dport "$port" -j "$CH_CHAIN" || return 1
    done
}

# A second layer: ComfyUI and the page only listen on the private address anyway, so a default setup still runs without
# working firewall rules. An explicit allow= is a limit that was asked for, so without rules to enforce it nothing starts.
open_firewall() {
    local allow=${CH_ALLOW//,/ }
    if [[ -z $allow ]]; then
        allow=$(ip -o -4 route show scope link 2>/dev/null |
            awk '$3 !~ /^(docker|br-|veth|virbr)/ && $1 ~ /\// {print $1}' | tr '\n' ' ')
    fi

    local command
    if [[ -n ${allow// /} ]]; then
        for command in iptables iptables-legacy; do
            command -v "$command" >/dev/null 2>&1 || continue
            if apply_firewall "$command" "$allow" >> "$LOG_FILE" 2>&1; then
                log "Firewall set with $command: ports $CH_PORT and $CH_PAGE_PORT are open to: $allow"
                return 0
            fi
            log "$command could not set the firewall rules"
            ch_remove_firewall
        done
    fi

    if [[ -n $CH_ALLOW ]]; then
        log "allow=$CH_ALLOW can't be enforced on this rig without working firewall rules"
        return 1
    fi
    notify warn "No working firewall on this rig: anything on the LAN can reach ports $CH_PORT and $CH_PAGE_PORT"
    return 0
}

# The watchdog's low hashrate, minimum power and load checks all mean something else here: an idle GPU is not a failed
# miner. Stopped and disabled for good: nothing here starts or enables it again, not even switching away.
stop_watchdog() {
    if systemctl is-active --quiet "$CH_WATCHDOG"; then
        systemctl stop "$CH_WATCHDOG"
        log "Hive watchdog stopped"
    fi
    if [[ $(systemctl is-enabled "$CH_WATCHDOG" 2>/dev/null) == enabled ]]; then
        systemctl disable "$CH_WATCHDOG"
        log "Hive watchdog disabled"
    fi
}

free_space() {
    df -h --output=avail "$CH_DATA_DIR" 2>/dev/null | tail -n 1 | tr -d ' '
}

# uv installs Python and the packages, all under the data folder: nothing goes into the system
install_uv() {
    mkdir -p "$CH_TOOLS_DIR/bin"
    export UV_CACHE_DIR="$CH_TOOLS_DIR/uv-cache"
    export UV_PYTHON_INSTALL_DIR="$CH_TOOLS_DIR/python"
    [[ -x $CH_UV ]] && return 0
    log "Downloading uv, which installs Python and the packages"
    ( curl -fsSL --retry 3 https://github.com/astral-sh/uv/releases/latest/download/uv-x86_64-unknown-linux-gnu.tar.gz |
        tar -xz --strip-components=1 -C "$CH_TOOLS_DIR/bin" ) &
    wait $!
}

# Python first, on its own: the page runs on it (standard library only) while the rest installs
install_python() {
    install_uv || return 1
    [[ -x $CH_VENV/bin/python ]] && return 0
    log "Installing Python 3.12"
    "$CH_UV" venv --python 3.12 "$CH_VENV" >> "$LOG_FILE" 2>&1 &
    wait $!
}

# ComfyUI at CH_COMFYUI_VERSION, PyTorch from CH_TORCH_INDEX, and ComfyUI's packages. Done again only when one of
# those changes.
install_comfyui() {
    local stamp="$CH_VENV/.installed"
    local wanted="$CH_COMFYUI_VERSION $CH_TORCH_INDEX"
    [[ -f $stamp && $(< "$stamp") == "$wanted" && -f $CH_COMFYUI/main.py ]] && return 0

    ch_set_state installing
    log "Installing ComfyUI $CH_COMFYUI_VERSION, PyTorch ($CH_TORCH_INDEX) and their packages, about 8 GB. Free space: $(free_space)"
    local download="$CH_DATA_DIR/comfyui-download"
    rm -rf "$download"
    mkdir -p "$download"
    ( curl -fsSL --retry 3 "https://github.com/comfyanonymous/ComfyUI/archive/refs/tags/$CH_COMFYUI_VERSION.tar.gz" |
        tar -xz --strip-components=1 -C "$download" ) &
    wait $! || { log "Could not download ComfyUI $CH_COMFYUI_VERSION"; return 1; }
    rm -rf "$CH_COMFYUI"
    mv "$download" "$CH_COMFYUI" || return 1

    "$CH_UV" pip install --python "$CH_VENV/bin/python" \
        --index-url "https://download.pytorch.org/whl/$CH_TORCH_INDEX" torch torchvision torchaudio >> "$LOG_FILE" 2>&1 &
    wait $! || return 1
    "$CH_UV" pip install --python "$CH_VENV/bin/python" -r "$CH_COMFYUI/requirements.txt" >> "$LOG_FILE" 2>&1 &
    wait $! || return 1
    "$CH_VENV/bin/python" -c 'import torch; print("PyTorch", torch.__version__, "CUDA", torch.cuda.is_available())' \
        >> "$LOG_FILE" 2>&1 || { log "PyTorch does not run on this system"; return 1; }
    echo "$wanted" > "$stamp"
}

# The folder of the page program whose catalog says what ComfyUI is set up with: the hub's once it is fetched, else
# this miner's own
catalog_folder() {
    if [[ -n $CH_HUB && -f $CH_WORKER/page.py ]]; then echo "$CH_WORKER"; else echo "$CH_DIR"; fi
}

# Where ComfyUI finds the models: one folder outside its own, so a new ComfyUI version keeps them. It looks only in the
# folders of it named here, which the catalog lists (model_folders): a model whose file is in another is refused, as
# ComfyUI lists no such file. A hub's program from before the catalog listed them names none, and this miner's own
# catalog does then.
write_model_paths() {
    local folder folders="" catalog
    for catalog in "$(catalog_folder)/catalog.json" "$CH_DIR/catalog.json"; do
        folders=$("$CH_VENV/bin/python" - "$catalog" 2>> "$LOG_FILE" <<'FOLDERS'
import json, sys
print(" ".join(json.load(open(sys.argv[1], encoding="utf-8")).get("model_folders") or []))
FOLDERS
        )
        [[ -n $folders ]] && break
    done
    [[ -n $folders ]] || log "The catalog names no model folders: ComfyUI will find no models"
    {
        echo "comfyui_hive:"
        echo "    base_path: $CH_MODELS"
        echo "    is_default: true"
        for folder in $folders; do
            [[ $folder =~ ^[a-z0-9_-]+$ ]] || continue
            echo "    $folder: $folder/"
            mkdir -p "$CH_MODELS/$folder"
        done
    } > "$CH_DATA_DIR/extra_model_paths.yaml"
}

# The node packs the catalog's models need besides ComfyUI's own nodes (the ones that add sound to a video): each at
# the commit the catalog names, into ComfyUI's custom_nodes, with its packages. Done again only when the commit
# changes or ComfyUI was installed anew. One that can't be installed is left out and said: ComfyUI starts without it,
# and the page says its models can't be used. PyTorch and numpy stay as ComfyUI has them, whatever a pack asks for.
install_packs() {
    local list id url commit links folder link kept="$CH_DATA_DIR/pack-constraints.txt"
    list=$("$CH_VENV/bin/python" - "$(catalog_folder)/catalog.json" 2>> "$LOG_FILE" <<'PACKS'
import json, sys
for pack in json.load(open(sys.argv[1], encoding="utf-8")).get("packs") or []:
    print(pack["id"], pack["url"], pack["commit"], ",".join(pack.get("links") or []) or "-")
PACKS
    ) || return 0
    [[ -n $list ]] || return 0
    mkdir -p "$CH_COMFYUI/custom_nodes"
    while read -r id url commit links; do
        [[ $id =~ ^[a-z0-9-]+$ && $commit =~ ^[0-9a-f]{7,40}$ ]] || continue
        folder="$CH_COMFYUI/custom_nodes/$id"
        # Where the pack looks for its models: in the models folder outside ComfyUI's own, as the others are
        for link in ${links//,/ }; do
            [[ $link =~ ^[a-z0-9_-]+$ ]] || continue
            mkdir -p "$CH_MODELS/$link"
            rmdir "$CH_COMFYUI/models/$link" 2>/dev/null
            ln -sfn "$CH_MODELS/$link" "$CH_COMFYUI/models/$link"
        done
        [[ -f $folder/.commit && $(< "$folder/.commit") == "$commit" ]] && continue
        log "Installing the node pack $id ($commit)"
        rm -rf "$folder" "$folder.new"
        mkdir -p "$folder.new"
        ( curl -fsSL --retry 3 "$url" | tar -xz --strip-components=1 -C "$folder.new" ) &
        if ! wait $!; then
            log "The node pack $id could not be downloaded: its models can't be used until it is"
            rm -rf "$folder.new"
            continue
        fi
        if [[ -f $folder.new/requirements.txt ]]; then
            "$CH_UV" pip freeze --python "$CH_VENV/bin/python" 2>/dev/null \
                | grep -iE '^(torch|torchvision|torchaudio|numpy)==' > "$kept"
            "$CH_UV" pip install --python "$CH_VENV/bin/python" --constraint "$kept" \
                -r "$folder.new/requirements.txt" >> "$LOG_FILE" 2>&1 &
            if ! wait $!; then
                log "The packages of the node pack $id could not be installed: its models can't be used until they are"
                rm -rf "$folder.new"
                continue
            fi
        fi
        mv "$folder.new" "$folder" && echo "$commit" > "$folder/.commit"
    done <<< "$list"
    return 0
}

page_running() {
    [[ -f $CH_RUN_DIR/page.pid ]] && kill -0 "$(< "$CH_RUN_DIR/page.pid")" 2>/dev/null
}

# The version of the hive's program at a hub's address, or nothing when nothing answers there
hub_version() {
    curl -fs --max-time 5 "http://$1/api/hello" | sed -n 's/.*"version": *"\([^"]*\)".*/\1/p'
}

# The address the hub was last found at by the page: the hub heard on the LAN that showed it has the hive's key
# (page.py, follow_hub). Used when hub= doesn't answer, so a hub whose PC got another address is followed there.
found_hub() {
    head -c 100 "$CH_PAGE_DATA/hub" 2>/dev/null | tr -cd '0-9A-Za-z.:-'
}

# With hub= set: fetches the hub's worker program when the rig has none or the hub's is another version, and stops the
# page so it starts again as that one. Not while a request is being made: that request would be lost. A hub that
# can't be reached changes nothing, so the rig keeps working with what it has (the program of this folder at first).
fetch_worker() {
    [[ -n $CH_HUB ]] || return 0
    local version fresh="$CH_WORKER.new" hub=$CH_HUB found
    version=$(hub_version "$hub")
    if [[ -z $version ]]; then
        found=$(found_hub)
        [[ -n $found && $found != "$hub" ]] && hub=$found && version=$(hub_version "$hub")
    fi
    [[ -n $version ]] || return 0
    [[ -f $CH_WORKER/page.py && $(cat "$CH_WORKER/VERSION" 2>/dev/null) == "$version" ]] && return 0
    grep -q '"generating": *true' "$CH_RUN_DIR/page.json" 2>/dev/null && page_running && return 0
    rm -rf "$fresh"
    mkdir -p "$fresh"
    if curl -fs --max-time 120 "http://$hub/worker.tar.gz" | tar -xz --no-same-owner -C "$fresh" 2>> "$LOG_FILE" \
            && [[ -f $fresh/worker/page.py ]]; then
        # The hub's word for the version, so the same one isn't fetched again
        echo "$version" > "$fresh/worker/VERSION"
        rm -rf "$CH_WORKER"
        mv "$fresh/worker" "$CH_WORKER"
        if [[ $hub == "$CH_HUB" ]]; then
            log "Worker program $version fetched from the hub at $hub"
        else
            log "Worker program $version fetched from the hub at $hub, where it is now: hub= says $CH_HUB"
        fi
        page_running && kill "$(< "$CH_RUN_DIR/page.pid")" 2>/dev/null
    else
        log "Could not fetch the worker program from the hub at $hub"
    fi
    rm -rf "$fresh"
}

# The chat page. It keeps running while ComfyUI restarts, and is started again if it stops.
start_page() {
    fetch_worker
    page_running && return 0
    local address name program=$CH_DIR version=(--version "$CUSTOM_VERSION") peers=$CH_PEERS found
    if [[ -n $CH_HUB ]]; then
        # The hub finds the rig by being named among its peers; the fetched program says its own version
        peers=${peers:+$peers,}$CH_HUB
        found=$(found_hub)
        [[ -n $found && $found != "$CH_HUB" ]] && peers=$peers,$found
        # Not one fetched before a program could find a moved hub, while hub= doesn't answer: this miner's own one
        # finds it (page.py, follow_hub), and fetch_worker then fetches the hub's program from there
        if [[ -f $CH_WORKER/page.py ]] && { grep -q "def follow_hub" "$CH_WORKER/page.py" || [[ -n $(hub_version "$CH_HUB") ]]; }; then
            program=$CH_WORKER; version=()
        fi
    fi
    address=$(ch_lan_address)
    # What the other rigs' pages call this one: the worker's name in Hive
    name=$(. /hive-config/rig.conf 2>/dev/null; echo "$WORKER_NAME")
    mkdir -p "$CH_PAGE_DATA" "$CH_OUTPUTS" "$CH_INPUTS" "$CH_MODELS"
    HF_TOKEN="$CH_HF_TOKEN" PYTHONUNBUFFERED=1 setsid "$CH_VENV/bin/python" "$program/page.py" \
        --bind "$address" --port "$CH_PAGE_PORT" --comfy "http://$(ch_comfy_address):$CH_PORT" --gpu "$CH_GPUS" --allow-docker "$CH_ALLOW_DOCKER" \
        --catalog "$program/catalog.json" --workflows "$program/workflows" --models "$CH_MODELS" \
        --outputs "$CH_OUTPUTS" --inputs "$CH_INPUTS" --data "$CH_PAGE_DATA" \
        --state-file "$CH_RUN_DIR/state" --page-file "$CH_RUN_DIR/page.json" --log "$LOG_FILE" \
        "${version[@]}" --name "$name" --peers "$peers" >> "$LOG_FILE" 2>&1 &
    echo "$!" > "$CH_RUN_DIR/page.pid"
    log "The page is at http://$address:$CH_PAGE_PORT/"
}

start_comfyui() {
    # Looked up on every start, in case the rig's DHCP lease changed its address
    local address
    [[ -n $(ch_lan_address) ]] || { log "No private LAN address found"; return 1; }
    address=$(ch_comfy_address)
    echo "$address" > "$CH_RUN_DIR/address"
    CH_API="http://$address:$CH_PORT"
    if (( CH_COMFY_LOCAL )); then
        log "ComfyUI listening on $address:$CH_PORT: only on the rig itself, since the rig's page asks for a login and that port can't"
    else
        log "ComfyUI listening on $address:$CH_PORT"
    fi

    export HOME="$CH_DATA_DIR/home"
    export CUDA_VISIBLE_DEVICES="$CH_GPUS"
    export PYTHONUNBUFFERED=1
    export HF_HUB_DISABLE_TELEMETRY=1
    mkdir -p "$HOME" "$CH_DATA_DIR/user" "$CH_DATA_DIR/temp"
    write_model_paths
    install_packs

    # None of ours left from before: one that outlived its stop keeps the port, so the new one can't start, and the
    # GPU, which then looks rented
    if pkill -KILL -f "^$CH_VENV/bin/python $CH_COMFYUI/main.py" 2>/dev/null; then
        log "A ComfyUI left running from before was stopped"
        pause 3
    fi

    # Its own process group, so h-stop.sh ends everything it starts
    setsid "$CH_VENV/bin/python" "$CH_COMFYUI/main.py" --listen "$address" --port "$CH_PORT" \
        --extra-model-paths-config "$CH_DATA_DIR/extra_model_paths.yaml" \
        --output-directory "$CH_OUTPUTS" --input-directory "$CH_INPUTS" \
        --user-directory "$CH_DATA_DIR/user" --temp-directory "$CH_DATA_DIR/temp" \
        --disable-auto-launch >> "$LOG_FILE" 2>&1 &
    SERVER_PID=$!
    echo "$SERVER_PID" > "$CH_RUN_DIR/server.pid"

    local i
    for (( i = 0; i < 300; i++ )); do
        curl -fs --max-time 2 "$CH_API/system_stats" >/dev/null 2>&1 && return 0
        kill -0 "$SERVER_PID" 2>/dev/null || return 1
        pause 1
    done
    return 1
}

# The DOCKER drive: a rig for rentals keeps Docker's data on a drive of its own with the label DOCKER, mounted at
# /var/lib/docker, and this miner keeps its own there too. One that is there (an XFS drive with that label) but not
# mounted is set up for it: its line into /etc/fstab, once, and mounted. Docker is stopped while the drive comes
# under its folder, so it doesn't go on writing to what is then hidden; not done while a container runs.
setup_docker_drive() {
    local root="${COMFYUI_HIVE_TEST_ROOT:-}" device kind was=0
    local place="$root/var/lib/docker" table="$root/etc/fstab"
    mountpoint -q "$place" 2>/dev/null && return 0
    device=$(blkid -L DOCKER 2>/dev/null)
    [[ -n $device ]] || return 0
    kind=$(blkid -o value -s TYPE "$device" 2>/dev/null)
    if [[ $kind != xfs ]]; then
        notify warn "The drive labelled DOCKER ($device) is ${kind:-not formatted}, not XFS: it is not mounted at /var/lib/docker. Format it as XFS with that label."
        return 0
    fi
    if command -v docker >/dev/null 2>&1 && [[ -n $(docker ps -q 2>/dev/null) ]]; then
        notify warn "The DOCKER drive ($device) is not mounted at /var/lib/docker, and is not set up now: Docker containers are running."
        return 0
    fi
    log "Setting up the DOCKER drive ($device) at /var/lib/docker"
    command -v xfs_quota >/dev/null 2>&1 || apt-get install -y xfsprogs >> "$LOG_FILE" 2>&1 \
        || log "xfsprogs could not be installed: going on without it"
    mkdir -p "$place"
    # Once: a line of it that is there already is left as it is
    grep -qE '^[[:space:]]*LABEL=DOCKER[[:space:]]' "$table" 2>/dev/null \
        || echo "LABEL=DOCKER /var/lib/docker xfs defaults,nofail,quota,prjquota,pquota,gquota 0 0" >> "$table"
    if systemctl is-active --quiet docker 2>/dev/null; then
        was=1
        systemctl stop docker.socket docker >> "$LOG_FILE" 2>&1
    fi
    mount -a >> "$LOG_FILE" 2>&1
    (( was )) && systemctl start docker >> "$LOG_FILE" 2>&1
    if mountpoint -q "$place" 2>/dev/null; then
        notify info "The DOCKER drive ($device) is set up and mounted at /var/lib/docker."
    else
        notify warn "The DOCKER drive ($device) could not be mounted at /var/lib/docker. See the miner log."
    fi
}
setup_docker_drive

wait_for_blocker find_settings_problem
wait_for_blocker find_gpu_user

until open_firewall; do
    notify warn "Could not enforce allow=, retrying in 60 s."
    ch_set_state waiting
    pause 60
done

stop_watchdog

# A newer release, before anything is started: nothing is interrupted by taking it now
self_update start

tail -n 0 -F "$LOG_FILE" 2>/dev/null &
echo "$!" > "$CH_RUN_DIR/tail.pid"

ch_set_state installing
until install_python; do
    notify warn "Could not install Python, retrying in 60 s. See the miner log."
    pause 60
done
start_page

until install_comfyui; do
    notify warn "Could not install ComfyUI, retrying in 60 s. See the miner log."
    ch_set_state waiting
    pause 60
done

check_gpu_tuning

while true; do
    ch_set_state starting
    start_page
    follow_lock
    if start_comfyui; then
        ch_set_state ready
        notify info "ComfyUI is ready: the page is at http://$(ch_lan_address):$CH_PAGE_PORT/"
        # The page is started again if it stops
        while kill -0 "$SERVER_PID" 2>/dev/null; do
            start_page
            self_update
            follow_lock
            pause 15
        done
    fi
    # Asked to end, and killed when it doesn't: what it started goes with it
    ch_stop_group "$SERVER_PID" 15
    notify warn "ComfyUI stopped, restarting in 10 s. See the miner log."
    ch_set_state restarting
    pause 10
done
