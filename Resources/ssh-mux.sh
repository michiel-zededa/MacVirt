#!/bin/sh
# ssh for libvirt's qemu+ssh:// transport with connection sharing: the first
# ssh to a host becomes the master, later ones (VNC tunnels) reuse its
# authenticated session instead of asking the SSH agent again.
dir="$HOME/.macvirt/ssh"
mkdir -p "$dir" && chmod 700 "$dir"
exec /usr/bin/ssh -o ControlMaster=auto -o "ControlPath=$dir/%C" -o ControlPersist=600 "$@"
