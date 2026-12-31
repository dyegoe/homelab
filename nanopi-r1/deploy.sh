#!/usr/bin/env bash
# Compares the files in this directory with the NanoPi R1 (the NUT server), or installs them there.
#
#   nanopi-r1/deploy.sh          # read-only: lists each file as same, differs or missing
#   nanopi-r1/deploy.sh apply    # installs every file; services are not restarted
#
# *.tpl files hold 1Password references. They are rendered in memory with `op inject`, never to disk,
# and only checksums are compared, so no password is printed.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

host=${NANOPI_HOST:-dyego@172.31.86.20}
mode=${1:-check}
[[ $mode == check || $mode == apply ]] || { echo "usage: $0 [check|apply]" >&2; exit 2; }

mapfile -t files < <(find etc usr -type f | sort)
status=0

for f in "${files[@]}"; do
  target="/${f%.tpl}"
  case $f in
    etc/nut/*) perm=640 group=nut ;;
    usr/local/bin/*) perm=755 group=root ;;
    *) perm=644 group=root ;;
  esac

  # Render first: a failed `op inject` must stop here, not install an empty file.
  if [[ $f == *.tpl ]]; then data=$(op inject -i "$f"); else data=$(<"$f"); fi

  if [[ $mode == apply ]]; then
    printf '%s\n' "$data" | ssh "$host" "sudo install -D -o root -g $group -m $perm /dev/stdin $target"
    echo "installed  $target"
    continue
  fi

  want="$(printf '%s\n' "$data" | sha256sum | cut -d' ' -f1) $perm root:$group"
  have=$(ssh -n "$host" "sudo test -e $target || exit 0; echo \"\$(sudo sha256sum $target | cut -d' ' -f1) \$(sudo stat -c '%a %U:%G' $target)\"")
  if [[ -z $have ]]; then echo "missing    $target"; status=1
  elif [[ $have == "$want" ]]; then echo "same       $target"
  else echo "differs    $target"; status=1; fi
done
exit $status
