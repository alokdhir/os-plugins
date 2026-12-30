#!/bin/sh
# Copyright (C) 2026 Alok K. Dhir
# All rights reserved.
#
# Redistribution and use in source and binary forms, with or without
# modification, are permitted provided that the following conditions are met:
#
# 1. Redistributions of source code must retain the above copyright notice,
#    this list of conditions and the following disclaimer.
#
# 2. Redistributions in binary form must reproduce the above copyright
#    notice, this list of conditions and the following disclaimer in the
#    documentation and/or other materials provided with the distribution.
#
# THIS SOFTWARE IS PROVIDED ``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES,
# INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY
# AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE
# AUTHOR BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY,
# OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
# SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
# INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
# CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
# ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
# POSSIBILITY OF SUCH DAMAGE.

# Build the os-loupe, os-eero and os-probes packages on an OPNsense box and publish them to the package repository
# at https://pkgs.dhir.net/os-plugins/ (an S3 bucket behind CloudFront), with this README as its front page.
#
#   SSH="ssh -i key" ROUTER=user@router tools/publish.sh
#
# The plugins' checkouts sit next to this one (LOUPE_DIR, EERO_DIR, PROBES_DIR), as does opnsense/plugins (PLUGINS_DIR).
# Packages are built from what is committed (git archive HEAD of each repository), with OPNsense's own plugin
# tooling (a checkout of opnsense/plugins, PLUGINS_DIR) on the OPNsense box, so their dependencies are the
# versions OPNsense ships. They hold no compiled code: one package serves every architecture.
# Needs the aws command (AWS_PROFILE picks the credentials) and gh, which renders the README.
# A changed plugin needs a new PLUGIN_VERSION (or PLUGIN_REVISION) in its Makefile, or pkg won't upgrade to it.

