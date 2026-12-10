#!/usr/bin/env bash
# Rootless shocker tests -- run as a regular user (needs unprivileged user namespaces):
#   tests/rootless.sh
# Uses a temp image store (or $SHOCKER_ROOT -- not on overlayfs or NFS) & pulls alpine.
set -o nounset -o pipefail
cd "$(dirname "$0")/.."
[[ $(id -u) != 0 ]] || { echo "run as a regular user"; exit 2; }

export SHOCKER_ROOT="${SHOCKER_ROOT:-$(mktemp -d)}"
T=$(mktemp -d)
S=./shocker
trap 'rm -rf --one-file-system "$T" "$SHOCKER_ROOT"' EXIT
source tests/lib.sh

function containers() { ls -d "$SHOCKER_ROOT"/ps-* 2>/dev/null | wc -l; }
function locks()      { ls "$SHOCKER_ROOT"/.rm/ 2>/dev/null | wc -l; }
function img_of()     { $S images | awk -v n="$1" -F'\t+' '$2 == n { print $1 }'; }
function new_ps()     { ls "$SHOCKER_ROOT" | grep ps- | grep -vx "${1:-}" | head -1; }


# ---- an empty store, w/ stdin left open (like a terminal): nothing may wait on it ----
out=$(timeout 10 $S prune 2>&1 < <(sleep 30)); rc=$?
check "empty store: prune returns"             '[[ $rc == 0 ]]'
out=$(timeout 10 $S run --rm alpine true 2>&1 < <(sleep 30)); rc=$?
check "empty store: run by name says no image" '[[ $rc == 1 && "$out" == *"No image named"* ]]'

# ---- pull ----
out=$(timeout 60 $S pull alpine 2>&1 < <(sleep 30))
check "pull: creates an image"                 '[[ "$out" == *"Created: img-"* ]]'
IMG=$(img_of alpine:latest)
check "pull: saves the digest"                 'grep -qE "^sha256:[0-9a-f]{64}$" "$SHOCKER_ROOT/$IMG/shocker/digest"'
out=$($S pull alpine 2>&1)
check "pull: same digest => up to date"        '[[ "$out" == "Up to date: $IMG" ]]'
echo sha256:0 > "$SHOCKER_ROOT/$IMG/shocker/digest"
out=$($S pull alpine 2>&1)
NEW=$(img_of alpine:latest)
check "pull: changed digest => new image"      '[[ -n "$NEW" && "$NEW" != "$IMG" ]]'
check "pull: old image marked _none_"          '[[ "$(< "$SHOCKER_ROOT/$IMG/shocker/source")" == _none_ ]]'
OLD=$IMG IMG=$NEW
# another pull of the same image is running (it holds that image's lock)
flock "$SHOCKER_ROOT/.pull/alpine:latest" sleep 4 &
sleep 0.5
out=$($S pull alpine 2>&1)
check "pull: another running => uses ours"     '[[ "$out" == *"in progress elsewhere -- using $IMG"* ]]'
flock "$SHOCKER_ROOT/.pull/busybox:latest" sleep 4 &
sleep 0.5
out=$(timeout 2 $S pull busybox 2>&1); rc=$?
check "pull: another running, none here => waits" '[[ $rc == 124 && "$out" == *"Waiting for another pull"* ]]'
wait


