#!/bin/sh
dev=/dev/nst0

ctx=$(systemd-ask-password -n "Context:")
printf '%s' "${ctx}" | b3sum --derive-key 'tape'  --no-names | stenc -f "${dev}" -e on -k -
unset ctx