set -e
cd "$(dirname "$0")/.."
HERE=$(pwd)
: "${ROUTER:?set ROUTER=user@router (an OPNsense box to build on)}"
SSH=${SSH:-ssh}
LOUPE=${LOUPE_DIR:-$HERE/../os-loupe}
EERO=${EERO_DIR:-$HERE/../os-eero}
PROBES=${PROBES_DIR:-$HERE/../os-probes}
PLUGINS=${PLUGINS_DIR:-$HERE/../opnsense-plugins}
# the repository index is signed with this key; routers check it against dhir-os-plugins.pub
KEY=${SIGNING_KEY:-$HOME/.config/opnsense/dhir-os-plugins.key}
[ -r "$KEY" ] || { echo "no signing key at $KEY (set SIGNING_KEY)" >&2; exit 1; }
DEST=${DEST:-s3://pkgs-dhir-net/os-plugins}
for tool in aws gh; do
    command -v $tool >/dev/null || { echo "$tool is not installed" >&2; exit 1; }
done
PLUGIN_DIRS="$LOUPE:loupe $EERO:eero $PROBES:probes"

for p in "$HERE:" $PLUGIN_DIRS; do
    dir=${p%:*}
    if [ -n "$(git -C "$dir" status --porcelain)" ]; then
        echo "$dir has uncommitted changes: packages are built from what is committed" >&2
        exit 1
    fi
done
[ -d "$PLUGINS/Mk" ] || { echo "no opnsense/plugins checkout at $PLUGINS (set PLUGINS_DIR)" >&2; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# the build tree: opnsense/plugins tooling plus each plugin under net-mgmt/
mkdir -p "$WORK/plugins/net-mgmt"
git -C "$PLUGINS" archive HEAD Mk Scripts Templates | tar -xf - -C "$WORK/plugins"
BUILD=""
for p in $PLUGIN_DIRS; do
    dir=${p%:*} name=${p#*:}
    mkdir -p "$WORK/plugins/net-mgmt/$name"
    git -C "$dir" archive HEAD | tar -xf - -C "$WORK/plugins/net-mgmt/$name"
    version=$(sed -n 's/^PLUGIN_VERSION=[[:space:]]*//p' "$dir/Makefile")
    commit="$version 0 $(git -C "$dir" rev-parse --short HEAD)"
    # GIT: the commit comes from PLUGIN_COMMIT, the build tree has no history; PLUGIN_DEVEL empty: a release package (os-NAME, not os-NAME-devel); PLUGIN_NO_ABI: any FreeBSD ABI/arch
    BUILD="$BUILD (cd plugins/net-mgmt/$name && make package GIT=/nonexistent PLUGIN_DEVEL= PLUGIN_NO_ABI=yes PLUGIN_COMMIT='$commit' >/dev/null) &&"
done

REMOTE=$($SSH "$ROUTER" mktemp -d /tmp/publish.XXXXXX)
# a version already published must not change under the same name (pkg would never offer it): an unchanged
# plugin keeps its published package (a rebuild differs only in timestamps); a changed one needs a new version
cat > "$WORK/plugins/samever.sh" <<'CHECK'
set -e
for pkg in repo/All/*.pkg; do
    name=$(basename "$pkg")
    fetch -qo "old-$name" "https://pkgs.dhir.net/os-plugins/repo/All/$name" 2>/dev/null || continue
    # the version file records the commit built from: it changes with every commit, plugin files or not
    same() { tar -xOf "$1" --exclude '+*' --exclude '*/opnsense/version/*' 2>/dev/null | sha256; }
    if [ "$(same "$pkg")" != "$(same "old-$name")" ]; then
        echo "$name is already published with different contents: bump PLUGIN_VERSION" >&2
        exit 1
    fi
    mv "old-$name" "$pkg"
done
CHECK
COPYFILE_DISABLE=1 tar -czf - -C "$WORK" plugins | $SSH "$ROUTER" "tar -xzf - -C $REMOTE"
# the key is on the build box only while the index is signed
$SSH "$ROUTER" "umask 077 && cat > $REMOTE/signing.key" < "$KEY"
$SSH "$ROUTER" "cd $REMOTE && $BUILD mkdir -p repo/All && cp plugins/net-mgmt/*/work/pkg/*.pkg repo/All/ && sh plugins/samever.sh && cd repo && pkg repo . $REMOTE/signing.key >/dev/null; rc=\$?; rm -f $REMOTE/signing.key; exit \$rc" || { $SSH "$ROUTER" "rm -rf $REMOTE"; exit 1; }
$SSH "$ROUTER" "tar -czf - -C $REMOTE repo; rm -rf $REMOTE" | tar -xzf - -C "$WORK"

# put FILE KEY MAX-AGE TYPE
put() { aws s3 cp --only-show-errors --cache-control "max-age=$3" --content-type "$4" "$1" "$DEST/$2"; }

gh api markdown -F text=@README.md -f mode=markdown > "$WORK/readme.html"
cat tools/page-head.html "$WORK/readme.html" > "$WORK/index.html"
echo '</body></html>' >> "$WORK/index.html"
put "$WORK/index.html" index.html 60 'text/html; charset=utf-8'
put dhir-os-plugins.conf dhir-os-plugins.conf 60 text/plain
put dhir-os-plugins.pub dhir-os-plugins.pub 60 text/plain

published=$(aws s3 ls "$DEST/repo/All/" | awk '{ print $4 }' | sort)
built=$(cd "$WORK/repo/All" && ls | sort)
# REINDEX=1 publishes a new index even when no package changed (a new signing key)
if [ -z "$REINDEX" ] && [ "$published" = "$built" ]; then
    echo "no new packages to publish"
    exit 0
fi
# packages before the index that lists them; replaced versions go last
for f in "$WORK"/repo/All/*.pkg; do
    put "$f" "repo/All/$(basename "$f")" 86400 application/octet-stream
done
for f in "$WORK"/repo/*; do
    [ -f "$f" ] && put "$f" "repo/$(basename "$f")" 60 application/octet-stream
done
for name in $published; do
    [ -f "$WORK/repo/All/$name" ] || aws s3 rm --only-show-errors "$DEST/repo/All/$name"
done
echo "published: $(echo "$built" | tr '\n' ' ')"
