#!/usr/bin/env bash

# Builds the miner's package, comfyui-hive-<version>.tar.gz, from what is committed in two repositories: the Hive
# scripts of this one, and the page program (page.py, trainer.py, rigtools.py, cleanup.py, page.html, the timeline editor's files, the catalog and the workflows) of xefier-comfyui,
# which is the only place that program is kept. The version is CUSTOM_VERSION of h-manifest.conf.
#
#   bash release.sh [folder to put the package in, this one by default]
#
# XEFIER_COMFYUI names the other repository's clone when it isn't at ../../../xefier-comfyui.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
here=$(pwd)
program=${XEFIER_COMFYUI:-../../../xefier-comfyui}
target=$(cd "${1:-.}" && pwd)
parts=(comfyui-hive/page.py comfyui-hive/trainer.py comfyui-hive/rigtools.py comfyui-hive/cleanup.py comfyui-hive/comfy_memory.py comfyui-hive/page.html comfyui-hive/catalog.json comfyui-hive/workflows
       # The timeline editor, in files of its own, and the code Continue's stitching shares with its export
       comfyui-hive/timeline.py comfyui-hive/timeline.js comfyui-hive/timeline-track.js comfyui-hive/timeline-play.js comfyui-hive/timeline-phone.js comfyui-hive/timeline.css
       comfyui-hive/dock.js comfyui-hive/dock.css
       # Keep colours: what a model made from a picture, brought back to that picture's colours
       comfyui-hive/colours.py
       # The prompt builder of the composer: its places and characters, and what draws and serves them
       # scene-write.js: how a scene becomes the words of a prompt; lora-fit.js: what a LoRA is to a request. The page
       # writes and asks with them, and scene.py with scene-host.js runs them in Node.js for a scene asked over the API
       comfyui-hive/scene-write.js comfyui-hive/lora-fit.js comfyui-hive/scene.py comfyui-hive/scene-host.js
       # A scene said in words: llm.py asks the rig's own Ollama (the Ollama-Hive miner's) what of the scene changes,
       # and scene-say.js is the line of the composer it is said in
       comfyui-hive/llm.py comfyui-hive/scene-say.js
       comfyui-hive/scene-builder.js comfyui-hive/environments.py comfyui-hive/environments.js comfyui-hive/environments.css comfyui-hive/environments.json
       comfyui-hive/characters.py comfyui-hive/characters.js comfyui-hive/characters.json comfyui-hive/character-preview.js
       # The props of the builder's Props step: its built-in list, and each account's own
       comfyui-hive/props.py comfyui-hive/props.js comfyui-hive/props.json
       # The Scene library page: the builder's characters, props and places outside any chat
       comfyui-hive/scene-library.js
       # The account's own lists the characters' presets are kept in, and the composer's templates, kept on one
       comfyui-hive/presets.py comfyui-hive/templates.py
       # The LoRAs view's search of Civitai and its downloads, and the whole models found there
       comfyui-hive/lorasearch.py comfyui-hive/lorasearch.js comfyui-hive/lorasearch.css comfyui-hive/foundmodels.py
       # The list of models added on a rig or hub, which those found on Civitai and the imported workflows share, and a
       # ComfyUI workflow imported as a model of the chat: read (convert.py turns the editor's format into the API's),
       # kept and run, and its window
       comfyui-hive/addedmodels.py comfyui-hive/flowmodels.py comfyui-hive/convert.py comfyui-hive/flowmodel.js comfyui-hive/flowmodel.css
       # The versions of the speed-up LoRA built into a model
       comfyui-hive/speedups.py
       # The LoRA gallery: what others made with LoRAs, and how
       comfyui-hive/loragallery.py comfyui-hive/loragallery.js comfyui-hive/loragallery.css
       # The composer's dialogs for an image a request starts from: cropping it, and painting the part image to image
       # makes anew
       comfyui-hive/image-crop.js comfyui-hive/image-crop.css comfyui-hive/image-mask.js comfyui-hive/image-mask.css
       # The dialog that lays images over each other, each all of itself or a part
       comfyui-hive/image-combine.js comfyui-hive/image-combine.css
       # The cutter of a stretch of a video, and the viewer's dialog that cuts an output's video with it
       comfyui-hive/clip-cutter.js comfyui-hive/clip-cutter.css comfyui-hive/video-cut.js
       # What shows a 3D model (a .glb) in the viewer
       comfyui-hive/model-view.js
       # The models the page runs in the browser itself (the mask's Smart select, the voice to text), and the
       # microphone button that writes what is said into a box
       comfyui-hive/browser-models.js comfyui-hive/voice-input.js
       # How a recording becomes words, which that button hears with, and voice.py with voice-host.js, which make
       # out the words of a recording sent over the API with it, in Node.js (18 or newer, where a rig has one)
       comfyui-hive/voice-words.js comfyui-hive/voice.py comfyui-hive/voice-host.js
       # What runs all this on a Windows PC that is a worker of XefierOS, in place of the h-*.sh scripts
       comfyui-hive/local_worker.py comfyui-hive/win-common.ps1 comfyui-hive/win-config.ps1 comfyui-hive/win-run.ps1
       comfyui-hive/win-stats.ps1 comfyui-hive/win-stop.ps1)

git -C "$program" rev-parse --git-dir >/dev/null 2>&1 \
    || { echo "No clone of xefier-comfyui at $program: set XEFIER_COMFYUI to it" >&2; exit 1; }
# Only what is committed goes in: say so when something that would go in isn't
git diff --quiet HEAD -- comfyui-hive || echo "Note: comfyui-hive/ has changes that aren't committed, and aren't in the package" >&2
git -C "$program" diff --quiet HEAD -- "${parts[@]}" \
    || echo "Note: xefier-comfyui's page program has changes that aren't committed, and aren't in the package" >&2

version=$(git show HEAD:comfyui-hive/h-manifest.conf | sed -n 's/^CUSTOM_VERSION=//p')
[[ -n $version ]] || { echo "No CUSTOM_VERSION in h-manifest.conf" >&2; exit 1; }
name="comfyui-hive-$version.tar.gz"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

git archive HEAD comfyui-hive | tar -x -C "$work"
git -C "$program" archive HEAD "${parts[@]}" | tar -x -C "$work"
# Which commit the page program is of, for whoever looks into a rig's folder
git -C "$program" rev-parse --short=7 HEAD > "$work/comfyui-hive/PROGRAM"
for script in "$work"/comfyui-hive/*.sh; do
    bash -n "$script"
done
[[ -f $work/comfyui-hive/page.py && -f $work/comfyui-hive/catalog.json ]] || { echo "The page program is missing" >&2; exit 1; }

# Hive runs it as root and wants the scripts executable; a relative name, as a drive letter isn't one tar takes
cd "$work"
tar --owner=0 --group=0 --numeric-owner --mode=777 -czf "$name" comfyui-hive
mv "$name" "$target/"
echo "$target/$name"
