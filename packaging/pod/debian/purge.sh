	# (packaging/pod/debian/purge.sh, put here by debian/rules)
	user=haskoin-store
	units=/etc/containers/systemd
	# the volumes of the pod, in the Podman of root, and the drop-ins of its
	# units (the administrator's, at a purge)
	if command -v podman > /dev/null; then
		podman volume rm --force "haskoin-$net-node" "haskoin-$net-store" > /dev/null \
			|| echo "haskoin-store-pod-$net: its volumes could not be deleted" >&2
	else
		echo "haskoin-store-pod-$net: no podman: its volumes stay" >&2
	fi
	rm -rf "$units/haskoin-$net".*.d "$units/haskoin-$net"-*.d
	# With the last pod, the system user, if no pod of a checkout's
	# installer, nor a pod package, installed or removed with its data
	# kept, is left
	others=$(dpkg-query -W -f '${Package} ${db:Status-Abbrev}\n' 'haskoin-store-pod-*' 2> /dev/null \
		| awk -v me="haskoin-store-pod-$net" \
			'$1 != me && $1 != "haskoin-store-pod-common" && substr($2, 2, 1) != "n" { print $1 }')
	for f in "$units"/haskoin-*.pod; do
		[ -f "$f" ] && others="$others $f"
	done
	if [ -z "$others" ] && getent passwd "$user" > /dev/null \
		&& [ "$(getent passwd "$user" | cut -d : -f 5)" = "haskoin-store pods (containers/pod/install)" ]; then
		userdel "$user" 2> /dev/null || true
	fi
