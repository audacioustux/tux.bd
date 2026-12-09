# shellcheck shell=bash
# AWS takes a spot unit back with two minutes' warning, in its instance
# metadata. Seen, the unit is held as idle.sh holds it (slots 0: a new run goes
# to another worker, one waiting here is sent again) and its devbox is told, so
# a run the stop cuts says why (../remote). reclaim.service runs it from boot;
# guest.sh undoes both at the next start.
node=$(cat /var/lib/spot/node)
home=/var/lib/docker/volumes/${node}_home/_data
slots=$home/.config/remote/slots
held=/var/lib/spot/held
told=$home/.local/state/remote/reclaim
imds=http://169.254.169.254/latest

# 404 until AWS decides; a token each time, as one that lapsed would read nothing.
while sleep 5; do
  token=$(curl --fail --silent --max-time 2 --request PUT --header 'X-aws-ec2-metadata-token-ttl-seconds: 60' "$imds/api/token") || continue
  action=$(curl --fail --silent --max-time 2 --header "X-aws-ec2-metadata-token: $token" "$imds/meta-data/spot/instance-action") && break
done
echo "AWS takes this unit back: $action"
mkdir -p /run/spot
echo "$action" > /run/spot/reclaim # for idle.sh, and gone at the next boot

if [ -d "${slots%/*}" ]; then
  if [ ! -s "$held" ]; then # a hold not yet undone keeps what was before it
    was=$(cat "$slots" 2>/dev/null) || was=
    [ "${was:-0}" != 0 ] || was=8
    echo "$was" > "$held"
  fi
  echo 0 > "$slots"
fi
if [ -d "${told%/*}" ]; then
  echo "$action" > "$told"
fi