# ---- run ----
out=$($S run --rm --net=none alpine echo hello 2>&1)
check "run: by name"                           '[[ "$out" == hello ]]'
out=$($S run --rm --net=none alpine sh -c 'exit 7' 2>&1); rc=$?
check "run: returns the exit status"           '[[ $rc == 7 ]]'
check "run --rm: no container left"            '[[ $(containers) == 0 ]]'
check "run --rm: no lock left"                 '[[ $(locks) == 0 ]]'
out=$($S run --rm --net=none alpine id -u 2>&1)
check "rootless: uid 0 inside"                 '[[ "$out" == 0 ]]'
mkdir "$T/vol"
out=$($S run --rm --net=none -v "$T/vol:/v" alpine touch /v/f 2>&1)
check "-v: writes land on the host, as me"     '[[ -O "$T/vol/f" ]]'
out=$($S run --rm --net=none -v "$T/vol:/v:ro" alpine touch /v/g 2>&1); rc=$?
check "-v :ro: read-only"                      '[[ $rc != 0 && ! -e "$T/vol/g" ]]'
out=$($S run --rm --net=none -v "$T/vol" alpine ls "$T/vol" 2>&1)
check "-v w/o dst: same path inside"           '[[ "$out" == f ]]'
out=$($S run --rm --net=none -v "$T/nope:/x" alpine true 2>&1); rc=$?
check "-v: a missing source is an error"       '[[ $rc != 0 ]]'
# a dir w/ a file mounted in it (like the nvidia libs in a worker): only :rbind brings that along.
# (in our own user & mount namespace -- nested shocker, like shocker-in-shocker)
mkdir "$T/rb"; echo under > "$T/rb/f"; echo over > "$T/over"
function rbind_run() { # <-v suffix> <cmd…>
  local sfx=$1; shift
  unshare -rm sh -c 'mount --bind "$1/over" "$1/rb/f" && shift && exec "$@"' -- "$T" \
    env SHOCKER_ROOTLESS=x $S run --rm --net=none -v "$T/rb:/v$sfx" alpine "$@" 2>&1
}
out=$(rbind_run '' cat /v/f)
check "-v: a plain bind skips mounts under src" '[[ "$out" != over ]]'
out=$(rbind_run :rbind cat /v/f)
check "-v :rbind: mounts under src come along"  '[[ "$out" == over ]]'
out=$(rbind_run :rbind,ro sh -c 'cat /v/f && touch /v/g'); rc=$?
check "-v :rbind,ro: top mount read-only"       '[[ $rc != 0 && "$out" == over* && ! -e "$T/rb/g" ]]'
out=$($S run --rm --net=none --mount type=image,source=alpine,destination=/opt/a alpine \
  sh -c 'cat /opt/a/etc/alpine-release && touch /opt/a/x' 2>&1); rc=$?
check "--mount type=image: read-only"           '[[ $rc != 0 && "$out" == [0-9]* && ! -e "$SHOCKER_ROOT/$(img_of alpine:latest)/x" ]]'
out=$($S run --rm --net=none --mount=type=bind,src="$T/vol",dst=/v,ro alpine ls /v 2>&1)
check "--mount type=bind"                       '[[ "$out" == f ]]'
out=$($S run --rm --net=none --mount type=image,src=nope,dst=/x alpine true 2>&1); rc=$?
check "--mount: a missing image is an error"    '[[ $rc != 0 && "$out" == *"no image named"* ]]'
out=$($S run --rm --net=none -e FOO=bar alpine sh -c 'echo $FOO $PATH' 2>&1)
check "-e, & the image's ENV"                  '[[ "$out" == "bar /usr/local/sbin:"* ]]'
# the container's env must not be in unshare's args: anyone on the host can read those (ps)
$S run --rm --net=none -e SHK_SECRET=s3cr3t alpine sh -c 'echo $SHK_SECRET; sleep 3' > "$T/sec" 2>&1 &
sleep 1.5
leak=$(for p in $(pgrep -x unshare); do tr '\0' ' ' < /proc/$p/cmdline; echo; done)
wait
check "-e: the container gets it"              '[[ "$(head -1 "$T/sec")" == s3cr3t ]]'
check "-e: not in unshare's args (ps)"         '[[ "$leak" == *.ns.sh* && "$leak" != *s3cr3t* ]]'
out=$($S run --rm --net=none alpine sh -c 'ip -o link | wc -l' 2>&1)
check "--net=none: loopback only"              '[[ "$out" == 1 ]]'
out=$($S run --rm --net=none alpine sh -c 'echo x > /dev/null && echo ok' 2>&1)
check "/dev: /dev/null works"                  '[[ "$out" == ok ]]'


# ---- --uidmap / --gidmap ----
out=$($S run --rm --net=none --uidmap=1:$(id -u):1 alpine true 2>&1); rc=$?
check "--uidmap: must map container id 0"      '[[ $rc != 0 && "$out" == *"must map container id 0"* ]]'
out=$($S run --rm --net=none --uidmap 0:x:1 alpine true 2>&1); rc=$?
check "--uidmap: a bad map is an error"        '[[ $rc != 0 && "$out" == *"want container_id:host_id:count"* ]]'
out=$(SHOCKER_UNSHARE=/bin/false $S run --rm --net=none --uidmap=0:$(id -u):1 alpine true 2>&1); rc=$?
check "--uidmap: needs unshare 2.40+"          '[[ $rc != 0 && "$out" == *"unshare 2.40+"* ]]'
out=$(unshare -rm env SHOCKER_ROOTLESS=x $S run --rm --net=none --uidmap=0:0:1 alpine true 2>&1); rc=$?
check "--uidmap: nested => refused, not ignored" '[[ $rc != 0 && "$out" == *"only for rootless runs"* ]]'
# a real map: needs newuidmap & newgidmap, an /etc/subuid & /etc/subgid range for us, & unshare 2.40+
# (the *last* id of our range: eg: `tasks:0:65536` starts at 0 -- host root -- never map that)
SUBU=$(awk -F: -v u="$(id -un)" '$1 == u { print $2 + $3 - 1; exit }' /etc/subuid 2>/dev/null)
SUBG=$(awk -F: -v u="$(id -un)" '$1 == u { print $2 + $3 - 1; exit }' /etc/subgid 2>/dev/null)
[[ "$SUBU" == 0 || "$SUBG" == 0 ]] && SUBU='' SUBG=''
v=$("${SHOCKER_UNSHARE:-unshare}" --version 2>/dev/null | grep util-linux | grep -oE '[0-9]+\.[0-9]+' | head -1)
if [[ -n "$SUBU" && -n "$SUBG" && -n "$v" ]] && (( ${v%.*} > 2 || ${v#*.} >= 40 )) \
    && command -v newuidmap > /dev/null && command -v newgidmap > /dev/null; then
  MAPS=(--uidmap "0:$(id -u):1" --uidmap "1000:$SUBU:1" --gidmap "0:$(id -g):1" --gidmap "1000:$SUBG:1")
  mkdir "$T/um"
  out=$($S run --rm --net=none "${MAPS[@]}" -v "$T/um:/v" alpine \
    sh -c 'wc -l < /proc/self/uid_map; id -u; touch /v/m && chown 1000:1000 /v/m' 2>&1)
  want=$'2\n0'
  check "--uidmap: every range mapped; root inside" '[[ "$out" == "$want" ]]'
  check "--uidmap: chown to a mapped id => its host id" '[[ "$(stat -c %u:%g "$T/um/m")" == "$SUBU:$SUBG" ]]'
  out=$($S run --rm --net=none "${MAPS[@]}" -v "$T/um:/v" alpine \
    sh -c 'touch /v/n && chown 2000 /v/n' 2>&1); rc=$?
  check "--uidmap: an unmapped id can't be used" '[[ $rc != 0 && "$(stat -c %u "$T/um/n")" == "$(id -u)" ]]'
  # (the same numbers as gids: only works when ours & our ranges match, eg: tasks 5000:5000)
  if [[ $(id -u) == $(id -g) && "$SUBU" == "$SUBG" ]]; then
    out=$($S run --rm --net=none --uidmap "0:$(id -u):1" --uidmap "1000:$SUBU:1" alpine \
      sh -c 'wc -l < /proc/self/gid_map' 2>&1)
    check "--uidmap alone: gids mapped the same" '[[ "$out" == 2 ]]'
  fi
else
  echo "SKIPPED : --uidmap mapping (needs newuidmap & newgidmap, /etc/subuid & /etc/subgid ranges" \
    "for $(id -un), & util-linux unshare 2.40+ -- or SHOCKER_UNSHARE)"
fi


# ---- --tmpfs ----
# (stat -f, not /proc/mounts or df: /proc may not mount, eg: shocker nested in a podman container)
out=$($S run --rm --net=none --tmpfs /scratch alpine stat -f -c %T /scratch 2>&1)
check "--tmpfs: a tmpfs at dst"                '[[ "$out" == tmpfs ]]'
out=$($S run --rm --net=none --tmpfs /scratch:size=2m alpine sh -c 'echo $(( $(stat -f -c "%b * %S" /scratch) ))' 2>&1)
check "--tmpfs :size= applies"                 '[[ "$out" == 2097152 ]]'
# (copied as "true": busybox runs the applet it's named as)
out=$($S run --rm --net=none --tmpfs /scratch alpine sh -c 'cp /bin/busybox /scratch/true && /scratch/true' 2>&1); rc=$?
check "--tmpfs: noexec by default (like docker)" '[[ $rc != 0 && "$out" == *"ermission denied"* ]]'
out=$($S run --rm --net=none --tmpfs=/scratch:exec alpine sh -c 'cp /bin/busybox /scratch/true && /scratch/true' 2>&1); rc=$?
check "--tmpfs :exec overrides"                '[[ $rc == 0 ]]'
out=$($S run --rm --net=none --tmpfs /tmp -v "$T/vol:/tmp/v" alpine ls /tmp/v 2>&1)
check "--tmpfs: a -v volume inside one"        '[[ "$out" == f ]]'
out=$($S run --rm --net=none --tmpfs '/x:size=1m;id' alpine true 2>&1); rc=$?
check "--tmpfs: bad opts are an error"         '[[ $rc != 0 && "$out" == *"want /dst"* ]]'


# ---- pivot_root (not chroot): the container's root is its mount namespace's root ----
# (seen from outside: its /proc/PID/root is "/" -- a chroot-ed one's is its dir in the store)
function root_of() { # [shocker opts…] -- a running container's root, as its /proc/PID/root says
  $S "$@" run --rm --net=none alpine sleep 4 > "$T/pv" 2>&1 &
  sleep 2
  readlink "/proc/$(pgrep -nx sleep)/root"
  wait
}
out=$(root_of)
check "pivot_root: its root is the namespace's" '[[ "$out" == / ]] && ! grep -q warning "$T/pv"'
out=$(root_of --no-pivot)
check "--no-pivot: chroot-ed"                  '[[ "$out" == */ps-* ]]'
out=$($S run --rm --net=none alpine ls -a / 2>&1)
check "pivot_root: no old root left in /"      '[[ "$out" == *etc* && "$out" != *shk-oldroot* ]]'
# a plain dir: not a mount (pivot_root needs one) -- so it's bound onto itself
cp -a "$SHOCKER_ROOT/$IMG" "$T/plain"
out=$($S run "$T/plain" sh -c 'cat /etc/alpine-release; ls -a /' 2>&1)
check "plain dir: runs (pivot_root)"           '[[ "$out" == [0-9]* && "$out" != *warning* && ! -e "$T/plain/.shk-oldroot" ]]'


# ---- --upper-tmpfs: --rm runs' writes outside volumes, in RAM ----
out=$($S --upper-tmpfs=8 run --rm --net=none alpine sh -c \
  'dd if=/dev/zero of=/small bs=1M count=2 2>/dev/null && echo ok; dd if=/dev/zero of=/big bs=1M count=16 2>/dev/null || echo full' 2>&1)
want=$'ok\nfull'
check "--upper-tmpfs=MiB: writes capped at MiB" '[[ "$out" == "$want" ]]'
check "--upper-tmpfs: no container left"       '[[ $(containers) == 0 && $(locks) == 0 ]]'
out=$($S --upper-tmpfs=0 run --rm --net=none alpine sh -c 'dd if=/dev/zero of=/big bs=1M count=16 2>/dev/null && echo ok' 2>&1)
check "--upper-tmpfs=0: on disk, uncapped"     '[[ "$out" == ok ]]'
out=$($S --upper-tmpfs=x run --rm --net=none alpine true 2>&1); rc=$?
check "--upper-tmpfs: bad size is an error"    '[[ $rc != 0 && "$out" == *"want MiB"* ]]'


# ---- --cap-drop / --cap-add ----
# (the full set, as a container has it by default: ffffffff on the low word.  Only where this
#  host can mount /proc in a container -- nested in some, eg: a podman machine, it cannot)
out=$($S run --rm --net=none alpine grep ^CapBnd /proc/self/status 2>&1)
if [[ "$out" == *CapBnd* ]]; then
  check "caps: full set by default"            '[[ "$out" == *ffffffff* ]]'
else
  echo "SKIPPED: caps: full set by default (no /proc in a container here)"
fi
out=$($S run --rm --net=none --cap-drop='sys admin' alpine true 2>&1); rc=$?
# (whichever setpriv sees it first says so: ours up front, or the image's after the pivot)
check "--cap-drop: a space is a separator"     '[[ $rc != 0 && ( "$out" == *"unrecognized option"* || "$out" == *"unknown capability"* ) ]]'
for bad in 'foo;id' 'cap_$(id)' 'a-b'; do
  out=$($S run --rm --net=none --cap-drop="$bad" alpine true 2>&1); rc=$?
  check "--cap-drop '$bad': an error"          '[[ $rc != 0 && "$out" == *"not a capability name"* ]]'
  check "--cap-drop '$bad': nothing started"   '[[ $(containers) == 0 && $(locks) == 0 ]]'
done
# Where this host has a setpriv to lend, the container gets ours at /.shk & its own is irrelevant
# (@see _setpriv_helper).  Where it hasn't, busybox's has no --bounding-set & the run must fail
# loudly rather than go ahead unconfined.
HOSTSP=''
for p in ${SHOCKER_SETPRIV:-} /usr/bin/setpriv /bin/setpriv /usr/sbin/setpriv /sbin/setpriv; do
  if [[ -x "$p" ]] && { "$p" --help 2>&1 || true; } | grep -q -- --bounding-set; then HOSTSP=$p; break; fi
done
out=$($S run --rm --net=none --cap-drop=ALL --cap-add=chown alpine true 2>&1); rc=$?
if [[ -n "$HOSTSP" ]]; then
  check "caps: busybox image, lent ours"       '[[ $rc == 0 ]]'
else
  check "caps: w/o util-linux setpriv, no run" '[[ $rc != 0 && "$out" == *setpriv* ]]'
fi
# an image w/ no setpriv at all: our own message, before anything runs
mkdir -p "$T/nosp/bin" && cp /bin/busybox "$T/nosp/bin/sh" 2>/dev/null \
  || cp /bin/sh "$T/nosp/bin/sh" 2>/dev/null
out=$($S run --rm --net=none --cap-drop=ALL "$T/nosp" /bin/sh -c true 2>&1); rc=$?
check "caps: no setpriv in the image, no run"  '[[ $rc != 0 && "$out" == *"need setpriv"* ]]'

# ---- --no-new-privs ----
# (same helper as --cap-drop, so the same requirement -- & on its own, w/o any --cap-drop)
out=$($S run --rm --net=none --no-new-privs "$T/nosp" /bin/sh -c true 2>&1); rc=$?
check "--no-new-privs: alone, needs setpriv"   '[[ $rc != 0 && "$out" == *"need setpriv"* ]]'
check "--no-new-privs: nothing started"        '[[ $(containers) == 0 && $(locks) == 0 ]]'

# ---- the end state, read from inside the container ----
# Where we lend a setpriv we can also ask it what the container ended up with -- the thing all of
# the above is for, rather than inferring it from an error message.  (& this is an alpine image:
# so it is also the proof that a lent setpriv runs there at all, through its own loader.)
if [[ -n "$HOSTSP" ]]; then
  LDB=$(ldd "$HOSTSP" 2>/dev/null | grep -oE '/[^ ()]*/ld-[^ ()]*' | head -1)
  if [[ -n "$LDB" ]]; then
    out=$($S run --rm --net=none --cap-drop=ALL --cap-add=chown,kill alpine \
            "/.shk/${LDB##*/}" --library-path /.shk /.shk/setpriv --dump 2>&1)
    check "lent setpriv: bounding set is what was kept" '[[ "$out" == *"bounding set: chown,kill"* ]]'
    check "lent setpriv: inheritable cleared"           '[[ "$out" == *"Inheritable capabilities: [none]"* ]]'
    check "lent setpriv: ambient cleared"               '[[ "$out" == *"Ambient capabilities: [none]"* ]]'
  else
    echo "SKIPPED: lent setpriv dump (static host setpriv -- no loader to invoke it with)"
  fi
else
  echo "SKIPPED: lent setpriv (no util-linux setpriv on this host to lend)"
fi

# NOTE: the positive cases -- that the container really comes out w/ only the capabilities asked
# for, & w/ NoNewPrivs set -- need an image w/ util-linux's setpriv (eg: debian), so they are not
# tested here.  By hand:
#   shocker --dest=deb pull debian:stable-slim
#   shocker run --cap-drop=ALL --cap-add=chown,dac_override,fowner,kill deb \
#     grep -E '^Cap(Bnd|Prm|Inh|Amb)' /proc/self/status    # => Bnd & Prm 2b, Inh & Amb 0
# & that an inheritable or ambient capability the caller holds does NOT walk past the drop:
#   setpriv --inh-caps=+sys_admin --ambient-caps=+sys_admin -- \
#     shocker run --cap-drop=ALL --cap-add=chown deb grep ^CapPrm /proc/self/status   # => 1
#   shocker run --no-new-privs deb grep ^NoNewPrivs /proc/self/status   # => 1
#   shocker run --cap-drop=ALL deb grep ^NoNewPrivs /proc/self/status   # => 0, never implied


# ---- our errors go to stderr, never to the command's stdout ----
# (a caller may be speaking a protocol over it, eg: `shocker run … rsync --server`, & would read a
#  message there as data.  An unknown flag -- an older shocker, a newer caller -- is the likely one.)
for bad in --no-such-flag --net=nope; do
  out=$($S run "$bad" alpine true 2>/dev/null); rc=$?
  check "$bad: the error isn't on stdout"     '[[ $rc != 0 && -z "$out" ]]'
done
out=$($S run --rm --net=none no-such-image true 2>/dev/null); rc=$?
check "unknown image: the error isn't on stdout" '[[ $rc != 0 && -z "$out" ]]'


# ---- kept containers: ps, logs, commit, rm ----
out=$($S run --net=none alpine sh -c 'echo made > /made; echo logged' 2>&1)
PS=$(new_ps)
out=$($S ps 2>&1)
check "kept: listed by ps"                     '[[ -n "$PS" && "$out" == *"$PS"* ]]'
out=$($S logs "$PS" 2>&1)
check "kept: logs after its run ended"         '[[ "$out" == logged ]]'
out=$($S commit "$PS" "$IMG" 2>&1)
out=$($S run --rm --net=none "$IMG" cat /made 2>&1)
check "commit onto its own image"              '[[ "$out" == made ]]'
out=$($S rm "$PS" 2>&1)
check "rm: container gone"                     '[[ $(containers) == 0 ]]'
out=$($S pull alpine 2>&1)
check "pull after commit: not 'up to date'"    '[[ "$out" == *"Created: img-"* ]]'
IMG=$(img_of alpine:latest)
touch "$T/canary"
out=$(cd "$T" && SHOCKER_ROOT="$T/vol" $OLDPWD/shocker rm .. 2>&1); rc=$?
check "rm: refuses a non-id, eg: .."           '[[ $rc != 0 && -e "$T/canary" ]]'


# ---- prune: replaced images ----
out=$($S prune 2>&1)
check "prune: keeps a just-replaced image"     '[[ -d "$SHOCKER_ROOT/$OLD" ]]'
out=$($S run --net=none "$OLD" true 2>&1)
PS=$(new_ps)
out=$($S prune 0 2>&1)
check "prune: keeps an image w/ a container"   '[[ -d "$SHOCKER_ROOT/$OLD" ]]'
out=$($S rm "$PS" 2>&1)
$S run --rm --net=none -v "$SHOCKER_ROOT/$OLD:/x:ro" "$IMG" sleep 5 > /dev/null 2>&1 &
sleep 2
out=$($S prune 0 2>&1)
check "prune: keeps an image a run mounts"     '[[ -d "$SHOCKER_ROOT/$OLD" ]]'
wait
out=$($S prune 0 2>&1)
check "prune: removes an unused old image"     '[[ ! -d "$SHOCKER_ROOT/$OLD" ]]'
check "prune: keeps the current image"         '[[ -d "$SHOCKER_ROOT/$IMG" ]]'
mkdir -p "$SHOCKER_ROOT/img-0dead/shocker" "$SHOCKER_ROOT/img-0dead/etc"  # (a pull that died)
out=$($S images 2>&1)
check "images: lists a half-done pull, w/o errors" '[[ "$out" == *"img-0dead"*"pull died"* && "$out" != *"No such file"* ]]'
out=$($S prune 2>&1)
check "prune: keeps a recent half-done pull"   '[[ -d "$SHOCKER_ROOT/img-0dead" ]]'
out=$($S prune 0 2>&1)
check "prune: removes an old half-done pull"   '[[ ! -d "$SHOCKER_ROOT/img-0dead" ]]'
mkdir -p "$SHOCKER_ROOT/img-0bee5/shocker"  # (a pull still going: it holds its lock)
flock "$SHOCKER_ROOT/.pull/img-0bee5" sleep 4 &
sleep 0.5
out=$($S images 2>&1)
check "images: a running pull says pulling"    '[[ "$out" == *"img-0bee5"*"(pulling)"* ]]'
out=$($S prune 0 2>&1)
check "prune: keeps a running pull, however old" '[[ -d "$SHOCKER_ROOT/img-0bee5" ]]'
wait
out=$($S prune 0 2>&1)
check "prune: removes it once its pull died"   '[[ ! -d "$SHOCKER_ROOT/img-0bee5" && ! -e "$SHOCKER_ROOT/.pull/img-0bee5" ]]'


# ---- prune: orphaned containers ----
out=$($S run --net=none alpine true 2>&1)  # kept (no --rm): never pruned
KEPT=$(new_ps)
# an --rm run whose shocker dies, but whose container keeps running: not an orphan (yet)
setsid $S run --rm --net=none alpine sleep 6 > /dev/null 2>&1 &
pid=$!
sleep 2
{ kill -9 $pid; wait $pid; } 2>/dev/null
out=$($S prune 0 2>&1)
check "prune: keeps a container still running" '[[ $(containers) == 2 ]]'
sleep 6
out=$($S prune 0 2>&1)
check "prune: removes it once it's done"       '[[ $(containers) == 1 && $(locks) == 0 ]]'
# an --rm run killed outright: SIGKILL to all of it
setsid $S run --rm --net=none alpine sleep 60 > /dev/null 2>&1 &
pid=$!
sleep 2
{ kill -9 -- -$pid; wait $pid; } 2>/dev/null
sleep 1
check "orphan: left behind by SIGKILL"         '[[ $(containers) == 2 ]]'
out=$($S prune 0 2>&1)
check "prune: removes the orphan"              '[[ $(containers) == 1 && $(locks) == 0 ]]'
check "prune: keeps the kept container"        '[[ -d "$SHOCKER_ROOT/$KEPT" ]]'

summary
